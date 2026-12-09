import XCTest
@testable import GlassesCore

final class AskPipelineTests: XCTestCase {
    private func pipeline(
        _ r: Recorder,
        camera: FakeCamera? = nil,
        listener: FakeListener? = nil,
        claude: FakeClaude? = nil,
        stages: Recorder? = nil
    ) -> AskPipeline {
        AskPipeline(
            camera: camera ?? FakeCamera(recorder: r),
            listener: listener ?? FakeListener(recorder: r),
            claude: claude ?? FakeClaude(recorder: r),
            speaker: FakeSpeaker(recorder: r),
            display: FakeDisplay(recorder: r),
            onStage: { stages?.log($0.rawValue) }
        )
    }

    func testVoiceLoopRunsStagesInOrder() async {
        let r = Recorder(), stages = Recorder()
        let outcome = await pipeline(r, stages: stages).run(.voice)

        guard case .answered(let answer) = outcome else { return XCTFail("expected answer, got \(outcome)") }
        XCTAssertEqual(answer.text, "A ceiling fan.")
        XCTAssertEqual(r.events, [
            "photo",
            "listen",
            "claude:What is this?:silent=false:image=true",
            "show:A ceiling fan.",
            "speak:A ceiling fan.:1.0",
        ])
        XCTAssertEqual(stages.events, ["capturing", "listening", "thinking", "speaking", "idle"])
    }

    func testPhotoIsTakenBeforeMicTurnsOn() async {
        // Guards the workaround for DAT issue #260 (no still photos while the mic is on HFP).
        let r = Recorder()
        _ = await pipeline(r).run(.voice)
        let events = r.events
        XCTAssertLessThan(try XCTUnwrap(events.firstIndex(of: "photo")), try XCTUnwrap(events.firstIndex(of: "listen")))
    }

    func testSilentModeNeverUsesMicOrSpeaker() async {
        let r = Recorder()
        let outcome = await pipeline(r).run(.silent(question: AskMode.defaultSilentQuestion, whisper: false))
        guard case .answered = outcome else { return XCTFail("expected answer") }
        XCTAssertEqual(r.events, [
            "photo",
            "claude:What am I looking at?:silent=true:image=true",
            "show:A ceiling fan.",
        ])
    }

    func testWhisperModeSpeaksQuietly() async {
        let r = Recorder()
        _ = await pipeline(r).run(.silent(question: "Read this", whisper: true))
        XCTAssertEqual(r.events.last, "speak:A ceiling fan.:\(AskMode.whisperVolume)")
    }

    func testEmptyQuestionStopsBeforeClaude() async {
        let r = Recorder()
        let outcome = await pipeline(r, listener: FakeListener(recorder: r, question: "   ")).run(.voice)
        XCTAssertEqual(outcome, .failed("Didn't catch a question."))
        XCTAssertFalse(r.events.contains { $0.hasPrefix("claude:") })
    }

    func testCameraFailureIsReportedAndNothingElseRuns() async {
        struct CameraDown: Error {}
        let r = Recorder()
        let outcome = await pipeline(r, camera: FakeCamera(recorder: r, error: CameraDown())).run(.voice)
        guard case .failed = outcome else { return XCTFail("expected failure") }
        XCTAssertEqual(r.events.first, "photo")
        XCTAssertFalse(r.events.contains("listen"))
        XCTAssertTrue(r.events.last?.hasPrefix("show:") ?? false)
    }

    func testClaudeErrorShowsFriendlyMessage() async {
        let r = Recorder()
        let claude = FakeClaude(recorder: r, result: .failure(.http(status: 429, type: "rate_limit_error", message: nil)))
        let outcome = await pipeline(r, claude: claude).run(.voice)
        XCTAssertEqual(outcome, .failed("Rate limited. Try again in a moment."))
        XCTAssertEqual(r.events.last, "show:Rate limited. Try again in a moment.")
        XCTAssertFalse(r.events.contains { $0.hasPrefix("speak:") })
    }

    func testSecondTriggerWhileBusyIsIgnored() async {
        let r = Recorder()
        let p = pipeline(r, claude: FakeClaude(recorder: r, delayNanos: 300_000_000))
        async let first = p.run(.voice)
        try? await Task.sleep(nanoseconds: 50_000_000)
        let second = await p.run(.voice)
        XCTAssertEqual(second, .busy)
        guard case .answered = await first else { return XCTFail("first run should finish") }
        let stage = await p.stage
        XCTAssertEqual(stage, .idle)
        XCTAssertEqual(r.events.filter { $0 == "photo" }.count, 1)
    }

    func testFullLoopWithStubbedHTTP() async {
        // End to end through the real ClaudeClient, with only the network stubbed.
        StubURLProtocol.reset([.init(status: 200, body: Fixtures.success(text: "That's a ceiling fan."))])
        let r = Recorder()
        let client = ClaudeClient(config: Fixtures.config, session: StubURLProtocol.session()) { _ in }
        let p = AskPipeline(
            camera: FakeCamera(recorder: r),
            listener: FakeListener(recorder: r),
            claude: client,
            speaker: FakeSpeaker(recorder: r),
            display: FakeDisplay(recorder: r)
        )
        let outcome = await p.run(.voice)
        guard case .answered(let answer) = outcome else { return XCTFail("expected answer, got \(outcome)") }
        XCTAssertEqual(answer.text, "That's a ceiling fan.")
        XCTAssertEqual(r.events.last, "speak:That's a ceiling fan.:1.0")
        XCTAssertEqual(StubURLProtocol.requests.count, 1)
    }
}
