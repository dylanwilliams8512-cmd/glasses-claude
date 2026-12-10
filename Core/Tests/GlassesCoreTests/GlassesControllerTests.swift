import Foundation
import XCTest
@testable import GlassesCore

/// Scripted stand-in for the glasses: records what the controller asks for, and the test plays
/// back whatever the real SDK would report.
@MainActor
final class FakeGlasses: GlassesDriver {
    var onEvent: ((GlassesEvent) -> Void)?
    var isRegistered = true
    var deviceCount = 1
    var permissionGranted = true
    var registerError: Error?
    var startError: Error?
    var attachCameraError: Error?
    var attachInputsError: Error?
    var restartCameraError: Error?
    /// Permission waits held open until released, oldest first, to test what happens while Meta AI
    /// shows its permission screen.
    var permissionGates: [CheckedContinuation<Void, Never>] = []
    var holdPermission = false
    private(set) var calls: [String] = []

    func count(_ call: String) -> Int { calls.filter { $0 == call }.count }

    func register() async throws {
        calls.append("register")
        if let registerError { throw registerError }
    }

    func ensureCameraPermission() async throws -> Bool {
        calls.append("permission")
        if holdPermission { await withCheckedContinuation { permissionGates.append($0) } }
        return permissionGranted
    }

    func releaseOldestPermission() {
        guard !permissionGates.isEmpty else { return }
        permissionGates.removeFirst().resume()
    }

    func restartCamera() throws {
        calls.append("restartCamera")
        if let restartCameraError { throw restartCameraError }
    }

    func startSession() throws {
        calls.append("startSession")
        if let startError { throw startError }
    }

    func stopSession() { calls.append("stopSession") }

    func attachCamera() throws {
        calls.append("attachCamera")
        if let attachCameraError { throw attachCameraError }
    }

    func attachInputs() throws {
        calls.append("attachInputs")
        if let attachInputsError { throw attachInputsError }
    }

    func capturePhoto() { calls.append("capturePhoto") }
    func reviveInputs() { calls.append("reviveInputs") }

    func send(_ event: GlassesEvent) { onEvent?(event) }

    /// A healthy session start: the session runs, then stills work.
    func becomeReady() {
        send(.session(.started))
        send(.photoReady)
    }
}

final class TestClock: @unchecked Sendable {
    var now = Date(timeIntervalSince1970: 1_000_000)
}

private struct Boom: Error, UserFacingError {
    let userMessage: String
}

@MainActor
final class GlassesControllerTests: XCTestCase {
    private var fake: FakeGlasses!
    private var clock: TestClock!

    override func setUp() async throws {
        try await super.setUp()
        fake = FakeGlasses()
        clock = TestClock()
    }

    private func makeController(connectTimeout: Duration = .seconds(30),
                                photoTimeout: Duration = .seconds(15)) -> GlassesController {
        let clock = clock!
        return GlassesController(driver: fake, connectTimeout: connectTimeout, photoTimeout: photoTimeout,
                                 now: { clock.now })
    }

