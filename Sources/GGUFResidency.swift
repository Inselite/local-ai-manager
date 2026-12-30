import Foundation

/// Evidence for reducing a resident estimate. Never use a filename, adjacent
/// offset gap, or active/total expert ratio as the number of streamable bytes.
struct GGUFResidency {
    private enum Kind { case table, experts(UInt64) }
    private struct Span {
        let offset: UInt64
        let size: UInt64
        let kind: Kind?
    }
    private var spans: [Span] = []
    private var eligible: Bool
    private var table: UInt64?
    private var routed: UInt64 = 0
    private var expertCount: UInt64?

    init(tensors: UInt64) {
        // Models outside this bound remain inspectable with the full estimate.
        eligible = tensors > 0 && tensors <= 65_536
        if eligible { spans.reserveCapacity(Int(tensors)) }
    }

    mutating func record(name: String, shape: [UInt64], type: UInt64, offset: UInt64) {
        guard eligible else { return }
        var kind: Kind?
        // Mixed GGUFs can use e.g. Q5_0 here even when general.file_type is Q4_K_M.
        // Use the same block geometry as the size calculation; unknown formats earn no credit.
        if name == "per_layer_token_embd.weight", shape.count == 2, type != 0 {
            kind = .table
        } else if shape.count == 3, name.hasSuffix("_exps.weight") {
            let parts = name.split(separator: ".", omittingEmptySubsequences: false)
            if parts.count == 4, parts[0] == "blk", UInt32(parts[1]) != nil,
               ["ffn_gate_exps", "ffn_gate_up_exps", "ffn_up_exps", "ffn_down_exps"].contains(parts[2]) {
                kind = .experts(shape[2])
            }
        }
        spans.append(Span(offset: offset, size: Self.bytes(shape, type) ?? 0, kind: kind))
    }

    mutating func finish(dataBytes: UInt64, alignment: UInt64) {
        guard eligible else { return }
        spans.sort { $0.offset < $1.offset }
        var end: UInt64 = 0
        for span in spans {
            guard span.offset >= end, span.offset % alignment == 0, span.offset < dataBytes,
                  span.size <= dataBytes - span.offset else { eligible = false; return }
            end = span.offset + max(1, span.size)
            guard span.size > 0 else { continue }
            switch span.kind {
            case .table:
                guard table == nil else { eligible = false; return }
                table = span.size
            case .experts(let count):
                guard expertCount == nil || expertCount == count else { eligible = false; return }
                expertCount = count
                routed += span.size // disjoint and bounded by the file size
            case nil: break
            }
        }
    }

    func apply(to model: inout BenchmarkMetadata) {
        guard eligible else { return }
        // llama.cpp marks this Qwen4 gather table TENSOR_READ_LAZY; other
        // architectures may use similarly named tensors in dense operations.
        if model.family == "qwen4exp" { model.embeddingTableBytes = table }
        if let experts = model.experts, experts > 1, expertCount == UInt64(experts), routed > 0 {
            model.routedExpertBytes = routed
        }
    }

    /// GGML bytes per encoded block, excluding GGUF alignment padding.
    private static func bytes(_ shape: [UInt64], _ type: UInt64) -> UInt64? {
        let block: UInt64, width: UInt64
        switch type {
        case 0: (block, width) = (1, 4)
        case 1, 30: (block, width) = (1, 2)
        case 2, 20: (block, width) = (32, 18) // Q4_0, IQ4_NL
        case 3: (block, width) = (32, 20)
        case 6: (block, width) = (32, 22)
        case 7: (block, width) = (32, 24)
        case 8: (block, width) = (32, 34)
        case 10: (block, width) = (256, 84)
        case 11: (block, width) = (256, 110)
        case 12: (block, width) = (256, 144)
        case 13: (block, width) = (256, 176)
        case 14: (block, width) = (256, 210)
        default: return nil
        }
        guard shape[0] % block == 0 else { return nil }
        var size = shape[0] / block
        for factor in shape.dropFirst() {
            guard size <= UInt64.max / factor else { return nil }
            size *= factor
        }
        return size <= UInt64.max / width ? size * width : nil
    }
}
