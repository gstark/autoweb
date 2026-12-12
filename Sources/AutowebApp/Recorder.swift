import AppKit
import AutowebCore
import AVFoundation
import CoreVideo
import Darwin
import ImageIO
import os

/// What `VideoRecorder.stop()` wrote.
struct VideoRecordingResult: Equatable, Sendable {
    var path: String
    var durationSeconds: Double
    var frameCount: Int
    var fileSizeBytes: Int64
}

/// Records one tab to an H.264 MP4 on a 30 fps grid, from CDP `Page.captureScreenshot` frames.
///
/// `VideoTimeline` places each frame: a picture that did not change, with no pointer activity and no click ring in
/// flight, is not a frame, so a still page leaves a gap that the timeline cuts to `keptIdleSeconds`. The slots between
/// two frames repeat the earlier picture, so every 1/30 s of the video has a frame and tools that cut by time find one.
/// The pointer and click rings are drawn into the frames with `VideoOverlay`, never into the page.
///
/// Heavy media work (JPEG decoding, overlay rendering, `AVAssetWriter` encoding, and final file commit) runs off
/// `@MainActor` inside `VideoEncoder` and its serial writer queue so recording never stalls UI interaction.
///
/// The file is written inside a fresh 0700 directory next to the target, made 0600, then renamed over the target, so
/// nobody else can read it at any moment and a failed recording leaves the target as it was.
@MainActor
final class VideoRecorder {
    private enum State { case idle, recording, paused, finishing, done }

    /// The recorded tab's session; it cancels the recording when it ends.
    private weak var session: TabSession?
    private let outputURL: URL
    /// Screenshots asked per second. Video times stay on `VideoTimeline`'s 30 fps grid.
    private let fps: Int
    private var timeline: VideoTimeline
    private var clock = ActiveClock()
    private var state = State.idle
    var isPaused: Bool { state == .paused }
    private var loop: Task<Void, Never>?
    /// The 0700 directory that holds the file while it is written; removed on commit, cancel and deinit.
    private var workDirectory: URL?
    private var encoder: VideoEncoder?

    /// Image pixels per CSS pixel, for the pointer the agent moves in CSS pixels.
    private var pixelsPerPoint: CGFloat = 1
    private var lastImageSize = CGSize.zero

    private var recordedFrameCount = 0
    private var lastJPEG: Data?
    /// A pointer event came in since the last frame.
    private var pointerMoved = false
    /// Whether the last encoded frame had active click rings, guaranteeing one clean redraw after rings expire.
    private var lastFrameHadRings = false
    private var failure: Error?

    init(session: TabSession, outputURL: URL, showCursor: Bool, showClicks: Bool, fps: Int = 30) {
        self.session = session
        self.outputURL = outputURL.standardizedFileURL
        self.timeline = VideoTimeline(showCursor: showCursor, showClicks: showClicks)
        self.fps = max(1, min(fps, Int(VideoTimeline.framesPerSecond)))
    }

    deinit {
        // A recorder dropped without stop() or cancel() leaves no partial file.
        loop?.cancel()
        encoder?.cancel()
        if let workDirectory { try? FileManager.default.removeItem(at: workDirectory) }
    }

    /// Checks the target, makes the private work directory and starts the capture loop. The writer opens on the first
    /// frame, when the frame size is known.
    func start() throws {
        guard state == .idle else { throw Failure("the recorder has already started") }
        guard session != nil else { throw Failure("nothing to record: the tab is closed") }
        let target = try PrivateFile.validateTarget(outputURL.path)
        let parent = target.deletingLastPathComponent()
        try PrivateFile.createDirectory(parent)
        let directory = parent.appendingPathComponent(".autoweb-rec-\(UUID().uuidString)")
        guard mkdir(directory.path, 0o700) == 0 else {
            throw Failure("could not create \(directory.path): \(String(cString: strerror(errno)))")
        }
        // mkdir's mode passes through the umask.
        chmod(directory.path, 0o700)
        workDirectory = directory
        encoder = VideoEncoder(
            outputURL: target,
            temporaryFile: directory.appendingPathComponent("recording.mp4"),
            workDirectory: directory
        )
        startCapture()
    }