    private func waitUntil(_ what: String, timeout: TimeInterval = 2, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline {
                XCTFail("timed out waiting for \(what)")
                throw CancellationError()
            }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    /// Connects and plays a healthy start, ending in `.ready`.
    private func readyController(connectTimeout: Duration = .seconds(30),
                                 photoTimeout: Duration = .seconds(15)) async -> GlassesController {
        let controller = makeController(connectTimeout: connectTimeout, photoTimeout: photoTimeout)
        await controller.connect()
        fake.becomeReady()
        XCTAssertEqual(controller.status, .ready)
        return controller
    }

    // MARK: Happy path

    func testConnectsAttachesAndTakesAPhoto() async throws {
        let controller = makeController()
        XCTAssertEqual(controller.status, .registered)
        XCTAssertTrue(controller.hasDevice)

        await controller.connect()
        XCTAssertEqual(controller.status, .connecting)
        XCTAssertEqual(fake.calls, ["permission", "startSession"])

        fake.send(.session(.started))
        XCTAssertEqual(fake.count("attachCamera"), 1)
        XCTAssertEqual(fake.count("attachInputs"), 1)
        XCTAssertEqual(controller.status, .connecting, "not ready until stills work")

        fake.send(.photoReady)
        XCTAssertEqual(controller.status, .ready)

        let capture = Task { try await controller.capturePhoto() }
        try await waitUntil("photo request") { fake.count("capturePhoto") == 1 }
        fake.send(.photo(Data([1, 2, 3])))
        let bytes = try await capture.value
        XCTAssertEqual(bytes, Data([1, 2, 3]))
        XCTAssertEqual(fake.count("reviveInputs"), 1, "a photo knocks inputs out; they are re-attached")
    }

    func testConnectTwiceStartsOneSession() async {
        let controller = makeController()
        await controller.connect()
        await controller.connect()
        XCTAssertEqual(fake.count("startSession"), 1)
    }

    // MARK: Bug 1: a failure must not leave the app stuck

    func testSessionErrorEndsTheSessionSoStartWorksAgain() async {
        let controller = await readyController()
        fake.send(.sessionError("All discovered devices are powered off or disconnected"))
        XCTAssertEqual(controller.status, .failed("All discovered devices are powered off or disconnected"))
        XCTAssertEqual(fake.count("stopSession"), 1)

        await controller.connect()
        XCTAssertEqual(fake.count("startSession"), 2, "Start session works again after a failure")
        XCTAssertEqual(controller.status, .connecting)
    }

    func testCameraAttachFailureEndsTheSession() async {
        fake.attachCameraError = GlassesError.cameraUnavailable
        let controller = makeController()
        await controller.connect()
        fake.send(.session(.started))
        XCTAssertEqual(controller.status, .failed(GlassesError.cameraUnavailable.userMessage))
        XCTAssertEqual(fake.count("stopSession"), 1)

        fake.attachCameraError = nil
        await controller.connect()
        fake.becomeReady()
        XCTAssertEqual(controller.status, .ready)
        XCTAssertEqual(fake.count("attachCamera"), 2, "the new session attaches its own camera")
    }

    func testStartSessionThrowingLeavesNoSessionBehind() async {
        fake.startError = Boom(userMessage: "No eligible device available")
        let controller = makeController()
        await controller.connect()
        XCTAssertEqual(controller.status, .failed("No eligible device available"))

        fake.startError = nil
        await controller.connect()
        XCTAssertEqual(fake.count("startSession"), 2)
    }

    func testInputsFailureIsNotFatal() async {
        fake.attachInputsError = Boom(userMessage: "no inputs")
        let controller = makeController()
        await controller.connect()
        fake.becomeReady()
        XCTAssertEqual(controller.status, .ready)
        XCTAssertEqual(controller.lastInput, "inputs unavailable: no inputs")
        XCTAssertEqual(controller.touchpad, .notListening("no inputs"))
    }

    /// The touchpad has its own state, apart from `status`: the camera (and the Ask button) can be
    /// ready while a double tap wouldn't land.
    func testTouchpadStateFollowsTheGlassesAndNeverGatesReady() async {
        let controller = makeController()
        XCTAssertEqual(controller.touchpad, .off)
        await controller.connect()
        XCTAssertEqual(controller.touchpad, .off, "nothing attached before the session starts")
        fake.becomeReady()
        XCTAssertEqual(controller.touchpad, .starting)
        XCTAssertEqual(controller.status, .ready, "ready doesn't wait for the touchpad")

        fake.send(.touchpad(.listening))
        XCTAssertEqual(controller.touchpad, .listening)
        fake.send(.touchpad(.notListening("it stopped responding")))
        XCTAssertEqual(controller.touchpad, .notListening("it stopped responding"))
        XCTAssertEqual(controller.status, .ready)

        controller.disconnect()
        XCTAssertEqual(controller.touchpad, .off)
        fake.send(.touchpad(.listening))
        XCTAssertEqual(controller.touchpad, .off, "late news from an ended session is ignored")
    }

    func testTouchpadGoesOffWhenTheSessionFails() async {
        let controller = await readyController()
        fake.send(.touchpad(.listening))
        fake.send(.sessionError("gone"))
        XCTAssertEqual(controller.touchpad, .off)
    }

    // MARK: Bug 2: connecting must end

    func testConnectingTimesOutAndEndsTheSession() async throws {
        let controller = makeController(connectTimeout: .milliseconds(50))
        await controller.connect()
        fake.send(.session(.started)) // session runs, but the camera never comes up
        try await waitUntil("connect deadline") {
            if case .failed = controller.status { return true }
            return false
        }
        guard case .failed(let why) = controller.status else { return XCTFail("expected failure") }
        XCTAssertTrue(why.contains("didn't get ready"), why)
        XCTAssertEqual(fake.count("stopSession"), 1)
    }

    func testCancelWhileConnecting() async throws {
        let controller = makeController(connectTimeout: .milliseconds(50))
        await controller.connect()
        controller.disconnect()
        XCTAssertEqual(controller.status, .stopped)
        XCTAssertEqual(fake.count("stopSession"), 1)
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(controller.status, .stopped, "a cancelled connect's deadline never fires")
    }

    func testCancelDuringPermissionScreenNeverStartsTheSession() async throws {
        fake.holdPermission = true
        let controller = makeController()
        let connecting = Task { await controller.connect() }
        try await waitUntil("permission screen") { fake.permissionGates.count == 1 }
        controller.disconnect()
        fake.releaseOldestPermission()
        await connecting.value
        XCTAssertEqual(fake.count("startSession"), 0)
        XCTAssertEqual(controller.status, .stopped)
    }

    /// Cancel, then Start again while Meta AI's screen is still up: only the newer attempt may
    /// start a session, even when the older one's permission answer comes back first.
    func testCancelThenReconnectDuringPermissionStartsOnlyTheNewAttempt() async throws {
        fake.holdPermission = true
        let controller = makeController()
        let first = Task { await controller.connect() }
        try await waitUntil("first permission screen") { fake.permissionGates.count == 1 }
        controller.disconnect()
        let second = Task { await controller.connect() }
        try await waitUntil("second permission screen") { fake.permissionGates.count == 2 }

        fake.releaseOldestPermission()
        await first.value
        XCTAssertEqual(fake.count("startSession"), 0, "the cancelled attempt starts nothing")

        fake.releaseOldestPermission()
        await second.value
        XCTAssertEqual(fake.count("startSession"), 1)
        XCTAssertEqual(controller.status, .connecting)
    }

    func testReadyCancelsTheDeadline() async throws {
        let controller = await readyController(connectTimeout: .milliseconds(50))
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(controller.status, .ready)
    }

    // MARK: Bug 3: pause on the glasses

    func testPauseShowsAndPhotoFailsFast() async throws {
        let controller = await readyController()
        fake.send(.session(.paused))
        XCTAssertEqual(controller.status, .paused)
        do {
            _ = try await controller.capturePhoto()
            XCTFail("expected paused")
        } catch {
            XCTAssertEqual(error as? GlassesError, .paused)
        }
        XCTAssertEqual(fake.count("capturePhoto"), 0, "no photo request while paused")

        fake.send(.session(.started)) // resumed
        XCTAssertEqual(controller.status, .ready)
        XCTAssertEqual(fake.count("attachCamera"), 1, "resume doesn't attach a second camera")
    }

    func testPauseFailsAPhotoInFlight() async throws {
        let controller = await readyController()
        let capture = Task { try await controller.capturePhoto() }
        try await waitUntil("photo request") { fake.count("capturePhoto") == 1 }
        fake.send(.session(.paused))
        do {
            _ = try await capture.value
            XCTFail("expected paused")
        } catch {
            XCTAssertEqual(error as? GlassesError, .paused)
        }
    }

    func testResumeWithoutCameraRestartsIt() async throws {
        let controller = await readyController()
        fake.send(.session(.paused))
        fake.send(.photoStopped)
        XCTAssertEqual(fake.count("restartCamera"), 0, "no restart while paused")
        fake.send(.session(.started))
        XCTAssertEqual(controller.status, .connecting)
        XCTAssertEqual(fake.count("restartCamera"), 1, "resume wakes the camera again")
        fake.send(.photoReady)
        XCTAssertEqual(controller.status, .ready)
    }

    func testResumeRevivesInputs() async {
        let controller = await readyController()
        let before = fake.count("reviveInputs")
        fake.send(.session(.paused))
        fake.send(.session(.started))
        XCTAssertEqual(controller.status, .ready)
        XCTAssertEqual(fake.count("reviveInputs"), before + 1, "inputs re-added after a resume")
    }

    func testResumeWithCameraStillUpDoesNotRestartIt() async {
        let controller = await readyController()
        fake.send(.session(.paused))
        fake.send(.session(.started))
        XCTAssertEqual(controller.status, .ready)
        XCTAssertEqual(fake.count("restartCamera"), 0)
    }

    // MARK: Bug 4: status messages don't overwrite each other

    func testLateStoppedKeepsTheFailureMessage() async {
        let controller = await readyController()
        fake.send(.sessionError("boom"))
        fake.send(.session(.stopped))
        XCTAssertEqual(controller.status, .failed("boom"))
    }

    func testRegistrationChangeKeepsTheFailureMessage() async {
        let controller = await readyController()
        fake.send(.sessionError("boom"))
        fake.send(.registration(false))
        XCTAssertEqual(controller.status, .failed("boom"))
        XCTAssertFalse(controller.isRegistered)
    }

    func testRegistrationMovesTheIdleStates() {
        fake.isRegistered = false
        let controller = makeController()
        XCTAssertEqual(controller.status, .notRegistered)
        fake.send(.registration(true))
        XCTAssertEqual(controller.status, .registered)
        XCTAssertTrue(controller.isRegistered)
        fake.send(.registration(false))
        XCTAssertEqual(controller.status, .notRegistered)
    }

    func testConnectWhileUnregisteredDoesNothing() async {
        fake.isRegistered = false
        let controller = makeController()
        await controller.connect()
        XCTAssertEqual(controller.status, .notRegistered)
        XCTAssertTrue(fake.calls.isEmpty)
    }

    func testRegistrationFailureIsShown() async {
        fake.isRegistered = false
        fake.registerError = Boom(userMessage: "Meta AI isn't installed")
        let controller = makeController()
        await controller.register()
        XCTAssertEqual(controller.status, .failed("Registration failed: Meta AI isn't installed"))
        XCTAssertFalse(controller.isRegistered, "the screen still offers Connect to Meta AI")
    }

    func testGlassesEndingTheSession() async {
        let controller = await readyController()
        fake.send(.session(.stopped))
        XCTAssertEqual(controller.status, .stopped)
        XCTAssertEqual(fake.count("stopSession"), 1)
        await controller.connect()
        XCTAssertEqual(fake.count("startSession"), 2)
    }

    // MARK: Bug 5: a late photo never answers the next question

    /// One capture that times out, the next one asked right after (the realistic gap).
    private func timeOutOneCapture(_ controller: GlassesController) async {
        do {
            _ = try await controller.capturePhoto()
            XCTFail("expected timeout")
        } catch {
            XCTAssertEqual(error as? GlassesError, .photoTimedOut)
        }
        clock.now = clock.now.addingTimeInterval(16)
    }

    func testLatePhotoFromATimedOutRequestIsDropped() async throws {
        let controller = await readyController(photoTimeout: .milliseconds(50))
        await timeOutOneCapture(controller)
        let capture = Task { try await controller.capturePhoto() }
        try await waitUntil("second photo request") { fake.count("capturePhoto") == 2 }
        fake.send(.photo(Data([0xAA]))) // the late answer to the first request
        fake.send(.photo(Data([0xBB])))
        let bytes = try await capture.value
        XCTAssertEqual(bytes, Data([0xBB]))
    }

    func testLatePhotoErrorFromATimedOutRequestIsDropped() async throws {
        let controller = await readyController(photoTimeout: .milliseconds(50))
        await timeOutOneCapture(controller)
        let capture = Task { try await controller.capturePhoto() }
        try await waitUntil("second photo request") { fake.count("capturePhoto") == 2 }
        fake.send(.photoError("late failure of the first request"))
        fake.send(.photo(Data([0xCC])))
        let bytes = try await capture.value
        XCTAssertEqual(bytes, Data([0xCC]))
    }

    /// A request the glasses never answer is forgotten after `lateAnswerWindow`, so it can't
    /// swallow photos forever.
    func testUnansweredRequestIsForgottenAfterTheWindow() async throws {
        let controller = await readyController(photoTimeout: .milliseconds(50))
        await timeOutOneCapture(controller)
        clock.now = clock.now.addingTimeInterval(controller.lateAnswerWindow + 1)
        let capture = Task { try await controller.capturePhoto() }
        try await waitUntil("second photo request") { fake.count("capturePhoto") == 2 }
        fake.send(.photo(Data([0xDD])))
        let bytes = try await capture.value
        XCTAssertEqual(bytes, Data([0xDD]))
    }

    /// Review 3: request A is never answered; B's photo gets taken for A's late answer and B times
    /// out. That must reset the count so C, asked right after, works.
    func testNeverAnsweredRequestCostsOneAskNotEvery() async throws {
        let controller = await readyController(photoTimeout: .milliseconds(50))
        await timeOutOneCapture(controller) // A: never answered

        let b = Task { try await controller.capturePhoto() }
        try await waitUntil("B request") { fake.count("capturePhoto") == 2 }
        fake.send(.photo(Data([0xB0]))) // really B's, but read as A's late answer
        do {
            _ = try await b.value
            XCTFail("expected B to time out")
        } catch {
            XCTAssertEqual(error as? GlassesError, .photoTimedOut)
        }

        clock.now = clock.now.addingTimeInterval(1) // well inside the 30 s window
        let c = Task { try await controller.capturePhoto() }
        try await waitUntil("C request") { fake.count("capturePhoto") == 3 }
        fake.send(.photo(Data([0xC0])))
        let bytes = try await c.value
        XCTAssertEqual(bytes, Data([0xC0]))
    }

    func testPhotoWithNoRequestIsIgnored() async throws {
        let controller = await readyController()
        fake.send(.photo(Data([9])))
        fake.send(.photoError("stray"))
        let capture = Task { try await controller.capturePhoto() }
        try await waitUntil("photo request") { fake.count("capturePhoto") == 1 }
        fake.send(.photo(Data([10])))
        let bytes = try await capture.value
        XCTAssertEqual(bytes, Data([10]))
    }

    func testPhotoErrorFailsTheCapture() async throws {
        let controller = await readyController()
        let capture = Task { try await controller.capturePhoto() }
        try await waitUntil("photo request") { fake.count("capturePhoto") == 1 }
        fake.send(.photoError("busy"))
        do {
            _ = try await capture.value
            XCTFail("expected photo failure")
        } catch {
            XCTAssertEqual(error as? GlassesError, .photoFailed("busy"))
        }
        XCTAssertEqual(controller.status, .ready, "one bad photo doesn't end the session")
    }

    func testSecondCaptureWhileOneIsPendingIsRefused() async throws {
        let controller = await readyController()
        let first = Task { try await controller.capturePhoto() }
        try await waitUntil("photo request") { fake.count("capturePhoto") == 1 }
        do {
            _ = try await controller.capturePhoto()
            XCTFail("expected notReady")
        } catch {
            XCTAssertEqual(error as? GlassesError, .notReady)
        }
        fake.send(.photo(Data([1])))
        _ = try await first.value
    }

    func testCameraDroppingOutIsRestartedOrFails() async throws {
        let controller = await readyController(connectTimeout: .milliseconds(50))
        fake.send(.photoStopped)
        XCTAssertEqual(controller.status, .connecting)
        XCTAssertEqual(fake.count("restartCamera"), 1)
        fake.send(.photoReady)
        XCTAssertEqual(controller.status, .ready)

        fake.send(.photoStopped)
        XCTAssertEqual(fake.count("restartCamera"), 2)
        try await waitUntil("deadline after camera loss") {
            if case .failed = controller.status { return true }
            return false
        }
    }

    /// Review 3: if stopping the wake-up stream also takes stills down, restarts would loop forever
    /// (each one re-arming the deadline). Too many in a minute fails the session instead.
    func testCameraFlappingFailsInsteadOfLooping() async {
        let controller = await readyController()
        for _ in 0..<GlassesController.maxRestartsPerMinute {
            fake.send(.photoStopped)
            fake.send(.photoReady)
        }
        XCTAssertEqual(controller.status, .ready)
        XCTAssertEqual(fake.count("restartCamera"), GlassesController.maxRestartsPerMinute)
        fake.send(.photoStopped)
        guard case .failed(let why) = controller.status else { return XCTFail("expected failure") }
        XCTAssertTrue(why.contains("keeps dropping out"), why)
        XCTAssertEqual(fake.count("restartCamera"), GlassesController.maxRestartsPerMinute)
    }

    func testRestartsSpreadOverTimeAreFine() async {
        let controller = await readyController()
        for _ in 0..<(GlassesController.maxRestartsPerMinute + 2) {
            fake.send(.photoStopped)
            fake.send(.photoReady)
            clock.now = clock.now.addingTimeInterval(30)
        }
        XCTAssertEqual(controller.status, .ready)
    }

    func testDeviceNoticeShowsWithOrWithoutASessionAndClears() async {
        let controller = makeController()
        fake.send(.deviceNotice("Your glasses need a firmware update in Meta AI."))
        XCTAssertEqual(controller.deviceNotice, "Your glasses need a firmware update in Meta AI.")
        await controller.connect()
        XCTAssertEqual(controller.deviceNotice, "Your glasses need a firmware update in Meta AI.",
                       "a new session doesn't hide a standing device notice")
        fake.send(.deviceNotice(nil))
        XCTAssertEqual(controller.deviceNotice, "")
    }

    func testWarningAfterTheSessionEndedIsIgnored() async {
        let controller = await readyController()
        controller.disconnect()
        fake.send(.sessionWarning("late"))
        XCTAssertEqual(controller.notice, "")
    }

    func testCameraRestartFailureEndsTheSession() async {
        fake.restartCameraError = GlassesError.cameraUnavailable
        let controller = await readyController()
        fake.send(.photoStopped)
        XCTAssertEqual(controller.status, .failed(GlassesError.cameraUnavailable.userMessage))
        XCTAssertEqual(fake.count("stopSession"), 1)
    }

    // MARK: Review 2: nonblocking warnings

    func testSessionWarningIsShownAndTheSessionCarriesOn() async throws {
        let controller = await readyController()
        fake.send(.sessionWarning("Update suggested for your glasses."))
        XCTAssertEqual(controller.status, .ready)
        XCTAssertEqual(controller.notice, "Update suggested for your glasses.")
        XCTAssertEqual(fake.count("stopSession"), 0)

        controller.disconnect()
        await controller.connect()
        XCTAssertEqual(controller.notice, "", "a new session clears the old notice")
    }

    // MARK: Inputs and the unavailable controller

    func testTriggers() async {
        let controller = await readyController()
        var triggers = 0
        controller.onTrigger = { triggers += 1 }
        fake.send(.input(.doubleTap))
        fake.send(.input(.captureButton))
        fake.send(.input(.other("tap and hold")))
        XCTAssertEqual(triggers, 2)
        XCTAssertEqual(controller.lastInput, "ignored tap and hold")
    }

    func testUnavailableControllerExplainsAndDoesNothing() async {
        let controller = GlassesController(unavailable: "SDK didn't start")
        XCTAssertEqual(controller.status, .failed("SDK didn't start"))
        await controller.connect()
        XCTAssertEqual(controller.status, .failed("SDK didn't start"))
        do {
            _ = try await controller.capturePhoto()
            XCTFail("expected notReady")
        } catch {
            XCTAssertEqual(error as? GlassesError, .notReady)
        }
    }

    func testFullAskThroughFakeGlasses() async throws {
        struct EchoBrain: ClaudeAsking {
            func ask(question: String, image: ImageInput?, silent: Bool) async throws -> ClaudeAnswer {
                ClaudeAnswer(text: "saw \(image?.data.count ?? 0) bytes: \(question)", model: nil, inputTokens: 0, outputTokens: 0)
            }
        }
        struct Camera: PhotoCapturing {
            let controller: GlassesController
            func capturePhoto() async throws -> ImageInput {
                ImageInput(data: try await controller.capturePhoto(), mediaType: "image/jpeg")
            }
        }
        let controller = await readyController()
        let recorder = Recorder()
        let pipeline = AskPipeline(camera: Camera(controller: controller), listener: FakeListener(recorder: recorder),
                                   claude: EchoBrain(), speaker: FakeSpeaker(recorder: recorder),
                                   display: FakeDisplay(recorder: recorder))
        let fake = fake!
        let answering = Task { await pipeline.run(.silent(question: "What is this?", whisper: false)) }
        try await waitUntil("photo request") { fake.count("capturePhoto") == 1 }
        fake.send(.photo(Data([1, 2, 3, 4])))
        let outcome = await answering.value
        guard case .answered(let answer) = outcome else { return XCTFail("expected answer, got \(outcome)") }
        XCTAssertEqual(answer.text, "saw 4 bytes: What is this?")
        XCTAssertEqual(recorder.events, ["show:saw 4 bytes: What is this?"])
    }
}
