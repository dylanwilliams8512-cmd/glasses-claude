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
    /// Held open until released, to test cancelling while Meta AI shows its permission screen.
    var permissionGate: CheckedContinuation<Void, Never>?
    var holdPermission = false
    private(set) var calls: [String] = []

    func count(_ call: String) -> Int { calls.filter { $0 == call }.count }

    func register() async throws {
        calls.append("register")
        if let registerError { throw registerError }
    }

    func ensureCameraPermission() async throws -> Bool {
        calls.append("permission")
        if holdPermission { await withCheckedContinuation { permissionGate = $0 } }
        return permissionGranted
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
        fake.send(.photo(Data([1, 2, 3]), takenAt: clock.now))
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
        try await waitUntil("permission screen") { fake.permissionGate != nil }
        controller.disconnect()
        fake.permissionGate?.resume()
        await connecting.value
        XCTAssertEqual(fake.count("startSession"), 0)
        XCTAssertEqual(controller.status, .stopped)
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

    func testResumeWithoutCameraWaitsForIt() async throws {
        let controller = await readyController()
        fake.send(.session(.paused))
        fake.send(.photoStopped)
        fake.send(.session(.started))
        XCTAssertEqual(controller.status, .connecting)
        fake.send(.photoReady)
        XCTAssertEqual(controller.status, .ready)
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

    func testPhotoFromATimedOutRequestIsDropped() async throws {
        let controller = await readyController(photoTimeout: .milliseconds(50))
        do {
            _ = try await controller.capturePhoto()
            XCTFail("expected timeout")
        } catch {
            XCTAssertEqual(error as? GlassesError, .photoTimedOut)
        }
        let firstAsk = clock.now

        clock.now = firstAsk.addingTimeInterval(60)
        let capture = Task { try await controller.capturePhoto() }
        try await waitUntil("second photo request") { fake.count("capturePhoto") == 2 }
        fake.send(.photo(Data([0xAA]), takenAt: firstAsk.addingTimeInterval(1))) // the late one
        fake.send(.photo(Data([0xBB]), takenAt: clock.now))
        let bytes = try await capture.value
        XCTAssertEqual(bytes, Data([0xBB]))
    }

    func testPhotoWithinClockSlackCounts() async throws {
        let controller = await readyController()
        let capture = Task { try await controller.capturePhoto() }
        try await waitUntil("photo request") { fake.count("capturePhoto") == 1 }
        fake.send(.photo(Data([7]), takenAt: clock.now.addingTimeInterval(-2))) // glasses clock 2 s behind
        let bytes = try await capture.value
        XCTAssertEqual(bytes, Data([7]))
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
        fake.send(.photo(Data([1]), takenAt: clock.now))
        _ = try await first.value
    }

    func testCameraDroppingOutRecoversOrFails() async throws {
        let controller = await readyController(connectTimeout: .milliseconds(50))
        fake.send(.photoStopped)
        XCTAssertEqual(controller.status, .connecting)
        fake.send(.photoReady)
        XCTAssertEqual(controller.status, .ready)

        fake.send(.photoStopped)
        try await waitUntil("deadline after camera loss") {
            if case .failed = controller.status { return true }
            return false
        }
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
        let clock = clock!
        let answering = Task { await pipeline.run(.silent(question: "What is this?", whisper: false)) }
        try await waitUntil("photo request") { fake.count("capturePhoto") == 1 }
        fake.send(.photo(Data([1, 2, 3, 4]), takenAt: clock.now))
        let outcome = await answering.value
        guard case .answered(let answer) = outcome else { return XCTFail("expected answer, got \(outcome)") }
        XCTAssertEqual(answer.text, "saw 4 bytes: What is this?")
        XCTAssertEqual(recorder.events, ["show:saw 4 bytes: What is this?"])
    }
}