    private func startCapture() {
        state = .recording
        let interval = 1.0 / Double(fps)
        loop = Task { @MainActor [weak self] in
            while !Task.isCancelled, let self, self.state == .recording, self.failure == nil {
                let began = ProcessInfo.processInfo.systemUptime
                await self.capture()
                let spent = ProcessInfo.processInfo.systemUptime - began
                try? await Task.sleep(for: .seconds(max(0.005, interval - spent)))
            }
        }
    }

    /// A pointer move or click from the agent's input, in CSS pixels from the viewport's top left.
    func recordCursor(x: Double, y: Double, kind: VideoCursorEvent.Kind) {
        guard state == .recording else { return }
        let event = VideoCursorEvent(time: clock.elapsed(), x: x, y: y, kind: kind)
        if timeline.add(event) { pointerMoved = true }
    }

    /// Drain any pending screenshot and encode before the agent can start off-camera work.
    private func endCapture() async {
        loop?.cancel()
        await loop?.value
        loop = nil
        // Even a short segment gets a frame. A later stop while paused must never capture the page.
        if lastJPEG == nil, failure == nil { await capture() }
    }

    func pause() async throws {
        guard state == .recording else { throw Failure("the recording is already paused") }
        await endCapture()
        guard state == .recording else { throw Failure("the recording ended") }
        clock.pause()
        state = .paused
        if let failure { throw failure }
    }

    func resume() throws {
        guard isPaused else { throw Failure("the recording is not paused") }
        if let failure { throw failure }
        // Redraw even a still page without the previous segment's cursor or fading rings.
        timeline.clearPointerEvents()
        lastJPEG = nil
        clock.resume()
        startCapture()
    }

    /// Stops capture, finishes the MP4, makes it 0600 and moves it to the target.
    func stop() async throws -> VideoRecordingResult {
        guard state == .recording || isPaused else { throw Failure("the recorder is not recording") }
        if !isPaused { await endCapture() }
        state = .finishing
        let activeEncoder = encoder
        defer { discard() }

        if let failure {
            activeEncoder?.cancel()
            throw failure
        }
        guard let activeEncoder, recordedFrameCount > 0 else {
            activeEncoder?.cancel()
            throw Failure("no frames were recorded; the tab gave no screenshots")
        }
        return try await activeEncoder.finish()
    }

    /// Ends the recording without a file, for a tab that closed or a command that failed.
    func cancel() {
        guard state != .done else { return }
        loop?.cancel()
        loop = nil
        encoder?.cancel()
        discard()
    }

    // MARK: Capture

    private func capture() async {
        guard state == .recording, failure == nil, let encoder else { return }
        guard let session else {
            // Frames so far are kept: stop() still writes them.
            loop?.cancel()
            return
        }
        let jpeg = try? await session.cdp.captureScreenshot(format: "jpeg", quality: 85, timeout: .seconds(5))
        // stop() or cancel() may have run during the call.
        guard state == .recording, failure == nil, let jpeg else { return }
        let wall = clock.elapsed()
        // A still picture with a still pointer and no active or just-finished click ring is idle time:
        // no frame, so the timeline can cut the gap without freezing a half-faded click ring in lastBuffer.
        let ringsInFlight = !timeline.rings(at: timeline.videoTime(forWall: wall)).isEmpty
        if Self.shouldSkipIdleFrame(
            sameJPEG: jpeg == lastJPEG,
            pointerMoved: pointerMoved,
            ringsInFlight: ringsInFlight,
            lastFrameHadRings: lastFrameHadRings
        ) {
            return
        }
        // Inspect JPEG header dimensions without decoding pixels on MainActor.
        guard let imageSize = Self.imageSize(from: jpeg) else { return }
        if imageSize != lastImageSize {
            await measureScale(session, imageSize: imageSize)
            guard state == .recording, failure == nil else { return }
            lastImageSize = imageSize
        }
        let video = timeline.addFrame(at: wall)
        let slot = Int((video * VideoTimeline.framesPerSecond).rounded())
        let cursor = timeline.cursor(at: video)
        let rings = timeline.rings(at: video)
        // Events that arrive during encoding must still trigger the next frame.
        pointerMoved = false
        do {
            let appended = try await encoder.appendFrame(
                jpeg: jpeg,
                slot: slot,
                pixelsPerPoint: pixelsPerPoint,
                cursor: cursor,
                rings: rings
            )
            guard appended else { return }
        } catch {
            fail(error)
            return
        }
        recordedFrameCount += 1
        lastJPEG = jpeg
        lastFrameHadRings = !rings.isEmpty
    }

