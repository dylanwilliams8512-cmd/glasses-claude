import GlassesCore
import Foundation
import MWDATCamera
import MWDATCore
import MWDATInputs

// Meta's SDK behind GlassesCore's `GlassesDriver`. This file only translates: SDK calls out, SDK
// callbacks in as `GlassesEvent`s. Every decision (states, timeouts, pause, failures, stale photos)
// lives in `GlassesController` in GlassesCore, where it is tested on Linux against FakeGlasses.
//
// SDK usage follows Meta's samples in meta-wearables-dat-ios 1.1.0 (CameraAccess, BirdSpotter):
// - Photo.start() on a cold camera never finishes; a short low-res stream wakes the sensor first,
//   then the stream is put down so stills have the sensor to themselves.
// - A photo crossing can knock the Inputs capability inactive; then (and only then) it is removed and
//   re-added. Live inputs are never torn down.
// - While a session runs, single tap (pause) and tap-and-hold (stop) belong to the glasses. A touchpad
//   double tap arrives as `.select` (issue #312), so that is the ask trigger, plus a capture button press.
//
// Every SDK callback checks that it still belongs to the current session or camera (`===`), so a late
// event from an ended session can never touch a newer one.
//
// Device choice is Meta's CameraAccess pattern: ONE AutoDeviceSelector for the driver's lifetime, its
// `activeDeviceStream()` listened to from the start, and sessions created from that same selector.
// Kept for parity with Meta's sample. (The long "disconnected" failure in CI was the Info.plist never
// shipping, fixed in 49ae0c3; with it fixed this path passes the MockDeviceKit tests.)
// The camera and inputs order follows Meta's BirdSpotter: inputs attach at `.streaming`, and every later
// `.streaming` (a resume, a camera restart) re-checks them, since that is when the device is really there.

@MainActor
final class MetaGlassesDriver: GlassesDriver {
    var onEvent: ((GlassesEvent) -> Void)?

    private let wearables: WearablesInterface
    private let selector: AutoDeviceSelector
    private var activeDevice: DeviceIdentifier?
    private var trackedDevices: [DeviceIdentifier: (device: Device, token: any AnyListenerToken)] = [:]
    private var compatibility: [DeviceIdentifier: Compatibility] = [:]
    private var session: DeviceSession?
    private var camera: MWDATCamera.Camera?
    private var inputs: Inputs?
    private var inputsDrain: Task<Void, Never>?
    private var streamReleased = false
    /// The controller asked for inputs; they attach at the first `.streaming` (see attachInputs).
    private var inputsWanted = false
    private var hasStreamed = false
    private var inputsHasActivated = false
    private var inputsRevival: Task<Void, Never>?
    /// Inputs failures in a row (never activated, or died with a terminal error). Automatic
    /// re-attaches stop at the cap; a new stream or photo still retries. Reset when inputs go active.
    private var inputsFailures = 0
    private static let maxInputsFailures = 3
    /// The current inputs are dead even if their state still reads `.active`: a terminal error ends
    /// the event stream but leaves the capability attached (Meta's inputs skill).
    private var inputsEnded = false
    /// A still was asked for and hasn't arrived or failed yet.
    private var photoPending = false
    private let sessionTokens = ListenerTokenBag()
    private let cameraTokens = ListenerTokenBag()
    private let inputTokens = ListenerTokenBag()
    // Each watcher ends at the first update after the driver is gone (`guard let self`).
    private var watchers: [Task<Void, Never>] = []
    /// The last SDK events (session, stream, photo states and errors), oldest first, for test
    /// failure messages and for debugging on real glasses.
    private(set) var trail: [String] = []

    private func note(_ event: String) {
        trail.append(event)
        if trail.count > 40 { trail.removeFirst(trail.count - 40) }
    }

    /// Pass `Wearables.shared` only after `Wearables.configure()` succeeded.
    init(wearables: WearablesInterface) {
        self.wearables = wearables
        let selector = AutoDeviceSelector(wearables: wearables)
        self.selector = selector
        watchers.append(Task { [weak self] in
            for await state in wearables.registrationStateStream() {
                guard let self else { return }
                self.onEvent?(.registration(state == .registered))
            }
        })
        // Every known device is held with a compatibility listener for as long as it is listed, as
        // Meta's CameraAccess WearablesViewModel does from app launch.
        watchers.append(Task { [weak self] in
            for await devices in wearables.devicesStream() {
                guard let self else { return }
                self.track(devices)
            }
        })
        // "Glasses nearby" means the selector has an active device: the one a session would use.
        watchers.append(Task { [weak self] in
            for await device in selector.activeDeviceStream() {
                guard let self else { return }
                self.activeDevice = device
                self.onEvent?(.deviceCount(device == nil ? 0 : 1))
            }
        })
    }

