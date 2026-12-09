import Foundation

/// A geographic coordinate pair and accuracy radius (in meters) for CDP `Emulation.setGeolocationOverride`.
public struct GeoLocation: Codable, Equatable, Sendable {
    public static let defaultAccuracy: Double = 10

    public var latitude: Double
    public var longitude: Double
    public var accuracy: Double

    public init(latitude: Double, longitude: Double, accuracy: Double = GeoLocation.defaultAccuracy) {
        self.latitude = latitude
        self.longitude = longitude
        self.accuracy = accuracy
    }

    private enum CodingKeys: String, CodingKey {
        case latitude
        case longitude
        case accuracy
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        latitude = try container.decode(Double.self, forKey: .latitude)
        longitude = try container.decode(Double.self, forKey: .longitude)
        accuracy = try container.decodeIfPresent(Double.self, forKey: .accuracy) ?? Self.defaultAccuracy
    }

    /// Parses and validates latitude (`-90...90`), longitude (`-180...180`), and optional accuracy (`> 0`, default `10`).
    public static func parse(latitude: String, longitude: String, accuracy: String? = nil) throws -> GeoLocation {
        let latText = latitude.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let lat = Double(latText), lat.isFinite else {
            throw Failure("invalid latitude '\(latitude)': expected a finite number between -90 and 90")
        }
        guard (-90.0...90.0).contains(lat) else {
            throw Failure("latitude \(lat) out of range: must be between -90 and 90")
        }

        let lonText = longitude.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let lon = Double(lonText), lon.isFinite else {
            throw Failure("invalid longitude '\(longitude)': expected a finite number between -180 and 180")
        }
        guard (-180.0...180.0).contains(lon) else {
            throw Failure("longitude \(lon) out of range: must be between -180 and 180")
        }

        let acc: Double
        if let accuracy {
            let accText = accuracy.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let parsed = Double(accText), parsed.isFinite else {
                throw Failure("invalid accuracy '\(accuracy)': expected a finite number greater than 0")
            }
            guard parsed > 0 else {
                throw Failure("accuracy \(parsed) out of range: must be greater than 0")
            }
            acc = parsed
        } else {
            acc = Self.defaultAccuracy
        }

        return GeoLocation(latitude: lat, longitude: lon, accuracy: acc)
    }

    /// Parameters for CDP `Emulation.setGeolocationOverride`.
    public func cdpParams() -> [String: Any] {
        [
            "latitude": latitude,
            "longitude": longitude,
            "accuracy": accuracy,
        ]
    }
}

/// What kind of fake media tracks `FakeMediaConfig` provides to `getUserMedia` and `enumerateDevices`.
public enum MediaKind: String, Codable, Equatable, Hashable, CaseIterable, Sendable {
    case video
    case audio
    case both
    case pattern
}

/// A video or audio file for `media set`. The CLI (or the remote bridge) checks it and copies it into the root's
/// staging folder; the app reads the copy there, so the bytes never cross the socket and the app never opens the
/// caller's folders.
public enum MediaFile {
    public static let maxBytes = 25 << 20
    /// The request option that names the staged copy.
    public static let stagedOption = "media-file"
    public static let types = [
        "mp4": "video/mp4", "m4v": "video/mp4", "webm": "video/webm", "mov": "video/quicktime", "ogv": "video/ogg",
        "mp3": "audio/mpeg", "m4a": "audio/mp4", "wav": "audio/wav", "ogg": "audio/ogg", "oga": "audio/ogg", "opus": "audio/ogg",
    ]

    public static func mimeType(of name: String) throws -> String {
        guard let type = types[(name as NSString).pathExtension.lowercased()] else {
            throw Failure("media set takes pattern or a video or audio file (\(types.keys.sorted().joined(separator: ", "))), not \(name)")
        }
        return type
    }

    public static func checkSize(_ bytes: Int, name: String) throws {
        guard bytes <= maxBytes else { throw Failure("\(name) is \(bytes >> 20) MB; media set takes files up to \(maxBytes >> 20) MB") }
    }

    /// Sets `--kind` from the file's type when the caller gave none, and refuses `--kind pattern` for a file.
    public static func applyKind(mime: String, to options: inout [String: String]) throws {
        if options["kind"] == nil { options["kind"] = mime.hasPrefix("audio/") ? "audio" : "both" }
        if options["kind"] == MediaKind.pattern.rawValue {
            throw Failure("--kind pattern is for media set pattern; a file gives video, audio or both")
        }
    }

