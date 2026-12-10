import GlassesCore
import MWDATCore
import Observation
import SwiftUI
#if DEBUG
import MWDATMockDevice
#endif

@main
struct GlassesClaudeApp: App {
    @State private var model: AppModel

    init() {
        #if DEBUG
        // Meta's CameraAccess creates MockDeviceKit.shared in a stored property, which Swift sets up
        // before init() runs, so before Wearables.configure(). Our test steps connect mock glasses
        // inside Meta's app but not ours (transplant, 2026-12-10); testing whether this order is why.
        _ = MockDeviceKit.shared
        #endif
        let link: GlassesController
        var driver: MetaGlassesDriver?
        do {
            // Configure at launch, test host included, as Meta's CameraAccess does: with the SDK
            // configured later by the test instead, mock glasses never connected (CI runs 8-17),
            // while Meta's sample passed on the same runner (mock-diagnostics, 2026-12-10).
            // The test host gets the same live driver as the real app: Meta's sample watches devices
            // from launch, before any test pairs mock glasses.
            try Wearables.configure()
            let metaDriver = MetaGlassesDriver(wearables: Wearables.shared)
            driver = metaDriver
            link = GlassesController(driver: metaDriver)
        } catch {
            NSLog("[GlassesClaude] Wearables.configure failed: \(error)")
            link = GlassesController(unavailable: "Glasses SDK didn't start (\(error)). Reinstall the app or update Meta AI.")
        }
        _model = State(wrappedValue: AppModel(link: link, driver: driver))
    }

    var body: some Scene {
        WindowGroup {
            ContentView(model: model)
                .onOpenURL { url in
                    // Only Meta AI callbacks go to the SDK (pattern from Meta's samples).
                    guard let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
                          items.contains(where: { $0.name == "metaWearablesAction" }) else { return }
                    Task { await model.driver?.handleUrl(url) }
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
    let link: GlassesController
    /// The Meta SDK adapter, for Meta AI's URL callbacks. Nil when the SDK didn't start.
    let driver: MetaGlassesDriver?
    let board = AnswerBoard()
    var stage: PipelineStage = .idle
    var silentQuestion = AskMode.defaultSilentQuestion

    @ObservationIgnored private let listener = GlassesQuestionListener()
    @ObservationIgnored private let speaker = GlassesSpeaker()
    @ObservationIgnored private var pipeline: AskPipeline?
    @ObservationIgnored private var pipelineKey = ""
    @ObservationIgnored private var asking = false

    init(link: GlassesController, driver: MetaGlassesDriver?) {
        self.link = link
        self.driver = driver
        link.onTrigger = { [weak self] in self?.ask() }
    }

    func ask() {
        // `stage` updates asynchronously, so two quick double taps could both see `.idle`; this
        // flag is set before any await. (The pipeline actor also refuses a second run.)
        guard stage == .idle, !asking else { return }
        guard let config = settings.relayConfig, !config.token.isEmpty else {
            board.text = RelayError.missingSetup.userMessage
            return
        }
        let pipeline = pipeline(for: config)
        let mode = settings.mode.askMode(question: silentQuestion)
        asking = true
        Task {
            _ = await pipeline.run(mode)
            asking = false
        }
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