    var isRegistered: Bool { wearables.registrationState == .registered }
    var deviceCount: Int { activeDevice == nil ? 0 : 1 }

    /// What the SDK reports right now, for test failure messages and support.
    /// The touchpad and capture button are listening. They come up on their own after the camera,
    /// so `.ready` alone doesn't mean a double tap will land. Read-only; for tests and diagnostics.
    var inputsActive: Bool { inputs?.state == .active && !inputsEnded }

    var sdkSnapshot: String {
        let devices = wearables.devices.map { id in
            "\(id):\(wearables.deviceForIdentifier(id).map { "\($0.linkState)" } ?? "gone")"
        }
        return "registration=\(wearables.registrationState) devices=\(devices) active=\(String(describing: activeDevice)) trail=\(trail)"
    }

    func register() async throws {
        try await wearables.startRegistration()
    }

    /// Meta AI callbacks (registration, permissions).
    func handleUrl(_ url: URL) async {
        _ = try? await wearables.handleUrl(url)
    }

    func ensureCameraPermission() async throws -> Bool {
        if try await wearables.checkPermissionStatus(.camera) == .granted { return true }
        return try await wearables.requestPermission(.camera) == .granted
    }

    // MARK: Devices

    private func track(_ ids: [DeviceIdentifier]) {
        let listed = Set(ids)
        trackedDevices = trackedDevices.filter { listed.contains($0.key) }
        compatibility = compatibility.filter { listed.contains($0.key) }
        for id in ids where trackedDevices[id] == nil {
            guard let device = wearables.deviceForIdentifier(id) else { continue }
            compatibility[id] = device.compatibility()
            let token = device.addCompatibilityListener { [weak self] value in
                Task { @MainActor in
                    guard let self, self.trackedDevices[id] != nil else { return }
                    self.compatibility[id] = value
                    self.reportCompatibility()
                }
            }
            trackedDevices[id] = (device, token)
        }
        reportCompatibility()
    }

    private func reportCompatibility() {
        let values = Array(compatibility.values)
        if values.contains(.deviceUpdateRequired) {
            onEvent?(.deviceNotice("Your glasses need a firmware update. Update them in the Meta AI app."))
        } else if values.contains(.sdkUpdateRequired) {
            onEvent?(.deviceNotice("This app's glasses SDK is too old for your glasses. The app needs an update."))
        } else {
            onEvent?(.deviceNotice(nil))
        }
    }

    // MARK: Session

    func startSession() throws {
        guard session == nil else { return }
        guard !wearables.devices.isEmpty else { throw GlassesError.noGlasses }
        let newSession = try wearables.createSession(deviceSelector: selector)
        session = newSession
        newSession.statePublisher.listen { [weak self] state in
            Task { @MainActor in
                guard let self, self.session === newSession else { return }
                self.note("session \(state)")
                self.onEvent?(.session(Self.phase(state)))
            }
        }.store(in: sessionTokens)
        newSession.errorPublisher.listen { [weak self] error in
            let event = Self.event(for: error)
            let why = "\(error)"
            Task { @MainActor in
                guard let self, self.session === newSession else { return }
                self.note("session error \(why)")
                self.onEvent?(event)
            }
        }.store(in: sessionTokens)
        do {
            note("session start")
            try newSession.start()
        } catch {
            note("session start threw \(error)")
            stopSession()
            throw error
        }
    }

    func stopSession() {
        inputsDrain?.cancel()
        inputsDrain = nil
        inputTokens.clear()
        cameraTokens.clear()
        sessionTokens.clear()
        let ending = session
        inputs = nil
        camera = nil
        session = nil
        streamReleased = false
        inputsWanted = false
        hasStreamed = false
        inputsHasActivated = false
        inputsFailures = 0
        inputsEnded = false
        inputsRevival?.cancel()
        inputsRevival = nil
        photoPending = false
        ending?.stop()
    }

    /// Session errors end the session, except the ones Meta documents as nonblocking.
    /// CHANGELOG 1.1.0: `dwaOutOfStuRange` "adds a nonblocking compatibility warning. Apps can
    /// continue normally and may show a rate-limited update suggestion."
    nonisolated private static func event(for error: DeviceSessionError) -> GlassesEvent {
        switch error {
        case .dwaOutOfStuRange:
            return .sessionWarning("An update for your glasses is suggested. Check the Meta AI app when convenient.")
        default:
            return .sessionError(error.localizedDescription)
        }
    }

    private static func phase(_ state: DeviceSessionState) -> GlassesSessionPhase {
        switch state {
        case .idle: return .idle
        case .starting: return .starting
        case .started: return .started
        case .paused: return .paused
        case .stopping: return .stopping
        case .stopped: return .stopped
        }
    }

    // MARK: Camera