    static func shouldSkipIdleFrame(
        sameJPEG: Bool,
        pointerMoved: Bool,
        ringsInFlight: Bool,
        lastFrameHadRings: Bool
    ) -> Bool {
        sameJPEG && !pointerMoved && !ringsInFlight && !lastFrameHadRings
    }

    /// Reads pixel dimensions from image headers only, avoiding full JPEG decompression on MainActor.
    private static func imageSize(from jpeg: Data) -> CGSize? {
        guard let source = CGImageSourceCreateWithData(jpeg as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = props[kCGImagePropertyPixelWidth] as? Int,
              let height = props[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0 else { return nil }
        return CGSize(width: width, height: height)
    }

    /// Image pixels per CSS pixel: the screenshot is in device pixels, the pointer in CSS pixels.
    private func measureScale(_ session: TabSession, imageSize: CGSize) async {
        if let width = try? await session.cdp.layoutMetrics(timeout: .seconds(2)).clientWidth, width > 0 {
            pixelsPerPoint = imageSize.width / width
        } else {
            pixelsPerPoint = session.view.window?.backingScaleFactor ?? 1
        }
    }

    // MARK: Teardown

    private func fail(_ error: Error) {
        guard failure == nil else { return }
        failure = error
        loop?.cancel()
    }

    /// Drops the encoder reference and removes any leftover work directory.
    private func discard() {
        state = .done
        encoder = nil
        if let workDirectory { try? FileManager.default.removeItem(at: workDirectory) }
        workDirectory = nil
    }
}

// MARK: - Background encoder

private struct UncheckedSendable<Value>: @unchecked Sendable {
    let value: Value
}

/// Decodes JPEG frames, composites overlays, and feeds `AVAssetWriter` entirely off `@MainActor`.
private actor VideoEncoder {
    private let outputURL: URL
    private let temporaryFile: URL
    private let workDirectory: URL
    private let sink: WriterSink

    init(outputURL: URL, temporaryFile: URL, workDirectory: URL) {
        self.outputURL = outputURL
        self.temporaryFile = temporaryFile
        self.workDirectory = workDirectory
        self.sink = WriterSink(outputURL: outputURL, temporaryFile: temporaryFile, workDirectory: workDirectory)
    }

    func appendFrame(
        jpeg: Data,
        slot: Int,
        pixelsPerPoint: CGFloat,
        cursor: CGPoint?,
        rings: [ActiveClickRing]
    ) async throws -> Bool {
        guard !sink.isCancelled else { return false }
        guard let source = CGImageSourceCreateWithData(jpeg as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return false }
        let imageSize = CGSize(width: image.width, height: image.height)
        guard let target = try await sink.prepare(for: imageSize) else { return false }
        guard let buffer = Self.render(
            image,
            into: target.pool.value,
            size: target.size,
            pixelsPerPoint: pixelsPerPoint,
            cursor: cursor,
            rings: rings
        ) else { return false }
        return try await sink.append(UncheckedSendable(value: buffer), at: slot)
    }

    func finish() async throws -> VideoRecordingResult {
        defer { try? FileManager.default.removeItem(at: workDirectory) }
        let summary = try await sink.finishWriting()
        guard chmod(temporaryFile.path, 0o600) == 0 else {
            throw Failure("could not set permissions on \(outputURL.path): \(String(cString: strerror(errno)))")
        }
        // Checked again right before rename, so a symlink planted while recording is still refused.
        let target = try PrivateFile.validateTarget(outputURL.path)
        guard rename(temporaryFile.path, target.path) == 0 else {
            throw Failure("could not save \(target.path): \(String(cString: strerror(errno)))")
        }
        var st = stat()
        let bytes = stat(target.path, &st) == 0 ? Int64(st.st_size) : 0
        return VideoRecordingResult(
            path: target.path,
            durationSeconds: Double(summary.writtenSlot + 1) / VideoTimeline.framesPerSecond,
            frameCount: summary.frameCount,
            fileSizeBytes: bytes
        )
    }

    nonisolated func cancel() {
        sink.cancel()
    }

    /// The screenshot scaled to fit the frame and centred, with the pointer and click rings over it.
    private static func render(
        _ image: CGImage,
        into pool: CVPixelBufferPool,
        size: CGSize,
        pixelsPerPoint: CGFloat,
        cursor: CGPoint?,
        rings: [ActiveClickRing]
    ) -> CVPixelBuffer? {
        var made: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &made)
        guard let buffer = made else { return nil }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(
                data: CVPixelBufferGetBaseAddress(buffer),
                width: Int(size.width),
                height: Int(size.height),
                bitsPerComponent: 8,
                bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
                space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
              )
        else { return nil }
        let imageSize = CGSize(width: image.width, height: image.height)
        let fit = min(size.width / imageSize.width, size.height / imageSize.height)
        let drawn = CGSize(width: imageSize.width * fit, height: imageSize.height * fit)
        let frame = CGRect(
            x: (size.width - drawn.width) / 2,
            y: (size.height - drawn.height) / 2,
            width: drawn.width,
            height: drawn.height
        )
        // A window resized mid-recording, or an odd pixel cut for H.264, leaves a margin.
        if frame.size != size {
            context.setFillColor(gray: 0, alpha: 1)
            context.fill(CGRect(origin: .zero, size: size))
        }
        // Resampling for less than two pixels only blurs text.
        context.interpolationQuality = abs(fit - 1) * max(imageSize.width, imageSize.height) < 2 ? .none : .high
        context.draw(image, in: frame)
        // The overlay draws in CSS pixels: scale the context so they land on the image's device pixels.
        let scale = pixelsPerPoint * fit
        guard scale > 0 else { return buffer }
        context.saveGState()
        context.translateBy(x: frame.minX, y: frame.minY)
        context.scaleBy(x: scale, y: scale)
        VideoOverlay.draw(
            into: context,
            size: CGSize(width: frame.width / scale, height: frame.height / scale),
            cursor: cursor,
            rings: rings
        )
        context.restoreGState()
        return buffer
    }
}

/// Serializes every `AVAssetWriter` / `AVAssetWriterInput` / adaptor call onto one dedicated queue and uses
/// `requestMediaDataWhenReady(on:)` to suspend on backpressure instead of polling.
private final class WriterSink: @unchecked Sendable {
    private let queue = DispatchQueue(label: "autoweb.video.writer", qos: .userInitiated)
    private let outputURL: URL
    private let temporaryFile: URL
    private let workDirectory: URL
    private let cancelledFlag = OSAllocatedUnfairLock(initialState: false)

