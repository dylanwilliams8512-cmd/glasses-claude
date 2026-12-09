import Foundation

// Rough per-question cost, so the app can show running spend.
// Prices are Anthropic first-party rates in USD per million tokens (skill table cached 2026-11-03).
// Check https://platform.claude.com pricing before trusting them for budgeting.

public enum CostEstimator {
    public struct Price: Sendable, Equatable {
        public let inputPerMillion: Double
        public let outputPerMillion: Double
    }

    public static let prices: [String: Price] = [
        "claude-opus-5-5": Price(inputPerMillion: 4.00, outputPerMillion: 20.00),
        "claude-sonnet-5-5": Price(inputPerMillion: 2.00, outputPerMillion: 10.00),
        "claude-haiku-5-5": Price(inputPerMillion: 0.10, outputPerMillion: 0.50),
    ]

    /// Dollars for one request, or nil for a model not in the table.
    public static func cost(model: String, inputTokens: Int, outputTokens: Int) -> Double? {
        guard let price = prices[model] else { return nil }
        return Double(inputTokens) / 1_000_000 * price.inputPerMillion
            + Double(outputTokens) / 1_000_000 * price.outputPerMillion
    }

    /// Approximate image tokens: about width * height / 750, after the image is scaled so its
    /// long side is at most 1568 px (the app downsizes before sending).
    public static func imageTokens(width: Int, height: Int) -> Int {
        guard width > 0, height > 0 else { return 0 }
        let longSide = Double(max(width, height))
        let scale = min(1.0, 1568.0 / longSide)
        let w = Double(width) * scale
        let h = Double(height) * scale
        return Int((w * h / 750).rounded(.up))
    }
}
