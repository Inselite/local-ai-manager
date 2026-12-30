import Foundation

/// Architecture describes inference behavior, not a release's advertised size tier.
enum BenchmarkArchitecture: String, Codable, Sendable {
    case dense, moe, hybrid, hybridMoE, looped, unknown
}

enum BenchmarkVariant: String, Codable, Sendable {
    case uncensored, abliterated, heretic, apostate, modified, unspecified

    var preferred: Bool {
        switch self {
        case .uncensored, .abliterated, .heretic, .apostate: return true
        case .modified, .unspecified: return false
        }
    }
}

struct BenchmarkMetadata: Codable, Equatable, Sendable {
    let family: String
    let architecture: BenchmarkArchitecture
    let variant: BenchmarkVariant
    let quantization: String
    let weightBytes: UInt64
    var contextLimit: Int?
    var experts: Int?
    var activeExperts: Int?
    var loops: Int?
    var layers: Int?
    var kvHeads: Int?
    var headDimension: Int?
    var attentionLayers: Int?
    var repeatedAttentionLayers: Int?
    // Only independently sized GGUF tensors. Missing information never grants a discount.
    var embeddingTableBytes: UInt64?
    var routedExpertBytes: UInt64?
    var hasNextTokenHead: Bool?

    func selectingLoops(_ value: Int?) throws -> Self {
        guard let value else { return self }
        guard family == "dory2", architecture == .looped, (1...4).contains(value) else {
            throw RuntimeError("Only Dory2 supports 1–4 inference loops.")
        }
        var selected = self
        selected.loops = value
        return selected
    }
}

struct BenchmarkMemory: Codable, Equatable, Sendable {
    let estimatedBytes: UInt64
    let assumptions: [String]
    var kvBytes: UInt64?
}

/// Only the scorer receives output. Neither prompts nor model text belong in history.
struct BenchmarkReply: Sendable {
    let text: String
    let promptTokens: Int?
    let generatedTokens: Int?
    let firstTokenMS: Double
    let elapsedMS: Double
    let finishReason: String
    var serverLoadMS: Double? = nil
    var serverPrefillMS: Double? = nil
    var serverDecodeMS: Double? = nil
    var cachedPromptTokens: Int?
    var finalChannelOnly = false
}

struct BenchmarkRequest: Sendable {
    let engine: RuntimeID
    let port: Int
    let model: String
    let prompt: String
    let context: Int
    let maxTokens: Int
    var cacheSalt: String?
    var chatEffort: BenchmarkSuite.Thinking?
}
