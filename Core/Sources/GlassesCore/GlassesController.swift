import Foundation
import Observation

// The glasses connection as a state machine, with Meta's SDK behind `GlassesDriver`.
// The iOS app plugs in the real SDK adapter; tests plug in a scripted fake, so every path here
// (registration, connect, pause, failures, photos, inputs) runs on Linux without glasses.
//
// Rules this enforces (each one was a bug in the first version, found in review 2026-12-09):
// - Any failure ends the session, so "Start session" always works again afterwards.
// - Connecting has a deadline and can be cancelled.
// - A session paused on the glasses (single tap) shows as paused; a photo fails fast instead of
//   waiting out the photo timeout.
// - A late `.stopped` or a registration change never overwrites a failure message.
// - A photo taken for an earlier, timed-out request never answers a newer one.

public enum GlassesStatus: Equatable, Sendable {
    case notRegistered, registered, connecting, ready, paused, stopped
    case failed(String)
}

/// The SDK's session states, minus the SDK types.
public enum GlassesSessionPhase: Sendable, Equatable {
    case idle, starting, started, paused, stopping, stopped
}

public enum GlassesInput: Sendable, Equatable {
    /// Touchpad double tap (arrives from the SDK as `.select`, issue #312).
    case doubleTap
    /// Short press of the capture button.
    case captureButton
    /// Anything else, described for the status screen.
    case other(String)
}

/// What the glasses report. The driver delivers these on the main actor through `onEvent`.
public enum GlassesEvent: Sendable, Equatable {
    case registration(Bool)
    case deviceCount(Int)
    case session(GlassesSessionPhase)
    case sessionError(String)
    /// Stills can be taken.
    case photoReady
    /// The still-photo capability went away.
    case photoStopped
    case photo(Data, takenAt: Date)
    case photoError(String)
    case input(GlassesInput)
    case inputError(String)
}

/// The glasses as the controller needs them. One session at a time.
@MainActor
public protocol GlassesDriver: AnyObject {
    var onEvent: ((GlassesEvent) -> Void)? { get set }
    var isRegistered: Bool { get }
    var deviceCount: Int { get }
    func register() async throws
    /// True once camera permission is granted, asking Meta AI for it if needed.
    func ensureCameraPermission() async throws -> Bool
    /// Picks the glasses and starts a session. Its states arrive as `.session` events.
    func startSession() throws
    /// Ends the session, if any. After this the driver sends nothing more about it.
    func stopSession()
    /// Attaches and wakes the camera; `.photoReady` follows once stills work.
    func attachCamera() throws
    /// Attaches touchpad and button inputs.
    func attachInputs() throws
    /// Asks for one still; it arrives as `.photo` or `.photoError`.
    func capturePhoto()
    /// A photo knocks the inputs capability out (Meta's BirdSpotter); this re-attaches it.
    func reviveInputs()
}

public enum GlassesError: Error, Equatable, UserFacingError {
    case notReady
    case paused
    case noGlasses
    case cameraUnavailable
    case cameraPermissionDenied
    case photoTimedOut
    case photoFailed(String)

    public var userMessage: String {
        switch self {
        case .notReady: return "Glasses aren't connected yet."
        case .paused: return "The session is paused on the glasses. Tap the touchpad once to resume."
        case .noGlasses: return "No glasses found. Pair them in the Meta AI app first."
        case .cameraUnavailable: return "The glasses camera would not attach."
        case .cameraPermissionDenied: return "Camera permission was denied in Meta AI."
        case .photoTimedOut: return "The photo never arrived from the glasses."
        case .photoFailed(let why): return "Photo failed: \(why)"
        }
    }
}

@Observable
@MainActor
public final class GlassesController {
    public private(set) var status: GlassesStatus
    public private(set) var isRegistered: Bool
    public private(set) var hasDevice: Bool
    public private(set) var lastInput = ""

    /// Called on a touchpad double tap or a capture button press.
    @ObservationIgnored public var onTrigger: (() -> Void)?