    /// Reads a staged copy as a `data:` URI. Refuses a path outside `stagingFolder`, a link, and a file over the limit.
    public static func readStaged(_ path: String, stagingFolder: URL) throws -> String {
        let basePath = stagingFolder.standardizedFileURL.resolvingSymlinksInPath().path
        let base = basePath.hasSuffix("/") ? basePath : basePath + "/"
        let raw = URL(fileURLWithPath: path).standardizedFileURL
        // Resolve symlinks on the parent so a directory link cannot escape `stagingFolder`, while passing the
        // unresolved final path to `PrivateFile.read` (`O_NOFOLLOW`) so a symlink file itself is still rejected.
        let resolvedParent = raw.deletingLastPathComponent().resolvingSymlinksInPath()
        let canonical = resolvedParent.appendingPathComponent(raw.lastPathComponent)
        guard canonical.path.hasPrefix(base) else { throw Failure("media set file is not in \(stagingFolder.path)") }
        let mime = try mimeType(of: raw.lastPathComponent)
        let data = try PrivateFile.read(raw.path, maxBytes: maxBytes)
        return "data:\(mime);base64,\(data.base64EncodedString())"
    }
}

/// Per-workspace fake camera and microphone configuration injected into pages via `FakeMediaScripts`.
public struct FakeMediaConfig: Codable, Equatable, Sendable {
    public typealias MediaKind = AutowebCore.MediaKind

    public static let defaultWidth = 640
    public static let defaultHeight = 480
    public static let defaultFPS = 30

    /// Optional base64 `data:` URI or local HTTP URL for looped `<video>` / `<audio>` capture.
    public var mediaURL: String?
    public var kind: MediaKind
    public var width: Int
    public var height: Int
    public var fps: Int

    public init(
        mediaURL: String? = nil,
        kind: MediaKind = .pattern,
        width: Int = FakeMediaConfig.defaultWidth,
        height: Int = FakeMediaConfig.defaultHeight,
        fps: Int = FakeMediaConfig.defaultFPS
    ) {
        self.mediaURL = mediaURL
        self.kind = kind
        self.width = width
        self.height = height
        self.fps = fps
    }

    private enum CodingKeys: String, CodingKey {
        case mediaURL
        case kind
        case width
        case height
        case fps
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        mediaURL = try container.decodeIfPresent(String.self, forKey: .mediaURL)
        kind = try container.decodeIfPresent(MediaKind.self, forKey: .kind) ?? .pattern
        width = try container.decodeIfPresent(Int.self, forKey: .width) ?? Self.defaultWidth
        height = try container.decodeIfPresent(Int.self, forKey: .height) ?? Self.defaultHeight
        fps = try container.decodeIfPresent(Int.self, forKey: .fps) ?? Self.defaultFPS
    }
}

/// JavaScript shims injected via CDP (`Page.addScriptToEvaluateOnNewDocument` / `Runtime.evaluate`) to provide
/// per-workspace fake camera and microphone streams without restarting Chromium.
public enum FakeMediaScripts {
    /// Encodes `config` as a JS-safe JSON literal (escaping U+2028/U+2029 line terminators).
    static func configJSON(_ config: FakeMediaConfig) -> String {
        JSLiteral.encode(config)
    }

    /// Returns a JavaScript call that hot-swaps the fake media config on an already-loaded page where
    /// `shimScript(config:)` has been injected.
    public static func updateScript(config: FakeMediaConfig) -> String {
        let json = configJSON(config)
        return "((cfg) => typeof window !== 'undefined' && typeof window.__autowebSetFakeMedia === 'function' ? window.__autowebSetFakeMedia(cfg) : null)(\(json));"
    }

