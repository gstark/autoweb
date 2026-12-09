import AppKit
import AutowebCore
import AVFoundation
import CoreVideo
import Darwin
import ImageIO

/// What `VideoRecorder.stop()` wrote.
struct VideoRecordingResult: Equatable {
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
/// The file is written inside a fresh 0700 directory next to the target, made 0600, then renamed over the target, so
/// nobody else can read it at any moment and a failed recording leaves the target as it was.
@MainActor
final class VideoRecorder {
    private enum State { case idle, recording, finishing, done }

    /// The recorded tab's session; it cancels the recording when it ends.
    private weak var session: TabSession?
    private let outputURL: URL
    /// Screenshots asked per second. Video times stay on `VideoTimeline`'s 30 fps grid.
    private let fps: Int
    private var timeline = VideoTimeline()
    private var state = State.idle
    private var loop: Task<Void, Never>?
    /// The 0700 directory that holds the file while it is written; removed on commit, cancel and deinit.
    private var workDirectory: URL?
    private var temporaryFile: URL?

    private var writer: AVAssetWriter?
    private var input: AVAssetWriterInput?
    private var adaptor: AVAssetWriterInputPixelBufferAdaptor?
    /// The video frame size: even, and within what the H.264 encoder takes.
    private var size = CGSize.zero
    /// Image pixels per CSS pixel, for the pointer the agent moves in CSS pixels.
    private var pixelsPerPoint: CGFloat = 1
    private var lastImageSize = CGSize.zero

    private var writtenSlot = -1
    private var frameCount = 0
    private var lastBuffer: CVPixelBuffer?
    private var lastJPEG: Data?
    /// A pointer event came in since the last frame.
    private var pointerMoved = false
    private var failure: Error?

    init(session: TabSession, outputURL: URL, fps: Int = 30) {
        self.session = session
        self.outputURL = outputURL.standardizedFileURL
        self.fps = max(1, min(fps, Int(VideoTimeline.framesPerSecond)))
    }

    deinit {
        // A recorder dropped without stop() or cancel() leaves no partial file. The writer goes with it.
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
        temporaryFile = directory.appendingPathComponent("recording.mp4")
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
        timeline.add(VideoCursorEvent(time: ProcessInfo.processInfo.systemUptime, x: x, y: y, kind: kind))
        pointerMoved = true
    }

    /// Stops capture, finishes the MP4, makes it 0600 and moves it to the target.
    func stop() async throws -> VideoRecordingResult {
        guard state == .recording else { throw Failure("the recorder is not recording") }
        loop?.cancel()
        await loop?.value
        loop = nil
        // Stopped right after starting: take one frame now rather than throw the recording away.
        if frameCount == 0, failure == nil { await capture() }
        state = .finishing
        defer { discard() }

        if let failure { throw failure }
        guard let writer, let input, frameCount > 0 else {
            writer?.cancelWriting()
            throw Failure("no frames were recorded; the tab gave no screenshots")
        }
        guard writer.status == .writing else { throw writer.error ?? Failure("recording to \(outputURL.path) failed") }
        input.markAsFinished()
        writer.endSession(atSourceTime: Self.time(ofSlot: writtenSlot + 1))
        await writer.finishWriting()
        guard writer.status == .completed, let temporaryFile else {
            throw writer.error ?? Failure("could not finish \(outputURL.path)")
        }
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
        return VideoRecordingResult(path: target.path, durationSeconds: Double(writtenSlot + 1) / VideoTimeline.framesPerSecond,
                                    frameCount: frameCount, fileSizeBytes: bytes)
    }

    /// Ends the recording without a file, for a tab that closed or a command that failed.
    func cancel() {
        guard state != .done else { return }
        loop?.cancel()
        loop = nil
        if writer?.status == .writing { writer?.cancelWriting() }
        discard()
    }

    // MARK: Capture

