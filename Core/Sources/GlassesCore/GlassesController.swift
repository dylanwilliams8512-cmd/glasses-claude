import Foundation
import Observation

// The glasses connection as a state machine, with Meta's SDK behind `GlassesDriver`.
// The iOS app plugs in the real SDK adapter; tests plug in a scripted fake, so every path here
// (registration, connect, pause, failures, photos, inputs) runs on Linux without glasses.
//
// Rules this enforces (each one was a bug found in review, 2026-12-09):
// - Any session failure ends the session, so "Start session" always works again afterwards.
//   Warnings Meta calls nonblocking (e.g. dwaOutOfStuRange) are shown, not fatal.
// - Connecting has a deadline and can be cancelled; a cancelled attempt never starts a session.
// - A session paused on the glasses (single tap) shows as paused; a photo fails fast instead of
//   waiting out the photo timeout. When stills drop out, the camera is restarted (at most
//   `maxRestartsPerMinute` times, then the session fails instead of looping).
// - A late `.stopped` or a registration change never overwrites a failure message.
// - A photo (or photo error) for an earlier, timed-out request never answers a newer one. This is
//   decided by counting unanswered requests, not by timestamps: whose clock
//   `PhotoCaptureData.timestamp` uses is undocumented. If a request is never answered, the count
//   resets after the next timeout, so it costs one ask, not every ask.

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

/// Whether a double tap on the glasses will land. Kept apart from `GlassesStatus` on purpose: the
/// camera, and with it the in-app Ask button, can be ready while the touchpad isn't (not enabled for
/// the app, no touchpad on this pair, or it stopped responding). Gating `.ready` on it would fail
/// whole sessions over an optional capability (Meta's BirdSpotter treats inputs the same way).
public enum TouchpadState: Equatable, Sendable {
    case off
    case starting
    case listening
    case notListening(String)
}

/// What the glasses report. The driver delivers these on the main actor through `onEvent`.
public enum GlassesEvent: Sendable, Equatable {
    case registration(Bool)
    case deviceCount(Int)
    case session(GlassesSessionPhase)
    /// The session can't go on.
    case sessionError(String)
    /// Worth showing, but the session carries on (Meta: "nonblocking").
    case sessionWarning(String)
    /// About the glasses themselves, session or not (e.g. firmware update required); nil clears it.
    case deviceNotice(String?)
    /// Stills can be taken.
    case photoReady
    /// The still-photo capability went away.
    case photoStopped
    case photo(Data)
    case photoError(String)
    case input(GlassesInput)
    case inputError(String)
    case touchpad(TouchpadState)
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
    /// Wakes an attached camera again after stills dropped out; `.photoReady` follows.
    func restartCamera() throws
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
    /// Whether a double tap will land right now. `.off` outside a session.
    public private(set) var touchpad: TouchpadState = .off
    /// Latest nonblocking warning from the glasses (e.g. "update suggested"), or empty.
    public private(set) var notice = ""
    /// Standing notice about the glasses themselves (e.g. firmware update required), or empty.
    public private(set) var deviceNotice = ""

    /// Called on a touchpad double tap or a capture button press.
    @ObservationIgnored public var onTrigger: (() -> Void)?

    public let connectTimeout: Duration
    public let photoTimeout: Duration
    /// How long an unanswered, timed-out photo request may still claim the next photo that arrives.
    /// After this it is forgotten, so a request the glasses never answer can't swallow photos forever.
    public let lateAnswerWindow: TimeInterval

    @ObservationIgnored private let driver: GlassesDriver?
    @ObservationIgnored private let now: () -> Date
    @ObservationIgnored private var inSession = false
    @ObservationIgnored private var connectAttempt = 0
    @ObservationIgnored private var cameraAttached = false
    @ObservationIgnored private var photoReady = false
    @ObservationIgnored private var deadline: Task<Void, Never>?
    @ObservationIgnored private var pending: PendingPhoto?
    @ObservationIgnored private var nextPhotoID = 0
    /// When each photo request still waiting for an answer from the glasses was sent, oldest first.
    /// Includes requests that already timed out on our side.
    @ObservationIgnored private var unanswered: [Date] = []
    /// Set when an answer was dropped as "late" while a capture waited. If that capture then times
    /// out, the drop was probably wrong (an old request the glasses never answered), so the queue
    /// is cleared: falling out of step costs one ask, not every ask.
    @ObservationIgnored private var droppedDuringPending = false
    /// When the camera was restarted recently; too many in a short time fails the session instead
    /// of restarting forever.
    @ObservationIgnored private var recentRestarts: [Date] = []
    public static let maxRestartsPerMinute = 3

    private struct PendingPhoto {
        let id: Int
        let continuation: CheckedContinuation<Data, Error>
        let timeout: Task<Void, Never>
    }