    /// Returns an idempotent JS shim suitable for CDP `Page.addScriptToEvaluateOnNewDocument` (or `Runtime.evaluate`).
    ///
    /// Overrides `navigator.mediaDevices.getUserMedia` and `navigator.mediaDevices.enumerateDevices`:
    /// - `.pattern` (or missing `mediaURL`): synthetic animated `<canvas>` video + WebAudio oscillator audio.
    /// - `.video`, `.audio`, `.both` with `mediaURL`: looped `<video>` / `<audio>` element capture via `captureStream`.
    /// - Exposes `window.__autowebSetFakeMedia(cfg)` to hot-swap configuration and active media elements live.
    public static func shimScript(config: FakeMediaConfig) -> String {
        let initialConfig = configJSON(config)
        return """
        (() => {
          const INITIAL_CONFIG = \(initialConfig);
          const G = typeof window !== 'undefined' ? window : globalThis;
          const STATE_KEY = Symbol.for('autoweb.fakeMediaState');
          const VALID_KINDS = { video: true, audio: true, both: true, pattern: true };

          const normalizeConfig = (raw) => {
            if (raw === null || raw === undefined) return null;
            if (typeof raw !== 'object') return null;
            const kind = typeof raw.kind === 'string' && VALID_KINDS[raw.kind] ? raw.kind : 'pattern';
            const mediaURL = typeof raw.mediaURL === 'string' && raw.mediaURL.length > 0 ? raw.mediaURL : null;
            const width = typeof raw.width === 'number' && Number.isFinite(raw.width) && raw.width > 0 ? Math.round(raw.width) : 640;
            const height = typeof raw.height === 'number' && Number.isFinite(raw.height) && raw.height > 0 ? Math.round(raw.height) : 480;
            const fps = typeof raw.fps === 'number' && Number.isFinite(raw.fps) && raw.fps > 0 ? Math.round(raw.fps) : 30;
            return { mediaURL, kind, width, height, fps };
          };

          if (G[STATE_KEY] && typeof G.__autowebSetFakeMedia === 'function') {
            G.__autowebSetFakeMedia(INITIAL_CONFIG);
            return;
          }

          const state = {
            config: normalizeConfig(INITIAL_CONFIG),
            activePipes: new Set(),
          };
          try {
            Object.defineProperty(G, STATE_KEY, { value: state, configurable: true });
          } catch (_) {
            G[STATE_KEY] = state;
          }

          const hasVideo = (cfg) => !!cfg && (cfg.kind === 'video' || cfg.kind === 'both' || cfg.kind === 'pattern');
          const hasAudio = (cfg) => !!cfg && (cfg.kind === 'audio' || cfg.kind === 'both' || cfg.kind === 'pattern');

          const makeError = (name, message) => {
            if (typeof DOMException === 'function') return new DOMException(message, name);
            const err = new Error(message);
            err.name = name;
            return err;
          };

          const constraintNumber = (constraint, key) => {
            if (!constraint || typeof constraint !== 'object') return null;
            const val = constraint[key];
            if (typeof val === 'number' && Number.isFinite(val) && val > 0) return val;
            if (val && typeof val === 'object') {
              const candidate = val.exact ?? val.ideal ?? val.max;
              if (typeof candidate === 'number' && Number.isFinite(candidate) && candidate > 0) return candidate;
            }
            return null;
          };

          const CAMERA_META = {
            deviceId: 'autoweb-fake-camera',
            kind: 'videoinput',
            label: 'Autoweb Fake Camera',
            groupId: 'autoweb-fake-video-group',
          };

          const MIC_META = {
            deviceId: 'autoweb-fake-microphone',
            kind: 'audioinput',
            label: 'Autoweb Fake Microphone',
            groupId: 'autoweb-fake-audio-group',
          };

          const makeDeviceInfo = (meta) => {
            const Ctor = (typeof InputDeviceInfo === 'function' && InputDeviceInfo) ||
              (typeof MediaDeviceInfo === 'function' && MediaDeviceInfo) || null;
            const info = Ctor && Ctor.prototype ? Object.create(Ctor.prototype) : {};
            const fields = {
              deviceId: meta.deviceId,
              kind: meta.kind,
              label: meta.label,
              groupId: meta.groupId,
            };
            for (const [k, v] of Object.entries(fields)) {
              Object.defineProperty(info, k, { value: v, enumerable: true, configurable: true });
            }
            Object.defineProperty(info, 'toJSON', {
              value: () => ({ ...fields }),
              configurable: true,
            });
            Object.defineProperty(info, 'getCapabilities', {
              value: () => ({ deviceId: meta.deviceId, groupId: meta.groupId }),
              configurable: true,
            });
            return info;
          };

          const makeMediaStream = (tracks) => {
            if (typeof MediaStream === 'function') {
              try {
                return new MediaStream(tracks);
              } catch (_) {}
            }
            const list = tracks.slice();
            return {
              id: 'autoweb-stream-' + Math.random().toString(36).slice(2, 10),
              get active() { return list.some((t) => t && t.readyState !== 'ended'); },
              getTracks: () => list.slice(),
              getVideoTracks: () => list.filter((t) => t && t.kind === 'video'),
              getAudioTracks: () => list.filter((t) => t && t.kind === 'audio'),
            };
          };

          const finishPipeTrack = (pipe) => {
            if (!pipe) return;
            pipe.live = Math.max(0, pipe.live - 1);
            if (pipe.live === 0) {
              state.activePipes.delete(pipe);
              const stops = pipe.stops.splice(0, pipe.stops.length);
              for (const fn of stops) {
                try { fn(); } catch (_) {}
              }
              pipe.mediaElements.length = 0;
            }
          };

          const attachTrack = (track, meta, settings, pipe) => {
            if (!track || typeof track !== 'object') return track;
            pipe.live += 1;
            let stopped = false;
            const origStop = typeof track.stop === 'function' ? track.stop.bind(track) : null;
            const origClone = typeof track.clone === 'function' ? track.clone.bind(track) : null;
            const origGetSettings = typeof track.getSettings === 'function' ? track.getSettings.bind(track) : null;
            const markStopped = () => {
              if (stopped) return;
              stopped = true;
              finishPipeTrack(pipe);
            };
            try {
              Object.defineProperty(track, 'label', {
                configurable: true,
                enumerable: true,
                get: () => meta.label,
              });
            } catch (_) {}
            try {
              Object.defineProperty(track, 'getSettings', {
                configurable: true,
                writable: true,
                enumerable: true,
                value: () => {
                  const base = origGetSettings ? origGetSettings() : {};
                  return Object.assign({}, base, settings, {
                    deviceId: meta.deviceId,
                    groupId: meta.groupId,
                  });
                },
              });
            } catch (_) {}
            try {
              Object.defineProperty(track, 'stop', {
                configurable: true,
                writable: true,
                enumerable: true,
                value: () => {
                  if (origStop) origStop();
                  markStopped();
                },
              });
            } catch (_) {}
            if (origClone) {
              try {
                Object.defineProperty(track, 'clone', {
                  configurable: true,
                  writable: true,
                  enumerable: true,
                  value: () => {
                    const copy = origClone();
                    return stopped ? copy : attachTrack(copy, meta, settings, pipe);
                  },
                });
              } catch (_) {}
            }
            if (typeof track.addEventListener === 'function') {
              track.addEventListener('ended', markStopped, { once: true });
            }
            return track;
          };

          const drawTestPattern = (ctx, width, height, frame) => {
            if (!ctx) return;
            const bars = ['#e5e5e5', '#f2e205', '#00d4ff', '#16db65', '#e040fb', '#ff3b30', '#007aff'];
            const barWidth = width / bars.length;
            for (let i = 0; i < bars.length; i += 1) {
              ctx.fillStyle = bars[i];
              ctx.fillRect(Math.floor(i * barWidth), 0, Math.ceil(barWidth), height);
            }
            ctx.fillStyle = 'rgba(0, 0, 0, 0.45)';
            ctx.fillRect(0, height - 44, width, 44);
            const boxSize = Math.max(16, Math.round(Math.min(width, height) * 0.08));
            const x = (frame * 7) % Math.max(1, width - boxSize);
            const y = Math.round(height * 0.42 + Math.sin(frame * 0.12) * height * 0.18);
            ctx.fillStyle = '#ffffff';
            ctx.fillRect(x, y, boxSize, boxSize);
            if (typeof ctx.fillText === 'function') {
              ctx.fillStyle = '#ffffff';
              ctx.font = '16px monospace';
              ctx.fillText('autoweb fake camera #' + frame, 12, height - 16);
            }
          };

          const createPatternVideoTrack = (cfg, videoConstraint, pipe) => {
            if (typeof document === 'undefined' || typeof document.createElement !== 'function') {
              throw makeError('NotReadableError', 'document.createElement is unavailable for fake camera');
            }
            const width = Math.round(constraintNumber(videoConstraint, 'width') || cfg.width);
            const height = Math.round(constraintNumber(videoConstraint, 'height') || cfg.height);
            const fps = Math.round(constraintNumber(videoConstraint, 'frameRate') || cfg.fps);
            const canvas = document.createElement('canvas');
            canvas.width = width;
            canvas.height = height;
            const ctx = typeof canvas.getContext === 'function' ? canvas.getContext('2d') : null;
            let frame = 0;
            let timer = null;
            let liveVideoEl = null;

            const render = () => {
              frame += 1;
              if (liveVideoEl && liveVideoEl.readyState >= 2 && ctx && typeof ctx.drawImage === 'function') {
                try {
                  ctx.drawImage(liveVideoEl, 0, 0, canvas.width, canvas.height);
                  return;
                } catch (_) {}
              }
              drawTestPattern(ctx, canvas.width, canvas.height, frame);
            };

            const startTimer = (targetFPS) => {
              if (timer !== null && typeof clearInterval === 'function') clearInterval(timer);
              const intervalMs = Math.max(16, Math.round(1000 / Math.max(1, targetFPS)));
              if (typeof setInterval === 'function') timer = setInterval(render, intervalMs);
            };

            render();
            startTimer(fps);

            const capture = canvas.captureStream || canvas.mozCaptureStream;
            if (typeof capture !== 'function') {
              if (timer !== null && typeof clearInterval === 'function') clearInterval(timer);
              throw makeError('NotReadableError', 'HTMLCanvasElement.captureStream is unavailable');
            }
            const stream = capture.call(canvas, fps);
            const track = stream && typeof stream.getVideoTracks === 'function' ? stream.getVideoTracks()[0] : null;
            if (!track) {
              if (timer !== null && typeof clearInterval === 'function') clearInterval(timer);
              throw makeError('NotReadableError', 'Canvas captureStream produced no video track');
            }

            pipe.onConfigUpdate.push((next) => {
              if (!next) {
                if (liveVideoEl) {
                  try { liveVideoEl.pause?.(); } catch (_) {}
                  liveVideoEl = null;
                }
                return;
              }
              canvas.width = next.width;
              canvas.height = next.height;
              startTimer(next.fps);
              if (next.mediaURL && hasVideo(next) && next.kind !== 'pattern') {
                if (!liveVideoEl) {
                  liveVideoEl = document.createElement('video');
                  liveVideoEl.loop = true;
                  liveVideoEl.muted = true;
                  liveVideoEl.playsInline = true;
                  liveVideoEl.autoplay = true;
                  liveVideoEl.crossOrigin = 'anonymous';
                }
                if (liveVideoEl.src !== next.mediaURL) {
                  liveVideoEl.src = next.mediaURL;
                  if (typeof liveVideoEl.load === 'function') liveVideoEl.load();
                  const p = typeof liveVideoEl.play === 'function' ? liveVideoEl.play() : null;
                  if (p && typeof p.catch === 'function') p.catch(() => {});
                }
              } else if (liveVideoEl) {
                try { liveVideoEl.pause?.(); } catch (_) {}
                liveVideoEl = null;
              }
            });

            pipe.stops.push(() => {
              if (timer !== null && typeof clearInterval === 'function') clearInterval(timer);
              timer = null;
              if (liveVideoEl) {
                try { liveVideoEl.pause?.(); } catch (_) {}
                try { liveVideoEl.removeAttribute?.('src'); liveVideoEl.load?.(); } catch (_) {}
                liveVideoEl = null;
              }
            });

            return attachTrack(track, CAMERA_META, {
              width,
              height,
              frameRate: fps,
              aspectRatio: width / height,
              facingMode: 'user',
            }, pipe);
          };

          const createPatternAudioTrack = (pipe) => {
            const AudioCtx = G.AudioContext || G.webkitAudioContext;
            if (typeof AudioCtx !== 'function') {
              throw makeError('NotReadableError', 'AudioContext is unavailable for fake microphone');
            }
            const audioCtx = new AudioCtx();
            const osc = audioCtx.createOscillator();
            const gain = audioCtx.createGain();
            const dest = audioCtx.createMediaStreamDestination();
            osc.type = 'sine';
            if (osc.frequency && typeof osc.frequency === 'object') osc.frequency.value = 440;
            if (gain.gain && typeof gain.gain === 'object') gain.gain.value = 0.05;
            osc.connect(gain);
            gain.connect(dest);
            osc.start();
            if (typeof audioCtx.resume === 'function') {
              const p = audioCtx.resume();
              if (p && typeof p.catch === 'function') p.catch(() => {});
            }
            const track = dest.stream && typeof dest.stream.getAudioTracks === 'function'
              ? dest.stream.getAudioTracks()[0]
              : null;
            if (!track) {
              try { osc.stop(); } catch (_) {}
              try { audioCtx.close?.(); } catch (_) {}
              throw makeError('NotReadableError', 'MediaStreamAudioDestinationNode produced no audio track');
            }
            pipe.stops.push(() => {
              try { osc.stop(); } catch (_) {}
              try { osc.disconnect?.(); } catch (_) {}
              try { gain.disconnect?.(); } catch (_) {}
              try { audioCtx.close?.(); } catch (_) {}
            });
            return attachTrack(track, MIC_META, {
              sampleRate: audioCtx.sampleRate || 48000,
              channelCount: 1,
              echoCancellation: false,
              autoGainControl: false,
              noiseSuppression: false,
            }, pipe);
          };

          const waitMediaReady = (el) => new Promise((resolve, reject) => {
            if (el.error) {
              reject(makeError('NotReadableError', 'Fake media source failed to load'));
              return;
            }
            if (typeof el.readyState === 'number' && el.readyState >= 1) {
              resolve();
              return;
            }
            let settled = false;
            let timer = null;
            const cleanup = () => {
              if (timer !== null && typeof clearTimeout === 'function') clearTimeout(timer);
              if (typeof el.removeEventListener === 'function') {
                el.removeEventListener('loadedmetadata', onReady);
                el.removeEventListener('canplay', onReady);
                el.removeEventListener('error', onError);
              }
            };
            const onReady = () => {
              if (settled) return;
              settled = true;
              cleanup();
              resolve();
            };
            const onError = () => {
              if (settled) return;
              settled = true;
              cleanup();
              reject(makeError('NotReadableError', 'Fake media source failed to load'));
            };
            if (typeof el.addEventListener === 'function') {
              el.addEventListener('loadedmetadata', onReady);
              el.addEventListener('canplay', onReady);
              el.addEventListener('error', onError);
              if (typeof setTimeout === 'function') timer = setTimeout(onReady, 3000);
            } else {
              resolve();
            }
          });

          const createElementMediaTracks = async (cfg, wantVideo, wantAudio, videoConstraint, pipe) => {
            if (typeof document === 'undefined' || typeof document.createElement !== 'function') {
              throw makeError('NotReadableError', 'document.createElement is unavailable for fake media');
            }
            const tag = wantVideo || cfg.kind === 'video' || cfg.kind === 'both' ? 'video' : 'audio';
            const el = document.createElement(tag);
            el.loop = true;
            el.autoplay = true;
            el.muted = !wantAudio;
            if (tag === 'video') el.playsInline = true;
            el.crossOrigin = 'anonymous';
            el.preload = 'auto';
            el.src = cfg.mediaURL;

            pipe.mediaElements.push({ el, tag });
            pipe.stops.push(() => {
              try { el.pause?.(); } catch (_) {}
              try { el.removeAttribute?.('src'); } catch (_) {}
              try { el.load?.(); } catch (_) {}
            });

            await waitMediaReady(el);
            if (typeof el.play === 'function') {
              const p = el.play();
              if (p && typeof p.catch === 'function') await p.catch(() => {});
            }

            const captureFn = el.captureStream || el.mozCaptureStream;
            const captured = typeof captureFn === 'function' ? captureFn.call(el) : null;
            const tracks = [];

            if (wantVideo) {
              const width = Math.round(constraintNumber(videoConstraint, 'width') || el.videoWidth || cfg.width);
              const height = Math.round(constraintNumber(videoConstraint, 'height') || el.videoHeight || cfg.height);
              const fps = Math.round(constraintNumber(videoConstraint, 'frameRate') || cfg.fps);
              const capturedVideo = captured && typeof captured.getVideoTracks === 'function'
                ? captured.getVideoTracks()[0]
                : null;
              if (capturedVideo) {
                tracks.push(attachTrack(capturedVideo, CAMERA_META, {
                  width,
                  height,
                  frameRate: fps,
                  aspectRatio: width / height,
                  facingMode: 'user',
                }, pipe));
              } else {
                const canvas = document.createElement('canvas');
                canvas.width = width;
                canvas.height = height;
                const ctx = typeof canvas.getContext === 'function' ? canvas.getContext('2d') : null;
                let timer = null;
                const draw = () => {
                  if (ctx && typeof ctx.drawImage === 'function') {
                    try { ctx.drawImage(el, 0, 0, canvas.width, canvas.height); } catch (_) {}
                  }
                };
                draw();
                if (typeof setInterval === 'function') {
                  timer = setInterval(draw, Math.max(16, Math.round(1000 / Math.max(1, fps))));
                }
                pipe.stops.push(() => {
                  if (timer !== null && typeof clearInterval === 'function') clearInterval(timer);
                });
                const canvasCapture = canvas.captureStream || canvas.mozCaptureStream;
                const canvasStream = typeof canvasCapture === 'function' ? canvasCapture.call(canvas, fps) : null;
                const canvasTrack = canvasStream && typeof canvasStream.getVideoTracks === 'function'
                  ? canvasStream.getVideoTracks()[0]
                  : null;
                if (!canvasTrack) {
                  throw makeError('NotReadableError', 'Fake video element produced no video track');
                }
                tracks.push(attachTrack(canvasTrack, CAMERA_META, {
                  width,
                  height,
                  frameRate: fps,
                  aspectRatio: width / height,
                  facingMode: 'user',
                }, pipe));
              }
            }

            if (wantAudio) {
              const capturedAudio = captured && typeof captured.getAudioTracks === 'function'
                ? captured.getAudioTracks()[0]
                : null;
              if (capturedAudio) {
                tracks.push(attachTrack(capturedAudio, MIC_META, {
                  echoCancellation: false,
                  autoGainControl: false,
                  noiseSuppression: false,
                }, pipe));
              } else {
                const AudioCtx = G.AudioContext || G.webkitAudioContext;
                if (typeof AudioCtx === 'function') {
                  const audioCtx = new AudioCtx();
                  if (typeof audioCtx.createMediaElementSource === 'function') {
                    const src = audioCtx.createMediaElementSource(el);
                    const dest = audioCtx.createMediaStreamDestination();
                    src.connect(dest);
                    const audioTrack = dest.stream && typeof dest.stream.getAudioTracks === 'function'
                      ? dest.stream.getAudioTracks()[0]
                      : null;
                    if (audioTrack) {
                      pipe.stops.push(() => {
                        try { src.disconnect?.(); } catch (_) {}
                        try { audioCtx.close?.(); } catch (_) {}
                      });
                      tracks.push(attachTrack(audioTrack, MIC_META, {
                        sampleRate: audioCtx.sampleRate || 48000,
                        echoCancellation: false,
                        autoGainControl: false,
                        noiseSuppression: false,
                      }, pipe));
                    } else {
                      try { audioCtx.close?.(); } catch (_) {}
                      tracks.push(createPatternAudioTrack(pipe));
                    }
                  } else {
                    try { audioCtx.close?.(); } catch (_) {}
                    tracks.push(createPatternAudioTrack(pipe));
                  }
                } else {
                  throw makeError('NotReadableError', 'Fake audio element produced no audio track');
                }
              }
            }

            return tracks;
          };

          const fakeGetUserMedia = async (constraints) => {
            const wantVideo = !!(constraints && constraints.video);
            const wantAudio = !!(constraints && constraints.audio);
            if (!wantVideo && !wantAudio) {
              throw new TypeError('At least one of audio and video must be requested');
            }
            const cfg = state.config;
            if (!cfg) {
              throw makeError('NotFoundError', 'Requested device not found');
            }
            if (wantVideo && !hasVideo(cfg)) {
              throw makeError('NotFoundError', 'Requested video device not found');
            }
            if (wantAudio && !hasAudio(cfg)) {
              throw makeError('NotFoundError', 'Requested audio device not found');
            }

            const pipe = { live: 0, mediaElements: [], onConfigUpdate: [], stops: [] };
            state.activePipes.add(pipe);
            try {
              const useElement = cfg.kind !== 'pattern' && typeof cfg.mediaURL === 'string' && cfg.mediaURL.length > 0;
              let tracks;
              if (useElement) {
                tracks = await createElementMediaTracks(cfg, wantVideo, wantAudio, constraints.video, pipe);
              } else {
                tracks = [];
                if (wantVideo) tracks.push(createPatternVideoTrack(cfg, constraints.video, pipe));
                if (wantAudio) tracks.push(createPatternAudioTrack(pipe));
              }
              return makeMediaStream(tracks);
            } catch (err) {
              state.activePipes.delete(pipe);
              const stops = pipe.stops.splice(0, pipe.stops.length);
              for (const fn of stops) {
                try { fn(); } catch (_) {}
              }
              throw err;
            }
          };

          const fakeEnumerateDevices = async () => {
            const cfg = state.config;
            if (!cfg) return [];
            const devices = [];
            if (hasVideo(cfg)) devices.push(makeDeviceInfo(CAMERA_META));
            if (hasAudio(cfg)) devices.push(makeDeviceInfo(MIC_META));
            return devices;
          };

          const ensureMediaDevices = () => {
            if (typeof navigator === 'undefined' || !navigator) return null;
            if (navigator.mediaDevices) return navigator.mediaDevices;
            let md;
            if (typeof EventTarget === 'function' && typeof MediaDevices === 'function' && MediaDevices.prototype) {
              md = Object.setPrototypeOf(new EventTarget(), MediaDevices.prototype);
            } else {
              md = {};
            }
            try {
              Object.defineProperty(navigator, 'mediaDevices', {
                configurable: true,
                enumerable: true,
                get: () => md,
              });
            } catch (_) {
              try {
                if (typeof Navigator === 'function' && Navigator.prototype) {
                  Object.defineProperty(Navigator.prototype, 'mediaDevices', {
                    configurable: true,
                    enumerable: true,
                    get: () => md,
                  });
                }
              } catch (_) {}
            }
            return navigator.mediaDevices || md;
          };

          const patchMethod = (target, name, fn) => {
            if (!target) return;
            const desc = Object.getOwnPropertyDescriptor(target, name);
            if (desc && desc.configurable === false && desc.writable === false) return;
            try {
              Object.defineProperty(target, name, {
                configurable: true,
                writable: true,
                enumerable: desc ? desc.enumerable : true,
                value: fn,
              });
            } catch (_) {
              try { target[name] = fn; } catch (_) {}
            }
          };

          const md = ensureMediaDevices();
          if (typeof MediaDevices === 'function' && MediaDevices.prototype) {
            patchMethod(MediaDevices.prototype, 'getUserMedia', fakeGetUserMedia);
            patchMethod(MediaDevices.prototype, 'enumerateDevices', fakeEnumerateDevices);
          }
          if (md) {
            if (Object.prototype.hasOwnProperty.call(md, 'getUserMedia') || md.getUserMedia !== fakeGetUserMedia) {
              patchMethod(md, 'getUserMedia', fakeGetUserMedia);
            }
            if (Object.prototype.hasOwnProperty.call(md, 'enumerateDevices') || md.enumerateDevices !== fakeEnumerateDevices) {
              patchMethod(md, 'enumerateDevices', fakeEnumerateDevices);
            }
          }

          const notifyDeviceChange = () => {
            const target = typeof navigator !== 'undefined' && navigator ? navigator.mediaDevices : null;
            if (!target) return;
            const event = typeof Event === 'function' ? new Event('devicechange') : { type: 'devicechange' };
            try {
              if (typeof target.dispatchEvent === 'function') {
                target.dispatchEvent(event);
              } else if (typeof target.ondevicechange === 'function') {
                target.ondevicechange(event);
              }
            } catch (_) {}
          };

          G.__autowebSetFakeMedia = (nextConfig) => {
            const normalized = normalizeConfig(nextConfig);
            state.config = normalized;
            for (const pipe of state.activePipes) {
              for (const fn of pipe.onConfigUpdate) {
                try { fn(normalized); } catch (_) {}
              }
              if (normalized && normalized.mediaURL) {
                for (const item of pipe.mediaElements) {
                  if (item.el && item.el.src !== normalized.mediaURL) {
                    try {
                      item.el.src = normalized.mediaURL;
                      if (typeof item.el.load === 'function') item.el.load();
                      const p = typeof item.el.play === 'function' ? item.el.play() : null;
                      if (p && typeof p.catch === 'function') p.catch(() => {});
                    } catch (_) {}
                  }
                }
              }
            }
            notifyDeviceChange();
            return normalized;
          };
        })();
        """
    }
}
