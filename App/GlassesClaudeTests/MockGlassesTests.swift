import GlassesCore
import MWDATCore
import MWDATMockDevice
import XCTest
@testable import GlassesClaude

// Runs the real GlassesController and Meta driver against Meta's simulated glasses (MockDeviceKit). Needs macOS + the iOS
// simulator. Meta issue #331: mock photo delivery is empty on the iOS 27 simulator, so run on iOS 26.

@MainActor
final class MockGlassesTests: XCTestCase {
    private var glasses: MockGlasses?

    override func setUp() async throws {
        try await super.setUp()
        // The host app configures the SDK at launch (as Meta's sample does), so alreadyConfigured is normal;
        // anything else means the SDK can't run here, so stop before touching Wearables.shared (it traps).
        do {
            try Wearables.configure()
        } catch {
            if error != .alreadyConfigured {
                XCTFail("Wearables.configure() failed in this simulator: \(error)")
                throw error
            }
        }
        MockDeviceKit.shared.enable()
        let device = try MockDeviceKit.shared.pairGlasses(model: .rayBanMeta)
        glasses = device
        // Same steps as Meta's CameraAccess test: power on, don, then give the SDK a second to see it.
        device.powerOn()
        device.don()
        try await Task.sleep(nanoseconds: 1_000_000_000)

        // 1x1 PNG as the photo the mock returns. The mock has two photo sources: `camera` feeds
        // stream.capturePhoto, `cameraCapture` feeds camera.photo (the API the app uses). Set both,
        // as Meta's BirdSpotter does, so either path gets the picture.
        let png = try XCTUnwrap(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNkYAAAAAYAAjCB0C8AAAAASUVORK5CYII="))
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("mock-photo.png")
        try png.write(to: url)
        device.services.camera.setCapturedImage(fileURL: url)
        device.services.cameraCapture.setCapturedPhoto(fileURL: url)

        // The app wakes the camera with a short stream before stills, and a mock stream needs a
        // video to play. CI downloads Meta's own HEVC test clip (samples/CameraAccess/.../plant.mp4)
        // into this folder; it isn't committed. Fail loudly without it: no feed means no stream.
        let clip = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "plant", withExtension: "mp4"),
                                 "plant.mp4 missing from the test bundle; CI downloads it before xcodegen")
        device.services.camera.setCameraFeed(fileURL: clip)
    }

    override func tearDown() async throws {
        await MockDeviceKit.shared.disable()
        glasses = nil
        try await super.tearDown()
    }

    /// `what` is read at failure time, so it can report the SDK's state at that moment.
    private func waitFor(_ what: @autoclosure () -> String, timeout: TimeInterval = 20, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline { XCTFail("timed out waiting for \(what())"); throw CancellationError() }
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    /// Taps the touchpad once a second while the inputs are active, until a trigger lands. One shot
    /// can race the inputs going down (a photo crossing takes them down a moment after the image
    /// arrives, so `inputsActive` can still read true), and the mock drops calls made while Inputs
    /// isn't active. What this proves: a double tap does trigger, whatever the timing.
    private func tapUntilTriggered(_ driver: MetaGlassesDriver, _ triggers: () -> Int,
                                   _ what: String, timeout: TimeInterval = 20) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while triggers() == 0 {
            if Date() > deadline { XCTFail("no trigger \(what) (\(driver.sdkSnapshot))"); throw CancellationError() }
            if driver.inputsActive { glasses?.services.input.select(source: .captouch) }
            try await Task.sleep(for: .seconds(1))
        }
    }

    func testConnectsAndTakesAPhoto() async throws {
        let driver = MetaGlassesDriver(wearables: Wearables.shared)
        let link = GlassesController(driver: driver)
        defer { link.disconnect() }
        try await waitFor("device (\(driver.sdkSnapshot))") { link.hasDevice }
        await link.connect()
        try await waitFor("ready (status \(link.status); \(driver.sdkSnapshot))") { link.status == .ready }

        let image = try await GlassesCamera(link: link).capturePhoto()
        XCTAssertEqual(image.mediaType, "image/jpeg")
        XCTAssertFalse(image.data.isEmpty)
    }

    func testDoubleTapTriggersAnAsk() async throws {
        let driver = MetaGlassesDriver(wearables: Wearables.shared)
        let link = GlassesController(driver: driver)
        defer { link.disconnect() }
        var triggers = 0
        link.onTrigger = { triggers += 1 }
        try await waitFor("device (\(driver.sdkSnapshot))") { link.hasDevice }
        await link.connect()
        try await waitFor("ready (status \(link.status); \(driver.sdkSnapshot))") { link.status == .ready }
        // Inputs come up after the camera; a tap before they're active goes nowhere.
        try await tapUntilTriggered(driver, { triggers }, "after ready")
        XCTAssertGreaterThanOrEqual(triggers, 1)
        try await waitFor("touchpad listening (\(link.touchpad); \(driver.sdkSnapshot))") { link.touchpad == .listening }
    }

    /// A photo knocks the inputs capability out and the driver re-adds it (with the wake-up stream
    /// already stopped). The trigger must still work after a photo.
    func testDoubleTapStillWorksAfterAPhoto() async throws {
        let driver = MetaGlassesDriver(wearables: Wearables.shared)
        let link = GlassesController(driver: driver)
        defer { link.disconnect() }
        var triggers = 0
        link.onTrigger = { triggers += 1 }
        try await waitFor("device (\(driver.sdkSnapshot))") { link.hasDevice }
        await link.connect()
        try await waitFor("ready (status \(link.status); \(driver.sdkSnapshot))") { link.status == .ready }

        _ = try await link.capturePhoto()
        // A photo can take the inputs down; the driver brings them back on its own.
        try await tapUntilTriggered(driver, { triggers }, "after a photo")
        XCTAssertGreaterThanOrEqual(triggers, 1)
        try await waitFor("touchpad listening (\(link.touchpad); \(driver.sdkSnapshot))") { link.touchpad == .listening }
    }

    /// A single tap on the glasses pauses the session and another resumes it; the touchpad must
    /// still trigger afterwards (on real glasses a resume can leave inputs dead). EXPLORATORY until
    /// it has passed once: Meta doesn't document that the mock's `captouch.tap()` pauses a session.
    /// Keep it out of any gating workflow until then.
    func testPauseAndResumeKeepTheTouchpadWorking() async throws {
        let driver = MetaGlassesDriver(wearables: Wearables.shared)
        let link = GlassesController(driver: driver)
        defer { link.disconnect() }
        var triggers = 0
        link.onTrigger = { triggers += 1 }
        try await waitFor("device (\(driver.sdkSnapshot))") { link.hasDevice }
        await link.connect()
        try await waitFor("ready (status \(link.status); \(driver.sdkSnapshot))") { link.status == .ready }

        glasses?.services.captouch.tap()
        try await waitFor("paused after captouch.tap() (the mock may not support tap-to-pause; status \(link.status); \(driver.sdkSnapshot))") { link.status == .paused }
        glasses?.services.captouch.tap()
        try await waitFor("ready after resume (status \(link.status); \(driver.sdkSnapshot))") { link.status == .ready }

        try await tapUntilTriggered(driver, { triggers }, "after pause and resume")
        XCTAssertGreaterThanOrEqual(triggers, 1)
        try await waitFor("touchpad listening (\(link.touchpad); \(driver.sdkSnapshot))") { link.touchpad == .listening }
    }

    func testFullAskThroughMockGlassesWithFakeBrain() async throws {
        struct EchoBrain: ClaudeAsking {
            func ask(question: String, image: ImageInput?, silent: Bool) async throws -> ClaudeAnswer {
                ClaudeAnswer(text: "saw \(image?.data.isEmpty == false ? "a photo" : "nothing"): \(question)", model: nil, inputTokens: 0, outputTokens: 0)
            }
        }
        struct Quiet: AnswerSpeaking { func speak(_ text: String, volume: Float) async throws {} }
        struct NoMic: QuestionListening { func listenForQuestion() async throws -> String { "unused" } }

        let driver = MetaGlassesDriver(wearables: Wearables.shared)
        let link = GlassesController(driver: driver)
        defer { link.disconnect() }
        try await waitFor("device (\(driver.sdkSnapshot))") { link.hasDevice }
        await link.connect()
        try await waitFor("ready (status \(link.status); \(driver.sdkSnapshot))") { link.status == .ready }

        let board = AnswerBoard()
        let pipeline = AskPipeline(camera: GlassesCamera(link: link), listener: NoMic(), claude: EchoBrain(),
                                   speaker: Quiet(), display: PhoneDisplay(board: board))
        let outcome = await pipeline.run(.silent(question: "What is this?", whisper: false))
        guard case .answered(let answer) = outcome else { return XCTFail("expected answer, got \(outcome)") }
        XCTAssertEqual(answer.text, "saw a photo: What is this?")
        XCTAssertEqual(board.text, "saw a photo: What is this?")
    }
}