    func attachCamera() throws {
        guard camera == nil, let session else { return }
        // Smallest stream the SDK offers: it only exists to wake the sensor.
        let config = StreamConfiguration(videoCodec: .hvc1, audioCodec: nil, resolution: .low, frameRate: 7)
        guard let newCamera = try session.addCamera(config: config) else {
            note("addCamera returned nil")
            throw GlassesError.cameraUnavailable
        }
        camera = newCamera
        note("camera attached, state \(newCamera.state)")

        // The publisher only announces changes, so the starting state is noted above (BirdSpotter).
        newCamera.statePublisher.listen { [weak self] state in
            Task { @MainActor in
                guard let self, self.camera === newCamera else { return }
                self.note("camera \(state)")
            }
        }.store(in: cameraTokens)

        newCamera.stream.statePublisher.listen { [weak self] state in
            Task { @MainActor in
                guard let self, self.camera === newCamera else { return }
                self.note("stream \(state)")
                guard state == .streaming else { return }
                newCamera.photo.start()
                // Every `.streaming`, not just the first: after a pause and resume this is the beat
                // when the glasses are really reachable again (BirdSpotter). Idempotent.
                self.hasStreamed = true
                self.reviveInputs()
            }
        }.store(in: cameraTokens)

        newCamera.stream.errorPublisher.listen { [weak self] error in
            let why = "\(error)"
            Task { @MainActor in
                guard let self, self.camera === newCamera else { return }
                self.note("stream error \(why)")
            }
        }.store(in: cameraTokens)

        newCamera.photo.statePublisher.listen { [weak self] state in
            Task { @MainActor in
                guard let self, self.camera === newCamera else { return }
                self.note("photo \(state)")
                switch state {
                case .started:
                    if !self.streamReleased {
                        self.streamReleased = true
                        newCamera.stream.stop() // LED off; stills get the sensor alone
                    }
                    self.onEvent?(.photoReady)
                case .stopped, .stopping:
                    self.photoPending = false
                    self.onEvent?(.photoStopped)
                default:
                    break
                }
            }
        }.store(in: cameraTokens)

        newCamera.photo.photoDataPublisher.listen { [weak self] photoData in
            let bytes = photoData.imageData
            Task { @MainActor in
                guard let self, self.camera === newCamera else { return }
                self.photoPending = false
                self.onEvent?(.photo(bytes))
            }
        }.store(in: cameraTokens)

        newCamera.photo.errorPublisher.listen { [weak self] error in
            let why = error.description
            Task { @MainActor in
                guard let self, self.camera === newCamera else { return }
                self.note("photo error \(why)")
                self.photoPending = false
                self.onEvent?(.photoError(why))
            }
        }.store(in: cameraTokens)

        note("stream start")
        newCamera.stream.start()
    }

    /// Stills dropped out (pause, or the camera went idle): wake the sensor with the short stream
    /// again, exactly as at attach. The stream listener calls `photo.start()` once it streams, and
    /// the photo listener puts the stream back down when stills are up.
    func restartCamera() throws {
        photoPending = false // stills went down; no answer is coming for an older request
        guard let camera else { return try attachCamera() }
        streamReleased = false
        camera.stream.start()
    }

    func capturePhoto() {
        photoPending = true
        camera?.photo.capturePhoto(resolution: .large, quality: .medium)
    }

    // MARK: Inputs

    /// Inputs attach at the camera stream's first `.streaming`, as in Meta's BirdSpotter: attached
    /// earlier, before the device is fully there, they fail once (deviceDisconnected) and never retry.
    func attachInputs() throws {
        inputsWanted = true
        if hasStreamed {
            attachInputsNow()
        } else {
            note("inputs wait for the stream")
        }
    }

    private func attachInputsNow() {
        do {
            try addInputs()
        } catch {
            note("inputs attach failed \(error)")
            onEvent?(.inputError("\(error)"))
        }
    }

