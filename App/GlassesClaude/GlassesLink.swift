import GlassesCore
import Foundation
import MWDATCamera
import MWDATCore
import MWDATInputs
import Observation

// Owns the connection to the glasses: registration with Meta AI, the device session, the camera
// (single photos), and the touchpad/button inputs that trigger an ask.
//
// SDK usage follows Meta's own samples in meta-wearables-dat-ios 1.1.0 (CameraAccess, BirdSpotter):
// - Photo.start() on a cold camera never finishes; a short low-res stream wakes the sensor first,
//   then the stream is put down so stills have the sensor to themselves.
// - A photo crossing knocks the Inputs capability inactive; it has to be removed and re-added.
// - While a session runs, single tap (pause) and tap-and-hold (stop) belong to the glasses. A touchpad
//   double tap arrives as `.select` (issue #312), so that is the ask trigger, plus a capture button press.

enum GlassesError: LocalizedError {
    case notReady
    case cameraPermissionDenied
    case photoTimedOut
    case photoFailed(String)

    var errorDescription: String? {
        switch self {
        case .notReady: return "Glasses aren't connected yet."
        case .cameraPermissionDenied: return "Camera permission was denied in Meta AI."
        case .photoTimedOut: return "The photo never arrived from the glasses."
        case .photoFailed(let why): return "Photo failed: \(why)"
        }
    }
}

extension GlassesError: UserFacingError {
    var userMessage: String { errorDescription ?? "Glasses error." }
}

@Observable
@MainActor
final class GlassesLink {
    enum Status: Equatable {
        case notRegistered, registered, connecting, ready, stopped
        case failed(String)
    }

    private(set) var status: Status = .notRegistered
    private(set) var hasDevice = false
    private(set) var lastInput = ""

    /// Called on a touchpad double tap or a capture button press.
    @ObservationIgnored var onTrigger: (() -> Void)?

    // Nil when the SDK failed to configure: then nothing here may touch `Wearables.shared`,
    // which traps ("Call configure() before attempting to access Wearables!").
    // No AutoDeviceSelector: in MockDeviceKit runs it reported no active device while the SDK
    // listed a paired, registered device (CI run 8, 2026-12-09). We pick the device ourselves.
    @ObservationIgnored private let wearables: WearablesInterface?
    @ObservationIgnored private var session: DeviceSession?
    @ObservationIgnored private var camera: MWDATCamera.Camera?
    @ObservationIgnored private var inputs: Inputs?
    @ObservationIgnored private var inputsDrain: Task<Void, Never>?
    @ObservationIgnored private var photoStarted = false
    @ObservationIgnored private var streamReleased = false
    @ObservationIgnored private var pendingPhoto: CheckedContinuation<Data, Error>?
    @ObservationIgnored private let sessionTokens = ListenerTokenBag()
    @ObservationIgnored private let cameraTokens = ListenerTokenBag()
    @ObservationIgnored private let inputTokens = ListenerTokenBag()
    @ObservationIgnored private var watchers: [Task<Void, Never>] = []

    static let photoTimeout: Duration = .seconds(15)

    /// A link that can never connect, for when `Wearables.configure()` failed. Says why in `status`.
    init(unavailable reason: String) {
        wearables = nil
        status = .failed(reason)
    }

    /// Pass `Wearables.shared` only after `Wearables.configure()` succeeded.
    init(wearables: WearablesInterface) {
        self.wearables = wearables
        status = wearables.registrationState == .registered ? .registered : .notRegistered
        // The stream below reports changes; glasses paired before this link existed are only in
        // the current list.
        hasDevice = !wearables.devices.isEmpty
        watchers.append(Task { [weak self] in
            for await state in wearables.registrationStateStream() {
                guard let self else { return }
                if state == .registered, self.status == .notRegistered { self.status = .registered }
                if state != .registered, self.session == nil { self.status = .notRegistered }
            }
        })
        watchers.append(Task { [weak self] in
            for await devices in wearables.devicesStream() {
                self?.hasDevice = !devices.isEmpty
            }
        })
    }

    // MARK: Registration

    func register() async {
        guard let wearables else { return }
        do {
            try await wearables.startRegistration()
        } catch {
            status = .failed("Registration failed: \(error.localizedDescription)")
        }
    }

    /// What the SDK reports right now, for test failure messages and support.
    var sdkSnapshot: String {
        guard let wearables else { return "SDK not configured" }
        let devices = wearables.devices.map { id in
            "\(id):\(wearables.deviceForIdentifier(id).map { "\($0.linkState)" } ?? "gone")"
        }
        return "registration=\(wearables.registrationState) devices=\(devices) pick=\(String(describing: pickDevice()))"
    }

    /// Meta's documented AutoDeviceSelector rule, done here: first connected device, else the first one.
    private func pickDevice() -> DeviceIdentifier? {
        guard let wearables else { return nil }
        let ids = wearables.devices
        return ids.first { wearables.deviceForIdentifier($0)?.linkState == .connected } ?? ids.first
    }

    /// Meta AI callbacks (registration, permissions). Ignored when the SDK isn't configured.
    func handleUrl(_ url: URL) async {
        guard let wearables else { return }
        _ = try? await wearables.handleUrl(url)
    }

    // MARK: Session