    // All properties below are accessed exclusively on `queue`.
    private var writer: AVAssetWriter?
    private var input: AVAssetWriterInput?
    private var adaptor: AVAssetWriterInputPixelBufferAdaptor?
    private var size = CGSize.zero
    private var writtenSlot = -1
    private var frameCount = 0
    private var lastBuffer: CVPixelBuffer?
    private var cancelled = false
    private var finished = false
    private var pendingReady: (resume: (Bool) -> Void, timeout: DispatchWorkItem)?

    init(outputURL: URL, temporaryFile: URL, workDirectory: URL) {
        self.outputURL = outputURL
        self.temporaryFile = temporaryFile
        self.workDirectory = workDirectory
    }

    var isCancelled: Bool {
        cancelledFlag.withLock { $0 }
    }

    /// Opens the H.264 writer on the first frame and returns its pixel buffer pool and encoded frame size.
    func prepare(for imageSize: CGSize) async throws -> (pool: UncheckedSendable<CVPixelBufferPool>, size: CGSize)? {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                guard !cancelled, !finished else {
                    continuation.resume(returning: nil)
                    return
                }
                do {
                    if writer == nil { try openWriter(for: imageSize) }
                    guard let pool = adaptor?.pixelBufferPool else {
                        continuation.resume(returning: nil)
                        return
                    }
                    continuation.resume(returning: (UncheckedSendable(value: pool), size))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// Repeats `lastBuffer` across intermediate slots `writtenSlot + 1 ..< slot`, then appends `buffer` at `slot`.
    func append(_ buffer: UncheckedSendable<CVPixelBuffer>, at slot: Int) async throws -> Bool {
        while let repeatSlot = await nextRepeatSlot(before: slot) {
            guard try await appendSingle(nil, at: repeatSlot, storeAsLast: false) else { return false }
        }
        return try await appendSingle(buffer, at: slot, storeAsLast: true)
    }

    func finishWriting() async throws -> (writtenSlot: Int, frameCount: Int) {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                guard !cancelled, let writer, let input, frameCount > 0 else {
                    if !finished, writer?.status == .writing { writer?.cancelWriting() }
                    resetMedia()
                    continuation.resume(throwing: Failure("no frames were recorded; the tab gave no screenshots"))
                    return
                }
                guard writer.status == .writing else {
                    let error = writer.error ?? Failure("recording to \(outputURL.path) failed")
                    resetMedia()
                    continuation.resume(throwing: error)
                    return
                }
                finished = true
                let finalSlot = writtenSlot
                let finalCount = frameCount
                input.markAsFinished()
                writer.endSession(atSourceTime: Self.time(ofSlot: finalSlot + 1))
                writer.finishWriting { [self] in
                    queue.async { [self] in
                        let status = writer.status
                        let error = writer.error
                        resetMedia()
                        if status == .completed {
                            continuation.resume(returning: (finalSlot, finalCount))
                        } else {
                            continuation.resume(throwing: error ?? Failure("could not finish \(outputURL.path)"))
                        }
                    }
                }
            }
        }
    }