    private func addInputs() throws {
        guard inputs == nil, let session else { return }
        let configuration = InputsConfiguration(sources: [.captouch, .captureButton], consumeBack: false)
        guard let attached = try session.addInputs(configuration: configuration) else {
            note("addInputs returned nil (session not started, or no inputs on this pair)")
            return
        }
        note("inputs attached")
        inputs = attached
        inputsHasActivated = false
        inputsEnded = false
        inputsDrain = Task { [weak self] in
            for await event in attached.events {
                guard let self, self.inputs === attached else { return }
                self.note("input \(event)")
                if Self.isStale(event) {
                    self.note("input dropped: stale (queued while the app was away)")
                    continue
                }
                self.onEvent?(.input(Self.input(event)))
            }
            // The stream ended on its own (a terminal error): the capability is a zombie.
            guard let self, !Task.isCancelled else { return }
            self.note("inputs event stream ended")
            self.inputsDied(attached)
        }
        // BirdSpotter: only inputs that were active and then went inactive are re-attached.
        // `inactive` is also the state they are born in; acting on that would tear down
        // inputs that are still coming up.
        attached.statePublisher.listen { [weak self] state in
            Task { @MainActor in
                guard let self, self.inputs === attached else { return }
                self.note("inputs \(state)")
                switch state {
                case .active:
                    self.inputsHasActivated = true
                    self.inputsEnded = false
                    self.inputsFailures = 0
                case .inactive where self.inputsHasActivated: self.scheduleInputsRevival()
                default: break
                }
            }
        }.store(in: inputTokens)
        attached.errorPublisher.listen { [weak self] error in
            let why = error.description
            // Inputs that never came up, or that a terminal error ended, are dead; the state
            // listener can't see either (no active -> inactive). permissionDenied and
            // capabilityUnavailable are permanent, so retrying them is pointless.
            Task { @MainActor in
                guard let self, self.inputs === attached else { return }
                self.note("inputs error \(why)")
                self.onEvent?(.inputError(why))
                if Self.revivable.contains(error) { self.inputsDied(attached) }
            }
        }.store(in: inputTokens)
    }

    private static let revivable: Set<InputsError> =
        [.activationTimeout, .activationFailed, .connectionClosed, .deviceDisconnected, .communicationError]

    /// Counts one failure of `attached` (once per attach) and re-attaches under the cap.
    private func inputsDied(_ attached: Inputs) {
        guard inputs === attached, !inputsEnded else { return }
        inputsEnded = true
        inputsFailures += 1
        if inputsFailures <= Self.maxInputsFailures {
            scheduleInputsRevival()
        } else {
            note("inputs failed \(inputsFailures) times in a row; waiting for a new stream or photo")
        }
    }

    /// Called on every `.streaming`, after every photo and on resume. Inputs that are up are left
    /// alone: a photo can take them down, and their own state listener brings them back when it does
    /// (removing live inputs after a photo broke the touchpad on the mock, 2026-12-10). Dead or
    /// missing inputs are retried here, even past the cap: each of these is a fresh sign the device
    /// is there.
    func reviveInputs() {
        guard session != nil, inputsWanted, hasStreamed else { return }
        if let inputs {
            if inputsEnded || (inputsHasActivated && inputs.state == .inactive) { scheduleInputsRevival() }
        } else {
            attachInputsNow()
        }
    }

    /// Taps that queued up while iOS had the app suspended would all fire on return. Drop ones
    /// clearly older than a few seconds. The SDK doesn't document what clock `timestampMs` uses, so
    /// only epoch-millisecond values are judged, and an implausibly old age (a clock off by more
    /// than 10 minutes) is let through rather than eating every tap. The trail logs each raw event.
    private static func isStale(_ event: InputEvent, now: Date = Date()) -> Bool {
        let ms = event.timestampMs
        guard ms > 1_000_000_000_000 else { return false } // not epoch ms; can't judge
        let age = now.timeIntervalSince1970 - Double(ms) / 1000
        return age > 3 && age < 600
    }

    /// Re-attaches inputs that went quiet, once any photo in flight has finished crossing (a still
    /// uses the transfer channel that took them down; swapping them mid-crossing fails). BirdSpotter.
    private func scheduleInputsRevival() {
        guard inputsRevival == nil, let dead = inputs else { return }
        inputsRevival = Task { [weak self] in
            var waited = 0
            repeat {
                try? await Task.sleep(for: .milliseconds(300))
                waited += 1
            } while self?.photoPending == true && waited < 50 && !Task.isCancelled
            guard let self, !Task.isCancelled else { return }
            self.inputsRevival = nil
            guard let session = self.session, self.inputs === dead else { return }
            // Inputs that came up after all (an activation error, then a late `.active`) stay.
            guard dead.state != .active || self.inputsEnded else {
                self.note("inputs active after all; keeping them")
                return
            }
            self.note("inputs went quiet; attaching again")
            self.inputsDrain?.cancel()
            self.inputsDrain = nil
            self.inputTokens.clear()
            self.inputs = nil
            try? session.removeInputs()
            self.attachInputsNow()
        }
    }

    private static func input(_ event: InputEvent) -> GlassesInput {
        switch event {
        case .select:
            return .doubleTap
        case let .capture(pressType, source, _):
            return pressType == .shortPress ? .captureButton : .other("capture \(pressType) from \(source)")
        default:
            return .other("\(event)")
        }
    }
}

/// Adapts the glasses camera to the pipeline: one photo, shrunk to at most 1568 px on the long side.
struct GlassesCamera: PhotoCapturing {
    let link: GlassesController

    func capturePhoto() async throws -> ImageInput {
        let raw = try await link.capturePhoto()
        return ImageInput(data: ImageShrinker.jpeg(raw, maxSide: 1568) ?? raw, mediaType: "image/jpeg")
    }
}