    func connect() async {
        guard session == nil, let wearables else { return }
        guard let device = pickDevice() else {
            status = .failed("No glasses found. Pair them in the Meta AI app first.")
            return
        }
        do {
            if try await wearables.checkPermissionStatus(.camera) != .granted {
                guard try await wearables.requestPermission(.camera) == .granted else {
                    status = .failed(GlassesError.cameraPermissionDenied.userMessage)
                    return
                }
            }
            let newSession = try wearables.createSession(deviceSelector: SpecificDeviceSelector(device: device))
            session = newSession
            newSession.statePublisher.listen { [weak self] state in
                Task { @MainActor in self?.sessionChanged(state) }
            }.store(in: sessionTokens)
            newSession.errorPublisher.listen { [weak self] error in
                Task { @MainActor in self?.status = .failed(error.localizedDescription) }
            }.store(in: sessionTokens)
            status = .connecting
            try newSession.start()
        } catch {
            status = .failed(error.localizedDescription)
            teardown()
        }
    }

    func disconnect() {
        session?.stop()
    }

    private func sessionChanged(_ state: DeviceSessionState) {
        switch state {
        case .started:
            attachCamera()
            attachInputs()
        case .stopped:
            teardown()
            status = .stopped
        default:
            break
        }
    }

    private func teardown() {
        failPendingPhoto(GlassesError.notReady)
        inputsDrain?.cancel()
        inputsDrain = nil
        inputTokens.clear()
        cameraTokens.clear()
        sessionTokens.clear()
        inputs = nil
        camera = nil
        session = nil
        photoStarted = false
        streamReleased = false
    }

    // MARK: Camera

    private func attachCamera() {
        guard camera == nil, let session else { return }
        // Smallest stream the SDK offers: it only exists to wake the sensor.
        let config = StreamConfiguration(videoCodec: .hvc1, audioCodec: nil, resolution: .low, frameRate: 7)
        do {
            guard let newCamera = try session.addCamera(config: config) else {
                status = .failed("The glasses camera would not attach.")
                return
            }
            camera = newCamera
            observePhotos(newCamera.photo)
            newCamera.stream.statePublisher.listen { [weak self] state in
                Task { @MainActor in
                    if state == .streaming { self?.camera?.photo.start() }
                }
            }.store(in: cameraTokens)
            newCamera.stream.start()
        } catch {
            status = .failed(error.localizedDescription)
        }
    }

    private func observePhotos(_ photo: Photo) {
        photo.statePublisher.listen { [weak self] state in
            Task { @MainActor in
                guard let self else { return }
                switch state {
                case .started:
                    self.photoStarted = true
                    if !self.streamReleased {
                        self.streamReleased = true
                        self.camera?.stream.stop() // LED off; stills get the sensor alone
                    }
                    self.status = .ready
                case .stopped, .stopping:
                    self.photoStarted = false
                    self.failPendingPhoto(GlassesError.notReady)
                default:
                    break
                }
            }
        }.store(in: cameraTokens)

        photo.photoDataPublisher.listen { [weak self] photoData in
            let bytes = photoData.imageData
            Task { @MainActor in
                guard let self, let waiting = self.pendingPhoto else { return }
                self.pendingPhoto = nil
                waiting.resume(returning: bytes)
            }
        }.store(in: cameraTokens)

        photo.errorPublisher.listen { [weak self] error in
            let why = error.description
            Task { @MainActor in self?.failPendingPhoto(GlassesError.photoFailed(why)) }
        }.store(in: cameraTokens)
    }

    /// One still from the glasses. Waits for the bytes or fails after `photoTimeout`.
    func capturePhoto() async throws -> Data {
        guard let camera, photoStarted, pendingPhoto == nil else { throw GlassesError.notReady }
        let timeout = Task { [weak self] in
            try? await Task.sleep(for: Self.photoTimeout)
            guard !Task.isCancelled else { return }
            self?.failPendingPhoto(GlassesError.photoTimedOut)
        }
        defer {
            timeout.cancel()
            reviveInputs() // a photo crossing takes the inputs capability down
        }
        return try await withCheckedThrowingContinuation { continuation in
            pendingPhoto = continuation
            camera.photo.capturePhoto(resolution: .large, quality: .medium)
        }
    }

    private func failPendingPhoto(_ error: Error) {
        guard let waiting = pendingPhoto else { return }
        pendingPhoto = nil
        waiting.resume(throwing: error)
    }

    // MARK: Inputs

    private func attachInputs() {
        guard inputs == nil, let session else { return }
        let configuration = InputsConfiguration(sources: [.captouch, .captureButton], consumeBack: false)
        do {
            guard let attached = try session.addInputs(configuration: configuration) else { return }
            inputs = attached
            inputsDrain = Task { [weak self] in
                for await event in attached.events {
                    self?.receive(event)
                }
            }
            attached.errorPublisher.listen { [weak self] error in
                let why = error.description
                Task { @MainActor in self?.lastInput = "inputs error: \(why)" }
            }.store(in: inputTokens)
        } catch {
            lastInput = "inputs unavailable: \(error.localizedDescription)"
        }
    }

    private func reviveInputs() {
        guard let session, inputs != nil else { return }
        inputsDrain?.cancel()
        inputsDrain = nil
        inputTokens.clear()
        inputs = nil
        try? session.removeInputs()
        attachInputs()
    }

    private func receive(_ event: InputEvent) {
        switch event {
        case .select:
            lastInput = "double tap"
            onTrigger?()
        case let .capture(pressType, source, _):
            lastInput = "capture \(pressType) from \(source)"
            if pressType == .shortPress { onTrigger?() }
        default:
            lastInput = "ignored \(event)"
        }
    }
}

/// Adapts the glasses camera to the pipeline: one photo, shrunk to at most 1568 px on the long side.
struct GlassesCamera: PhotoCapturing {
    let link: GlassesLink

    func capturePhoto() async throws -> ImageInput {
        let raw = try await link.capturePhoto()
        return ImageInput(data: ImageShrinker.jpeg(raw, maxSide: 1568) ?? raw, mediaType: "image/jpeg")
    }
}