    public let connectTimeout: Duration
    public let photoTimeout: Duration
    /// How far a photo's capture time may sit before its request and still count as its answer.
    /// Covers clock skew between phone and glasses; a photo from a request that already timed out
    /// is at least `photoTimeout` older than the next request.
    public let photoClockSlack: TimeInterval

    @ObservationIgnored private let driver: GlassesDriver?
    @ObservationIgnored private let now: () -> Date
    @ObservationIgnored private var inSession = false
    @ObservationIgnored private var cameraAttached = false
    @ObservationIgnored private var photoReady = false
    @ObservationIgnored private var deadline: Task<Void, Never>?
    @ObservationIgnored private var pending: PendingPhoto?
    @ObservationIgnored private var nextPhotoID = 0

    private struct PendingPhoto {
        let id: Int
        let requestedAt: Date
        let continuation: CheckedContinuation<Data, Error>
        let timeout: Task<Void, Never>
    }

    /// A controller that can never connect, for when the SDK failed to start. Says why in `status`.
    public init(unavailable reason: String) {
        driver = nil
        now = Date.init
        connectTimeout = .seconds(30)
        photoTimeout = .seconds(15)
        photoClockSlack = 5
        status = .failed(reason)
        isRegistered = false
        hasDevice = false
    }

    public init(driver: GlassesDriver,
                connectTimeout: Duration = .seconds(30),
                photoTimeout: Duration = .seconds(15),
                photoClockSlack: TimeInterval = 5,
                now: @escaping () -> Date = Date.init) {
        self.driver = driver
        self.now = now
        self.connectTimeout = connectTimeout
        self.photoTimeout = photoTimeout
        self.photoClockSlack = photoClockSlack
        isRegistered = driver.isRegistered
        hasDevice = driver.deviceCount > 0
        status = driver.isRegistered ? .registered : .notRegistered
        driver.onEvent = { [weak self] event in self?.handle(event) }
    }

    // MARK: Commands

    public func register() async {
        guard let driver else { return }
        do {
            try await driver.register()
        } catch {
            status = .failed("Registration failed: \(Self.describe(error))")
        }
    }

    /// Starts a session. Does nothing while one is starting or running.
    public func connect() async {
        guard let driver, !inSession else { return }
        guard isRegistered else {
            status = .notRegistered
            return
        }
        inSession = true
        status = .connecting
        do {
            // No deadline yet: the user may take a while in Meta AI's permission screen.
            let granted = try await driver.ensureCameraPermission()
            // Cancelled while Meta AI was asking.
            guard inSession, status == .connecting else { return }
            guard granted else { return fail(GlassesError.cameraPermissionDenied.userMessage) }
            try driver.startSession()
            armDeadline()
        } catch {
            guard inSession else { return }
            fail(Self.describe(error))
        }
    }

    /// Ends the session, or cancels one that is still connecting.
    public func disconnect() {
        guard inSession else { return }
        endSession()
        status = .stopped
    }

    /// One still from the glasses. Fails fast when not ready or paused; otherwise waits for the
    /// photo or fails after `photoTimeout`.
    public func capturePhoto() async throws -> Data {
        guard let driver, inSession else { throw GlassesError.notReady }
        if status == .paused { throw GlassesError.paused }
        guard photoReady, status == .ready, pending == nil else { throw GlassesError.notReady }
        defer { if inSession { driver.reviveInputs() } }
        nextPhotoID += 1
        let id = nextPhotoID
        let timeoutAfter = photoTimeout
        return try await withCheckedThrowingContinuation { continuation in
            let timeout = Task { [weak self] in
                try? await Task.sleep(for: timeoutAfter)
                guard !Task.isCancelled else { return }
                self?.resolvePhoto(id: id, with: .failure(GlassesError.photoTimedOut))
            }
            pending = PendingPhoto(id: id, requestedAt: now(), continuation: continuation, timeout: timeout)
            driver.capturePhoto()
        }
    }

