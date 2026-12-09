import Foundation
import JavaScriptCore
import Testing
import AutowebCore

// MARK: - GeoLocation tests

@Test func geoLocationParsesValidCoordinatesAndDefaultAccuracy() throws {
    let sf = try GeoLocation.parse(latitude: "37.7749", longitude: "-122.4194")
    #expect(sf == GeoLocation(latitude: 37.7749, longitude: -122.4194, accuracy: 10))
    #expect(sf.accuracy == 10)

    let custom = try GeoLocation.parse(latitude: " 51.5074 ", longitude: " -0.1278 ", accuracy: " 2.5 ")
    #expect(custom == GeoLocation(latitude: 51.5074, longitude: -0.1278, accuracy: 2.5))

    let minBounds = try GeoLocation.parse(latitude: "-90", longitude: "-180", accuracy: "0.001")
    #expect(minBounds == GeoLocation(latitude: -90, longitude: -180, accuracy: 0.001))

    let maxBounds = try GeoLocation.parse(latitude: "90", longitude: "180", accuracy: "1000")
    #expect(maxBounds == GeoLocation(latitude: 90, longitude: 180, accuracy: 1000))

    let zero = try GeoLocation.parse(latitude: "0", longitude: "0")
    #expect(zero == GeoLocation(latitude: 0, longitude: 0, accuracy: 10))
}

@Test func geoLocationRejectsOutOfRangeAndMalformedInputs() {
    // Latitude bounds and non-finite / malformed values
    #expect(throws: Failure.self) { try GeoLocation.parse(latitude: "-90.0001", longitude: "0") }
    #expect(throws: Failure.self) { try GeoLocation.parse(latitude: "90.0001", longitude: "0") }
    #expect(throws: Failure.self) { try GeoLocation.parse(latitude: "abc", longitude: "0") }
    #expect(throws: Failure.self) { try GeoLocation.parse(latitude: "", longitude: "0") }
    #expect(throws: Failure.self) { try GeoLocation.parse(latitude: "NaN", longitude: "0") }
    #expect(throws: Failure.self) { try GeoLocation.parse(latitude: "Infinity", longitude: "0") }
    #expect(throws: Failure.self) { try GeoLocation.parse(latitude: "-Infinity", longitude: "0") }

    // Longitude bounds and non-finite / malformed values
    #expect(throws: Failure.self) { try GeoLocation.parse(latitude: "0", longitude: "-180.0001") }
    #expect(throws: Failure.self) { try GeoLocation.parse(latitude: "0", longitude: "180.0001") }
    #expect(throws: Failure.self) { try GeoLocation.parse(latitude: "0", longitude: "nope") }
    #expect(throws: Failure.self) { try GeoLocation.parse(latitude: "0", longitude: "   ") }
    #expect(throws: Failure.self) { try GeoLocation.parse(latitude: "0", longitude: "nan") }
    #expect(throws: Failure.self) { try GeoLocation.parse(latitude: "0", longitude: "inf") }

    // Accuracy must be finite and strictly greater than 0
    #expect(throws: Failure.self) { try GeoLocation.parse(latitude: "0", longitude: "0", accuracy: "0") }
    #expect(throws: Failure.self) { try GeoLocation.parse(latitude: "0", longitude: "0", accuracy: "-1") }
    #expect(throws: Failure.self) { try GeoLocation.parse(latitude: "0", longitude: "0", accuracy: "-0.001") }
    #expect(throws: Failure.self) { try GeoLocation.parse(latitude: "0", longitude: "0", accuracy: "") }
    #expect(throws: Failure.self) { try GeoLocation.parse(latitude: "0", longitude: "0", accuracy: "bad") }
    #expect(throws: Failure.self) { try GeoLocation.parse(latitude: "0", longitude: "0", accuracy: "NaN") }
    #expect(throws: Failure.self) { try GeoLocation.parse(latitude: "0", longitude: "0", accuracy: "Infinity") }
}