    /// A controller that can never connect, for when the SDK failed to start. Says why in `status`.
    public init(unavailable reason: String) {
        driver = nil
        now = Date.init
        connectTimeout = .seconds(30)
        photoTimeout = .seconds(15)
        lateAnswerWindow = 30
        status = .failed(reason)
        isRegistered = false
        hasDevice = false
    }

    public init(driver: GlassesDriver,
                connectTimeout: Duration = .seconds(30),
                photoTimeout: Duration = .seconds(15),
                lateAnswerWindow: TimeInterval = 30,
                now: @escaping () -> Date = Date.init) {
        self.driver = driver
        self.now = now
        self.connectTimeout = connectTimeout
        self.photoTimeout = photoTimeout
        self.lateAnswerWindow = lateAnswerWindow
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
        connectAttempt += 1
        let attempt = connectAttempt
        inSession = true
        notice = ""
        status = .connecting
        do {
            // No deadline yet: the user may take a while in Meta AI's permission screen.
            let granted = try await driver.ensureCameraPermission()
            // Cancelled (and maybe restarted as a newer attempt) while Meta AI was asking.
            guard attempt == connectAttempt, inSession, status == .connecting else { return }
            guard granted else { return fail(GlassesError.cameraPermissionDenied.userMessage) }
            try driver.startSession()
            armDeadline()
        } catch {
            guard attempt == connectAttempt, inSession else { return }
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
                self?.photoTimedOut(id: id)
            }
            pending = PendingPhoto(id: id, continuation: continuation, timeout: timeout)
            droppedDuringPending = false
            unanswered.append(now())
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

        case .sessionWarning(let why):
            guard inSession else { return }
            notice = why

        case .deviceNotice(let what):
            deviceNotice = what ?? ""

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
            unanswered.removeAll() // a restarted camera won't answer old requests
            failPendingPhoto(GlassesError.notReady)
            // While paused, the restart waits for the resume.
            if status == .ready {
                status = .connecting
                armDeadline()
                restartCamera()
            }

        case .photo(let data):
            guard isAnswerForCurrentRequest() else { return }
            if let pending { resolvePhoto(id: pending.id, with: .success(data)) }

        case .photoError(let why):
            guard isAnswerForCurrentRequest() else { return }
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

        case .touchpad(let state):
            guard inSession else { return } // late news from a session we already ended
            touchpad = state
        }
    }

    private func sessionChanged(_ phase: GlassesSessionPhase) {
        switch phase {
        case .started:
            if status == .paused {
                // Resumed. Inputs may not survive a pause, so re-add them (the driver retries a
                // failed attach the same way). Stills may have dropped out too.
                driver?.reviveInputs()
                if photoReady {
                    status = .ready
                } else {
                    status = .connecting
                    armDeadline()
                    restartCamera()
                }
            }
            guard !cameraAttached, let driver else { return }
            cameraAttached = true
            do {
                try driver.attachCamera()
            } catch {
                return fail(Self.describe(error))
            }
            touchpad = .starting
            do {
                try driver.attachInputs()
            } catch {
                // Not fatal: the in-app Ask button still works.
                lastInput = "inputs unavailable: \(Self.describe(error))"
                touchpad = .notListening(Self.describe(error))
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

    /// Each photo or photo error answers the oldest unanswered request. Only when that is the
    /// newest request (the one a capture may be waiting on) does it count.
    private func isAnswerForCurrentRequest() -> Bool {
        let cutoff = now().addingTimeInterval(-lateAnswerWindow)
        unanswered.removeAll { $0 < cutoff }
        guard !unanswered.isEmpty else { return pending != nil }
        unanswered.removeFirst()
        if unanswered.isEmpty { return true }
        if pending != nil { droppedDuringPending = true }
        return false
    }

    private func photoTimedOut(id: Int) {
        guard let waiting = pending, waiting.id == id else { return }
        if droppedDuringPending {
            // The answer we dropped was probably this request's own: an older request was never
            // answered. Start counting afresh.
            unanswered.removeAll()
        }
        resolvePhoto(id: id, with: .failure(GlassesError.photoTimedOut))
    }

    private func restartCamera() {
        guard let driver, cameraAttached else { return }
        let minuteAgo = now().addingTimeInterval(-60)
        recentRestarts.removeAll { $0 < minuteAgo }
        guard recentRestarts.count < Self.maxRestartsPerMinute else {
            return fail("The glasses camera keeps dropping out. End the session, check the glasses, "
                + "then start again.")
        }
        recentRestarts.append(now())
        do {
            try driver.restartCamera()
        } catch {
            fail(Self.describe(error))
        }
    }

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
        unanswered.removeAll()
        recentRestarts.removeAll()
        touchpad = .off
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
