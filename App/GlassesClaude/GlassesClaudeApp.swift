import GlassesCore
import MWDATCore
import Observation
import SwiftUI

@main
struct GlassesClaudeApp: App {
    @State private var model: AppModel

    init() {
        let link: GlassesLink
        if Self.isUnitTestHost {
            // Unit tests configure the SDK themselves, then enable MockDeviceKit (Meta's documented
            // order), so the host app must leave the SDK alone.
            link = GlassesLink(unavailable: "Running as a test host.")
        } else {
            do {
                try Wearables.configure()
                link = GlassesLink(wearables: Wearables.shared)
            } catch {
                NSLog("[GlassesClaude] Wearables.configure failed: \(error)")
                link = GlassesLink(unavailable: "Glasses SDK didn't start (\(error)). Reinstall the app or update Meta AI.")
            }
        }
        _model = State(wrappedValue: AppModel(link: link))
    }

    private static var isUnitTestHost: Bool {
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
    }

    var body: some Scene {
        WindowGroup {
            ContentView(model: model)
                .onOpenURL { url in
                    // Only Meta AI callbacks go to the SDK (pattern from Meta's samples).
                    guard let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
                          items.contains(where: { $0.name == "metaWearablesAction" }) else { return }
                    Task { await model.link.handleUrl(url) }
                }
        }
    }
}

/// Answer text shown on the phone.
@Observable
@MainActor
final class AnswerBoard {
    var text = ""
}

struct PhoneDisplay: AnswerDisplaying {
    let board: AnswerBoard
    func show(_ text: String) async {
        await MainActor.run { board.text = text }
    }
}

@Observable
@MainActor
final class AppModel {
    var settings = AppSettings()
    let link: GlassesLink
    let board = AnswerBoard()
    var stage: PipelineStage = .idle
    var silentQuestion = AskMode.defaultSilentQuestion

    @ObservationIgnored private let listener = GlassesQuestionListener()
    @ObservationIgnored private let speaker = GlassesSpeaker()
    @ObservationIgnored private var pipeline: AskPipeline?
    @ObservationIgnored private var pipelineKey = ""

    init(link: GlassesLink) {
        self.link = link
        link.onTrigger = { [weak self] in self?.ask() }
    }

    func ask() {
        guard stage == .idle else { return }
        guard let config = settings.relayConfig, !config.token.isEmpty else {
            board.text = RelayError.missingSetup.userMessage
            return
        }
        let pipeline = pipeline(for: config)
        let mode = settings.mode.askMode(question: silentQuestion)
        Task { _ = await pipeline.run(mode) }
    }

    private func pipeline(for config: RelayConfig) -> AskPipeline {
        let key = "\(config.baseURL.absoluteString)|\(config.token)"
        if let pipeline, key == pipelineKey { return pipeline }
        let new = AskPipeline(
            camera: GlassesCamera(link: link),
            listener: listener,
            claude: RelayClient(config: config),
            speaker: speaker,
            display: PhoneDisplay(board: board),
            onStage: { [weak self] stage in Task { @MainActor in self?.stage = stage } }
        )
        pipeline = new
        pipelineKey = key
        return new
    }
}