    // MARK: Events

    public func handle(_ event: GlassesEvent) {
        switch event {
        case .registration(let registered):
            isRegistered = registered
            // Only the two idle states follow registration; a failure or session state stays put.
            if registered, status == .notRegistered { status = .registered }
            if !registered, status == .registered { status = .notRegistered }

        case .deviceCount(let count):
            hasDevice = count > 0

        case .session(let phase):
            guard inSession else { return } // late news from a session we already ended
            sessionChanged(phase)

        case .sessionError(let why):
            guard inSession else { return }
            fail(why)

        case .photoReady:
            guard inSession else { return }
            photoReady = true
            if status == .connecting {
                deadline?.cancel()
                status = .ready
            }

        case .photoStopped:
            guard inSession else { return }
            photoReady = false
            failPendingPhoto(GlassesError.notReady)
            // Give the camera the usual time to come back, then fail with a clear message.
            if status == .ready {
                status = .connecting
                armDeadline()
            }

        case .photo(let data, let takenAt):
            guard let pending else { return }
            // An answer to an earlier, timed-out request: drop it and keep waiting.
            guard takenAt >= pending.requestedAt.addingTimeInterval(-photoClockSlack) else { return }
            resolvePhoto(id: pending.id, with: .success(data))

        case .photoError(let why):
            failPendingPhoto(GlassesError.photoFailed(why))

        case .input(let input):
            switch input {
            case .doubleTap:
                lastInput = "double tap"
                onTrigger?()
            case .captureButton:
                lastInput = "capture button"
                onTrigger?()
            case .other(let what):
                lastInput = "ignored \(what)"
            }

        case .inputError(let why):
            lastInput = "inputs error: \(why)"
        }
    }

    private func sessionChanged(_ phase: GlassesSessionPhase) {
        switch phase {
        case .started:
            if status == .paused {
                // Resumed. The camera may need a moment to come back.
                if photoReady {
                    status = .ready
                } else {
                    status = .connecting
                    armDeadline()
                }
            }
            guard !cameraAttached, let driver else { return }
            cameraAttached = true
            do {
                try driver.attachCamera()
            } catch {
                return fail(Self.describe(error))
            }
            do {
                try driver.attachInputs()
            } catch {
                // Not fatal: the in-app Ask button still works.
                lastInput = "inputs unavailable: \(Self.describe(error))"
            }
        case .paused:
            deadline?.cancel()
            failPendingPhoto(GlassesError.paused)
            status = .paused
        case .stopped:
            endSession()
            status = .stopped
        case .idle, .starting, .stopping:
            break
        }
    }

    // MARK: Helpers

    private func fail(_ message: String) {
        endSession()
        status = .failed(message)
    }

    /// Clears every trace of the session and tells the driver to stop it.
    private func endSession() {
        let hadSession = inSession
        inSession = false
        cameraAttached = false
        photoReady = false
        deadline?.cancel()
        deadline = nil
        failPendingPhoto(GlassesError.notReady)
        if hadSession { driver?.stopSession() }
    }

    private func armDeadline() {
        deadline?.cancel()
        let limit = connectTimeout
        deadline = Task { [weak self] in
            try? await Task.sleep(for: limit)
            guard !Task.isCancelled, let self, self.inSession, self.status == .connecting else { return }
            self.fail("The glasses didn't get ready within \(limit.components.seconds) seconds. "
                + "Check they're on, worn and connected in Meta AI, then start again.")
        }
    }

    private func failPendingPhoto(_ error: Error) {
        guard let pending else { return }
        resolvePhoto(id: pending.id, with: .failure(error))
    }

    private func resolvePhoto(id: Int, with result: Result<Data, Error>) {
        guard let waiting = pending, waiting.id == id else { return }
        pending = nil
        waiting.timeout.cancel()
        waiting.continuation.resume(with: result)
    }

    private static func describe(_ error: Error) -> String {
        (error as? UserFacingError)?.userMessage ?? error.localizedDescription
    }
}