    func cancel() {
        cancelledFlag.withLock { $0 = true }
        queue.async { [self] in
            cancelled = true
            resumeReadyWaiter(false)
            if !finished, writer?.status == .writing { writer?.cancelWriting() }
            resetMedia()
            try? FileManager.default.removeItem(at: workDirectory)
        }
    }

    private func nextRepeatSlot(before targetSlot: Int) async -> Int? {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                guard !cancelled, !finished, lastBuffer != nil, writtenSlot + 1 < targetSlot else {
                    continuation.resume(returning: nil)
                    return
                }
                continuation.resume(returning: writtenSlot + 1)
            }
        }
    }

    private func appendSingle(
        _ buffer: UncheckedSendable<CVPixelBuffer>?,
        at slot: Int,
        storeAsLast: Bool
    ) async throws -> Bool {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                let performAppend: (Bool) -> Void = { [self] ready in
                    guard !cancelled, !finished, let writer, let input, let adaptor else {
                        continuation.resume(returning: false)
                        return
                    }
                    guard writer.status == .writing else {
                        if writer.status == .failed {
                            continuation.resume(throwing: writer.error ?? Failure("recording to \(outputURL.path) failed"))
                        } else {
                            continuation.resume(returning: false)
                        }
                        return
                    }
                    guard ready, input.isReadyForMoreMediaData else {
                        continuation.resume(returning: false)
                        return
                    }
                    guard let pixelBuffer = buffer?.value ?? lastBuffer else {
                        continuation.resume(returning: false)
                        return
                    }
                    guard adaptor.append(pixelBuffer, withPresentationTime: Self.time(ofSlot: slot)) else {
                        if writer.status == .failed {
                            continuation.resume(throwing: writer.error ?? Failure("recording to \(outputURL.path) failed"))
                        } else {
                            continuation.resume(returning: false)
                        }
                        return
                    }
                    writtenSlot = slot
                    frameCount += 1
                    if storeAsLast { lastBuffer = pixelBuffer }
                    continuation.resume(returning: true)
                }

                guard !cancelled, !finished, let writer, let input else {
                    continuation.resume(returning: false)
                    return
                }
                guard writer.status == .writing else {
                    if writer.status == .failed {
                        continuation.resume(throwing: writer.error ?? Failure("recording to \(outputURL.path) failed"))
                    } else {
                        continuation.resume(returning: false)
                    }
                    return
                }
                if input.isReadyForMoreMediaData {
                    performAppend(true)
                    return
                }
                // Wait for AVAssetWriterInput's readiness callback instead of polling; cap at 1 s so a stalled
                // encoder cannot hang the recording loop indefinitely.
                let timeout = DispatchWorkItem { [weak self] in
                    self?.resumeReadyWaiter(false)
                }
                pendingReady = (performAppend, timeout)
                queue.asyncAfter(deadline: .now() + .seconds(1), execute: timeout)
            }
        }
    }

    private func openWriter(for imageSize: CGSize) throws {
        // H.264 needs even dimensions, and the encoder takes at most 4096 on the long side and 2304 on the short one.
        let long = max(imageSize.width, imageSize.height), short = min(imageSize.width, imageSize.height)
        let fit = min(1, 4096 / long, 2304 / short)
        let width = Int(imageSize.width * fit) & ~1, height = Int(imageSize.height * fit) & ~1
        guard width >= 2, height >= 2 else { throw Failure("the tab gave an empty screenshot") }
        size = CGSize(width: width, height: height)

        let writer = try AVAssetWriter(outputURL: temporaryFile, fileType: .mp4)
        // The index first, so a browser starts playing before the whole file is down.
        writer.shouldOptimizeForNetworkUse = true
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height,
            // Repeated frames cost almost nothing; keyframes every 10 s keep a long recording small.
            AVVideoCompressionPropertiesKey: [AVVideoQualityKey: 0.5, AVVideoMaxKeyFrameIntervalDurationKey: 10],
        ])
        // Frames are pushed when they exist, not paced by a capture device.
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height,
        ])
        guard writer.canAdd(input) else { throw Failure("the video writer refused a \(width)x\(height) H.264 track") }
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? Failure("could not start writing \(outputURL.path)") }
        writer.startSession(atSourceTime: .zero)
        self.writer = writer
        self.input = input
        self.adaptor = adaptor
        // Register once for the input's lifetime to wake any pending backpressure waiter on `queue`.
        input.requestMediaDataWhenReady(on: queue) { [weak self] in
            guard let self, let input = self.input, input.isReadyForMoreMediaData else { return }
            self.resumeReadyWaiter(true)
        }
    }

    private func resumeReadyWaiter(_ ready: Bool) {
        guard let waiter = pendingReady else { return }
        pendingReady = nil
        waiter.timeout.cancel()
        waiter.resume(ready)
    }

    private func resetMedia() {
        resumeReadyWaiter(false)
        writer = nil
        input = nil
        adaptor = nil
        lastBuffer = nil
    }

    private static func time(ofSlot slot: Int) -> CMTime {
        CMTime(value: CMTimeValue(slot), timescale: CMTimeScale(VideoTimeline.framesPerSecond))
    }
}