    private func capture() async {
        guard state == .recording, failure == nil else { return }
        guard let session else {
            // Frames so far are kept: stop() still writes them.
            loop?.cancel()
            return
        }
        let reply = try? await session.cdp.send("Page.captureScreenshot", ["format": "jpeg", "quality": 85], timeout: .seconds(5))
        // stop() or cancel() may have run during the call.
        guard state == .recording, failure == nil, let encoded = reply?["data"] as? String,
              let jpeg = Data(base64Encoded: encoded) else { return }
        let wall = ProcessInfo.processInfo.systemUptime
        // A still picture with a still pointer is idle time: no frame, so the timeline can cut the gap.
        let ringsInFlight = !timeline.rings(at: timeline.videoTime(forWall: wall)).isEmpty
        if jpeg == lastJPEG, !pointerMoved, !ringsInFlight { return }
        guard let source = CGImageSourceCreateWithData(jpeg as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return }
        let imageSize = CGSize(width: image.width, height: image.height)
        if imageSize != lastImageSize {
            await measureScale(session, imageSize: imageSize)
            guard state == .recording else { return }
            lastImageSize = imageSize
        }
        do {
            if writer == nil { try openWriter(for: imageSize) }
        } catch {
            fail(error)
            return
        }
        let video = timeline.addFrame(at: wall)
        let slot = Int((video * VideoTimeline.framesPerSecond).rounded())
        guard let buffer = render(image, cursor: timeline.cursor(at: video), rings: timeline.rings(at: video)) else { return }
        // The slots since the last frame repeat it.
        if let lastBuffer {
            while writtenSlot + 1 < slot {
                guard await append(lastBuffer, slot: writtenSlot + 1) else { return }
            }
        }
        guard await append(buffer, slot: slot) else { return }
        lastBuffer = buffer
        lastJPEG = jpeg
        pointerMoved = false
    }

    /// Image pixels per CSS pixel: the screenshot is in device pixels, the pointer in CSS pixels.
    private func measureScale(_ session: TabSession, imageSize: CGSize) async {
        let metrics = try? await session.cdp.send("Page.getLayoutMetrics", timeout: .seconds(2))
        let viewport = metrics?["cssVisualViewport"] as? JSONObject
        if let width = (viewport?["clientWidth"] as? NSNumber)?.doubleValue, width > 0 {
            pixelsPerPoint = imageSize.width / width
        } else {
            pixelsPerPoint = session.view.window?.backingScaleFactor ?? 1
        }
    }

    /// Waits up to a second for the input, then appends. A failed writer ends the capture loop.
    private func append(_ buffer: CVPixelBuffer, slot: Int) async -> Bool {
        guard let writer, let input, let adaptor else { return false }
        for _ in 0..<100 where !input.isReadyForMoreMediaData && writer.status == .writing {
            try? await Task.sleep(for: .milliseconds(10))
        }
        // cancel() may have run while waiting; appending to a finished input raises.
        guard state == .recording || state == .finishing, writer.status == .writing, input.isReadyForMoreMediaData else {
            if writer.status == .failed { fail(writer.error ?? Failure("recording to \(outputURL.path) failed")) }
            return false
        }
        guard adaptor.append(buffer, withPresentationTime: Self.time(ofSlot: slot)) else {
            if writer.status == .failed { fail(writer.error ?? Failure("recording to \(outputURL.path) failed")) }
            return false
        }
        writtenSlot = slot
        frameCount += 1
        return true
    }

    // MARK: Writer

    private func openWriter(for imageSize: CGSize) throws {
        guard let temporaryFile else { throw Failure("the recorder has not started") }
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
    }

    /// The screenshot scaled to fit the frame and centred, with the pointer and click rings over it.
    private func render(_ image: CGImage, cursor: CGPoint?, rings: [ActiveClickRing]) -> CVPixelBuffer? {
        guard let pool = adaptor?.pixelBufferPool else { return nil }
        var made: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &made)
        guard let buffer = made else { return nil }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: CVPixelBufferGetBaseAddress(buffer), width: Int(size.width), height: Int(size.height),
                                      bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(buffer), space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        else { return nil }
        let imageSize = CGSize(width: image.width, height: image.height)
        let fit = min(size.width / imageSize.width, size.height / imageSize.height)
        let drawn = CGSize(width: imageSize.width * fit, height: imageSize.height * fit)
        let frame = CGRect(x: (size.width - drawn.width) / 2, y: (size.height - drawn.height) / 2, width: drawn.width, height: drawn.height)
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
        VideoOverlay.draw(into: context, size: CGSize(width: frame.width / scale, height: frame.height / scale), cursor: cursor, rings: rings)
        context.restoreGState()
        return buffer
    }

    // MARK: Teardown

    private func fail(_ error: Error) {
        guard failure == nil else { return }
        failure = error
        loop?.cancel()
    }

    /// Drops the writer and the work directory. After a commit the directory is empty; otherwise it holds the partial file.
    private func discard() {
        state = .done
        writer = nil
        input = nil
        adaptor = nil
        lastBuffer = nil
        if let workDirectory { try? FileManager.default.removeItem(at: workDirectory) }
        workDirectory = nil
        temporaryFile = nil
    }

    private static func time(ofSlot slot: Int) -> CMTime {
        CMTime(value: CMTimeValue(slot), timescale: CMTimeScale(VideoTimeline.framesPerSecond))
    }
}