@Test func geoLocationCDPParamsAndCodableRoundTrip() throws {
    let loc = GeoLocation(latitude: 35.6762, longitude: 139.6503, accuracy: 25)
    let params = loc.cdpParams()
    #expect(params.count == 3)
    #expect(params["latitude"] as? Double == 35.6762)
    #expect(params["longitude"] as? Double == 139.6503)
    #expect(params["accuracy"] as? Double == 25)

    let data = try JSONEncoder().encode(loc)
    let decoded = try JSONDecoder().decode(GeoLocation.self, from: data)
    #expect(decoded == loc)

    // Missing accuracy in JSON defaults to 10.
    let partial = try JSONDecoder().decode(GeoLocation.self, from: Data(#"{"latitude":12.5,"longitude":-34.25}"#.utf8))
    #expect(partial == GeoLocation(latitude: 12.5, longitude: -34.25, accuracy: 10))
}

// MARK: - FakeMediaConfig tests

@Test func fakeMediaConfigDefaultsAndCodableRoundTrip() throws {
    let defaults = FakeMediaConfig()
    #expect(defaults.mediaURL == nil)
    #expect(defaults.kind == .pattern)
    #expect(defaults.width == 640)
    #expect(defaults.height == 480)
    #expect(defaults.fps == 30)

    let configs: [FakeMediaConfig] = [
        FakeMediaConfig(mediaURL: nil, kind: .pattern),
        FakeMediaConfig(mediaURL: "http://127.0.0.1:8765/cam.mp4", kind: .video, width: 1280, height: 720, fps: 24),
        FakeMediaConfig(mediaURL: "data:audio/wav;base64,UklGRg==", kind: .audio),
        FakeMediaConfig(mediaURL: "data:video/mp4;base64,AAAA", kind: .both, width: 1920, height: 1080, fps: 60),
    ]
    for cfg in configs {
        let data = try JSONEncoder().encode(cfg)
        let decoded = try JSONDecoder().decode(FakeMediaConfig.self, from: data)
        #expect(decoded == cfg)
    }

    let minimal = try JSONDecoder().decode(FakeMediaConfig.self, from: Data(#"{"kind":"video"}"#.utf8))
    #expect(minimal == FakeMediaConfig(mediaURL: nil, kind: .video, width: 640, height: 480, fps: 30))
}

// MARK: - FakeMediaScripts JavaScriptCore syntax & runtime tests

@Test func fakeMediaShimScriptsAreValidJavaScriptInJSC() throws {
    let configs: [FakeMediaConfig] = [
        FakeMediaConfig(mediaURL: nil, kind: .pattern),
        FakeMediaConfig(mediaURL: "http://127.0.0.1:9999/clip.mp4", kind: .video, width: 1280, height: 720, fps: 60),
        FakeMediaConfig(mediaURL: "data:audio/mpeg;base64,//uQxAAAA", kind: .audio),
        FakeMediaConfig(mediaURL: "http://localhost:8080/a'b\"c\\d\n\u{2028}\u{2029}.webm", kind: .both, width: 800, height: 600, fps: 15),
    ]
    for cfg in configs {
        for script in [FakeMediaScripts.shimScript(config: cfg), FakeMediaScripts.updateScript(config: cfg)] {
            let context = try #require(JSContext())
            context.evaluateScript("new Function(\(PageScripts.jsString(script)))")
            #expect(context.exception == nil, "JS syntax error: \(context.exception?.toString() ?? "")")
        }
    }
}

/// Minimal mock browser environment in JavaScriptCore to exercise `FakeMediaScripts.shimScript`.
private func makeMediaHarnessContext(withInitialMediaDevices: Bool = true) throws -> JSContext {
    let context = try #require(JSContext())
    var exception: String?
    context.exceptionHandler = { _, exc in exception = exc?.toString() }

    let harness = """
    const window = globalThis;
    const __state = {
      elements: [],
      intervals: new Map(),
      nextIntervalId: 1,
      clearedIntervals: [],
      audioContexts: [],
      deviceChangeEvents: 0,
    };
    window.__state = __state;

    window.setInterval = (fn, ms) => {
      const id = __state.nextIntervalId++;
      __state.intervals.set(id, { fn, ms });
      return id;
    };
    window.clearInterval = (id) => {
      __state.intervals.delete(id);
      __state.clearedIntervals.push(id);
    };
    window.setTimeout = (fn) => { return 1; };
    window.clearTimeout = () => {};

    const makeMockTrack = (kind, sourceTag) => {
      const track = {
        kind,
        sourceTag,
        readyState: 'live',
        label: 'native-' + kind,
        stoppedCount: 0,
        getSettings() { return { sourceTag }; },
        stop() { this.readyState = 'ended'; this.stoppedCount += 1; },
        clone() { return makeMockTrack(kind, sourceTag + ':clone'); },
      };
      return track;
    };

    window.MediaStream = function MediaStream(tracks = []) {
      this._tracks = tracks.slice();
      this.id = 'mock-stream';
    };
    window.MediaStream.prototype.getTracks = function () { return this._tracks.slice(); };
    window.MediaStream.prototype.getVideoTracks = function () { return this._tracks.filter((t) => t.kind === 'video'); };
    window.MediaStream.prototype.getAudioTracks = function () { return this._tracks.filter((t) => t.kind === 'audio'); };

    window.AudioContext = function AudioContext() {
      this.sampleRate = 48000;
      this.closed = false;
      this.oscStarted = false;
      this.oscStopped = false;
      this.resumed = false;
      __state.audioContexts.push(this);
    };
    window.AudioContext.prototype.createOscillator = function () {
      const self = this;
      return {
        type: 'sine',
        frequency: { value: 440 },
        connect() {},
        disconnect() {},
        start() { self.oscStarted = true; },
        stop() { self.oscStopped = true; },
      };
    };
    window.AudioContext.prototype.createGain = function () {
      return { gain: { value: 1 }, connect() {}, disconnect() {} };
    };
    window.AudioContext.prototype.createMediaStreamDestination = function () {
      return { stream: new window.MediaStream([makeMockTrack('audio', 'oscillator')]) };
    };
    window.AudioContext.prototype.resume = function () {
      this.resumed = true;
      return Promise.resolve();
    };
    window.AudioContext.prototype.close = function () {
      this.closed = true;
      return Promise.resolve();
    };

    window.document = {
      createElement(tag) {
        const lower = String(tag).toLowerCase();
        if (lower === 'canvas') {
          const drawCalls = [];
          const el = {
            tagName: 'CANVAS',
            width: 0,
            height: 0,
            drawCalls,
            captureFPS: null,
            getContext() {
              return {
                fillStyle: '',
                font: '',
                fillRect(x, y, w, h) { drawCalls.push(['fillRect', x, y, w, h]); },
                fillText(text, x, y) { drawCalls.push(['fillText', text, x, y]); },
                drawImage() { drawCalls.push(['drawImage']); },
              };
            },
            captureStream(fps) {
              this.captureFPS = fps;
              return new window.MediaStream([makeMockTrack('video', 'canvas')]);
            },
          };
          __state.elements.push(el);
          return el;
        }
        const el = {
          tagName: lower.toUpperCase(),
          loop: false,
          autoplay: false,
          muted: false,
          playsInline: false,
          crossOrigin: null,
          preload: '',
          src: '',
          readyState: 2,
          videoWidth: 640,
          videoHeight: 480,
          playCount: 0,
          pauseCount: 0,
          loadCount: 0,
          captureCount: 0,
          play() { this.playCount += 1; return Promise.resolve(); },
          pause() { this.pauseCount += 1; },
          load() { this.loadCount += 1; },
          removeAttribute(name) { if (name === 'src') this.src = ''; },
          captureStream() {
            this.captureCount += 1;
            const tracks = [];
            if (lower === 'video') {
              tracks.push(makeMockTrack('video', 'video-el'));
              if (!this.muted) tracks.push(makeMockTrack('audio', 'video-el-audio'));
            } else {
              tracks.push(makeMockTrack('audio', 'audio-el'));
            }
            return new window.MediaStream(tracks);
          },
        };
        __state.elements.push(el);
        return el;
      },
    };

    window.navigator = \(withInitialMediaDevices ? "{ mediaDevices: { dispatchEvent(ev) { if (ev && ev.type === 'devicechange') __state.deviceChangeEvents += 1; } } }" : "{}");
    """

    context.evaluateScript(harness)
    #expect(exception == nil, "Harness error: \(exception ?? "")")
    return context
}

/// Evaluates an expression returning a Promise in JSC and decodes the resolved JSON payload (or caught error).
private func evalPromiseJSON(_ context: JSContext, _ expression: String) throws -> [String: Any] {
    var rawResult: String?
    let capture: @convention(block) (String) -> Void = { rawResult = $0 }
    context.setObject(capture, forKeyedSubscript: "__capturePromise" as NSString)
    let wrapper = """
    Promise.resolve().then(() => (\(expression)))
      .then((value) => __capturePromise(JSON.stringify({ ok: true, value })))
      .catch((err) => __capturePromise(JSON.stringify({ ok: false, name: err?.name || 'Error', message: err?.message || String(err) })));
    """
    context.evaluateScript(wrapper)
    let raw = try #require(rawResult)
    return try #require(JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any])
}

@Test func fakeMediaPatternModeEnumeratesCapturesAndCleansUp() throws {
    let context = try makeMediaHarnessContext()
    let config = FakeMediaConfig(mediaURL: nil, kind: .pattern, width: 800, height: 600, fps: 25)
    context.evaluateScript(FakeMediaScripts.shimScript(config: config))
    #expect(context.exception == nil)

    // enumerateDevices lists both fake camera and fake microphone.
    let devicesRes = try evalPromiseJSON(context, "navigator.mediaDevices.enumerateDevices().then((ds) => ds.map((d) => d.toJSON()))")
    #expect(devicesRes["ok"] as? Bool == true)
    let devices = try #require(devicesRes["value"] as? [[String: Any]])
    #expect(devices.count == 2)
    #expect(devices.map { $0["kind"] as? String } == ["videoinput", "audioinput"])
    #expect(devices[0]["label"] as? String == "Autoweb Fake Camera")
    #expect(devices[1]["label"] as? String == "Autoweb Fake Microphone")

    // getUserMedia with both video and audio creates animated canvas + WebAudio oscillator.
    let gumRes = try evalPromiseJSON(context, """
    navigator.mediaDevices.getUserMedia({ video: true, audio: true }).then((stream) => {
      window.__stream = stream;
      const vt = stream.getVideoTracks()[0];
      const at = stream.getAudioTracks()[0];
      return {
        videoCount: stream.getVideoTracks().length,
        audioCount: stream.getAudioTracks().length,
        videoLabel: vt.label,
        audioLabel: at.label,
        videoSettings: vt.getSettings(),
        audioSettings: at.getSettings(),
        canvasWidth: __state.elements[0].width,
        canvasHeight: __state.elements[0].height,
        canvasFPS: __state.elements[0].captureFPS,
        drawCalls: __state.elements[0].drawCalls.length,
        activeIntervals: __state.intervals.size,
        oscStarted: __state.audioContexts[0].oscStarted,
      };
    })
    """)
    #expect(gumRes["ok"] as? Bool == true)
    let info = try #require(gumRes["value"] as? [String: Any])
    #expect(info["videoCount"] as? Int == 1)
    #expect(info["audioCount"] as? Int == 1)
    #expect(info["videoLabel"] as? String == "Autoweb Fake Camera")
    #expect(info["audioLabel"] as? String == "Autoweb Fake Microphone")
    #expect(info["canvasWidth"] as? Int == 800)
    #expect(info["canvasHeight"] as? Int == 600)
    #expect(info["canvasFPS"] as? Int == 25)
    #expect((info["drawCalls"] as? Int ?? 0) > 0)
    #expect(info["activeIntervals"] as? Int == 1)
    #expect(info["oscStarted"] as? Bool == true)

    let videoSettings = try #require(info["videoSettings"] as? [String: Any])
    #expect(videoSettings["width"] as? Int == 800)
    #expect(videoSettings["height"] as? Int == 600)
    #expect(videoSettings["frameRate"] as? Int == 25)
    #expect(videoSettings["deviceId"] as? String == "autoweb-fake-camera")

    // Cloning a track keeps the pipe alive when the original stops; stopping all tracks cleans up resources.
    context.evaluateScript("""
    const vt = window.__stream.getVideoTracks()[0];
    const at = window.__stream.getAudioTracks()[0];
    const clone = vt.clone();
    vt.stop();
    at.stop();
    window.__stillAlive = __state.intervals.size === 1 && !__state.audioContexts[0].closed;
    clone.stop();
    window.__cleanedUp = __state.intervals.size === 0 && __state.audioContexts[0].oscStopped && __state.audioContexts[0].closed;
    """)
    #expect(context.evaluateScript("window.__stillAlive")?.toBool() == true)
    #expect(context.evaluateScript("window.__cleanedUp")?.toBool() == true)

    // Empty constraints reject with TypeError.
    let emptyRes = try evalPromiseJSON(context, "navigator.mediaDevices.getUserMedia({})")
    #expect(emptyRes["ok"] as? Bool == false)
    #expect(emptyRes["name"] as? String == "TypeError")
}

@Test func fakeMediaElementCaptureForVideoAudioAndBoth() throws {
    // 1. Video-only URL
    let videoCtx = try makeMediaHarnessContext()
    let videoURL = "http://127.0.0.1:4321/loop.mp4"
    videoCtx.evaluateScript(FakeMediaScripts.shimScript(config: FakeMediaConfig(mediaURL: videoURL, kind: .video)))
    #expect(videoCtx.exception == nil)

    let vDevices = try evalPromiseJSON(videoCtx, "navigator.mediaDevices.enumerateDevices().then((ds) => ds.map((d) => d.kind))")
    #expect(vDevices["value"] as? [String] == ["videoinput"])

    let vStream = try evalPromiseJSON(videoCtx, """
    navigator.mediaDevices.getUserMedia({ video: true }).then((s) => ({
      vCount: s.getVideoTracks().length,
      aCount: s.getAudioTracks().length,
      tag: __state.elements[0].tagName,
      src: __state.elements[0].src,
      loop: __state.elements[0].loop,
      muted: __state.elements[0].muted,
      playsInline: __state.elements[0].playsInline,
      captureCount: __state.elements[0].captureCount,
      playCount: __state.elements[0].playCount,
    }))
    """)
    #expect(vStream["ok"] as? Bool == true)
    let vInfo = try #require(vStream["value"] as? [String: Any])
    #expect(vInfo["vCount"] as? Int == 1)
    #expect(vInfo["aCount"] as? Int == 0)
    #expect(vInfo["tag"] as? String == "VIDEO")
    #expect(vInfo["src"] as? String == videoURL)
    #expect(vInfo["loop"] as? Bool == true)
    #expect(vInfo["muted"] as? Bool == true)
    #expect(vInfo["playsInline"] as? Bool == true)
    #expect(vInfo["captureCount"] as? Int == 1)
    #expect(vInfo["playCount"] as? Int == 1)

    let vAudioDenied = try evalPromiseJSON(videoCtx, "navigator.mediaDevices.getUserMedia({ audio: true })")
    #expect(vAudioDenied["ok"] as? Bool == false)
    #expect(vAudioDenied["name"] as? String == "NotFoundError")

    // 2. Audio-only data URI
    let audioCtx = try makeMediaHarnessContext()
    let audioURI = "data:audio/wav;base64,UklGRg=="
    audioCtx.evaluateScript(FakeMediaScripts.shimScript(config: FakeMediaConfig(mediaURL: audioURI, kind: .audio)))
    #expect(audioCtx.exception == nil)

    let aDevices = try evalPromiseJSON(audioCtx, "navigator.mediaDevices.enumerateDevices().then((ds) => ds.map((d) => d.kind))")
    #expect(aDevices["value"] as? [String] == ["audioinput"])

    let aStream = try evalPromiseJSON(audioCtx, """
    navigator.mediaDevices.getUserMedia({ audio: true }).then((s) => ({
      vCount: s.getVideoTracks().length,
      aCount: s.getAudioTracks().length,
      tag: __state.elements[0].tagName,
      src: __state.elements[0].src,
      loop: __state.elements[0].loop,
      muted: __state.elements[0].muted,
      captureCount: __state.elements[0].captureCount,
    }))
    """)
    #expect(aStream["ok"] as? Bool == true)
    let aInfo = try #require(aStream["value"] as? [String: Any])
    #expect(aInfo["vCount"] as? Int == 0)
    #expect(aInfo["aCount"] as? Int == 1)
    #expect(aInfo["tag"] as? String == "AUDIO")
    #expect(aInfo["src"] as? String == audioURI)
    #expect(aInfo["loop"] as? Bool == true)
    #expect(aInfo["muted"] as? Bool == false)
    #expect(aInfo["captureCount"] as? Int == 1)

    let aVideoDenied = try evalPromiseJSON(audioCtx, "navigator.mediaDevices.getUserMedia({ video: true })")
    #expect(aVideoDenied["ok"] as? Bool == false)
    #expect(aVideoDenied["name"] as? String == "NotFoundError")

    // 3. Both (video + audio) from a single looped <video> element
    let bothCtx = try makeMediaHarnessContext()
    let bothURI = "data:video/mp4;base64,AAAA"
    bothCtx.evaluateScript(FakeMediaScripts.shimScript(config: FakeMediaConfig(mediaURL: bothURI, kind: .both)))
    #expect(bothCtx.exception == nil)

    let bStream = try evalPromiseJSON(bothCtx, """
    navigator.mediaDevices.getUserMedia({ video: true, audio: true }).then((s) => ({
      vCount: s.getVideoTracks().length,
      aCount: s.getAudioTracks().length,
      tag: __state.elements[0].tagName,
      src: __state.elements[0].src,
      muted: __state.elements[0].muted,
    }))
    """)
    #expect(bStream["ok"] as? Bool == true)
    let bInfo = try #require(bStream["value"] as? [String: Any])
    #expect(bInfo["vCount"] as? Int == 1)
    #expect(bInfo["aCount"] as? Int == 1)
    #expect(bInfo["tag"] as? String == "VIDEO")
    #expect(bInfo["src"] as? String == bothURI)
    #expect(bInfo["muted"] as? Bool == false)
}

@Test func fakeMediaHotSwapAndIdempotentReinjection() throws {
    let context = try makeMediaHarnessContext(withInitialMediaDevices: false)
    let firstURL = "http://127.0.0.1:8000/one.mp4"
    let secondURL = "http://127.0.0.1:8000/two.mp4"

    // Inject when navigator.mediaDevices does not yet exist.
    context.evaluateScript(FakeMediaScripts.shimScript(config: FakeMediaConfig(mediaURL: firstURL, kind: .video)))
    #expect(context.exception == nil)
    #expect(context.evaluateScript("typeof navigator.mediaDevices.getUserMedia")?.toString() == "function")
    #expect(context.evaluateScript("typeof window.__autowebSetFakeMedia")?.toString() == "function")

    // Attach an ondevicechange listener to verify hot-swap notifies listeners.
    context.evaluateScript("window.__changes = 0; navigator.mediaDevices.ondevicechange = () => { window.__changes += 1; };")

    // Open an active video stream on firstURL.
    let firstStream = try evalPromiseJSON(context, "navigator.mediaDevices.getUserMedia({ video: true }).then(() => __state.elements[0].src)")
    #expect(firstStream["value"] as? String == firstURL)

    // Hot-swap live via updateScript / window.__autowebSetFakeMedia to secondURL + both devices.
    context.evaluateScript(FakeMediaScripts.updateScript(config: FakeMediaConfig(mediaURL: secondURL, kind: .both)))
    #expect(context.exception == nil)
    #expect(context.evaluateScript("__state.elements[0].src")?.toString() == secondURL)
    #expect(context.evaluateScript("__state.elements[0].loadCount")?.toInt32() == 1)
    #expect(context.evaluateScript("window.__changes")?.toInt32() == 1)

    let afterSwapDevices = try evalPromiseJSON(context, "navigator.mediaDevices.enumerateDevices().then((ds) => ds.map((d) => d.kind))")
    #expect(afterSwapDevices["value"] as? [String] == ["videoinput", "audioinput"])

    // Re-evaluating shimScript is idempotent and updates config without double-wrapping.
    context.evaluateScript("window.__gumRef = navigator.mediaDevices.getUserMedia;")
    context.evaluateScript(FakeMediaScripts.shimScript(config: FakeMediaConfig(mediaURL: nil, kind: .audio)))
    #expect(context.exception == nil)
    #expect(context.evaluateScript("navigator.mediaDevices.getUserMedia === window.__gumRef")?.toBool() == true)
    #expect(context.evaluateScript("window.__changes")?.toInt32() == 2)

    let afterReinject = try evalPromiseJSON(context, "navigator.mediaDevices.enumerateDevices().then((ds) => ds.map((d) => d.kind))")
    #expect(afterReinject["value"] as? [String] == ["audioinput"])

    // Clearing fake media with null leaves no devices and rejects getUserMedia with NotFoundError.
    context.evaluateScript("window.__autowebSetFakeMedia(null);")
    let clearedDevices = try evalPromiseJSON(context, "navigator.mediaDevices.enumerateDevices()")
    #expect((clearedDevices["value"] as? [Any])?.isEmpty == true)
    let clearedGUM = try evalPromiseJSON(context, "navigator.mediaDevices.getUserMedia({ video: true })")
    #expect(clearedGUM["ok"] as? Bool == false)
    #expect(clearedGUM["name"] as? String == "NotFoundError")
}
