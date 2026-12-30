import Foundation

/// The native panel and qualification requests must agree about identity, memory
/// and readiness. Never treat an arbitrary successful HTTP response as a server.
enum NativeStatus {
    static func ollamaModels(_ object: [String: Any]) -> [[String: Any]]? {
        guard let entries = object["models"] as? [[String: Any]],
              entries.allSatisfy({ ($0["name"] as? String)?.isEmpty == false }) else { return nil }
        return entries
    }

    static func bytes(_ value: Any?) -> UInt64? {
        guard let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(),
              let size = UInt64(n.stringValue) else { return nil }
        return size
    }

    static func ollamaBytes(_ model: [String: Any]) -> UInt64? {
        if let gpu = bytes(model["size_vram"]), gpu > 0 { return gpu }
        return bytes(model["size"]) ?? bytes(model["size_vram"])
    }

    static func splash(_ object: [String: Any]) -> RuntimeObservation? {
        guard let ready = object["ready"] as? NSNumber, CFGetTypeID(ready) == CFBooleanGetTypeID() else { return nil }
        let name = (object["instance"] as? [String: Any])?["model"] as? String
        let models = name.flatMap { $0.isEmpty ? nil : [$0] } ?? []
        let actual = (object["memory_actual"] as? [String: Any])?["current_bytes"]
        let fallback = (object["memory_governor"] as? [String: Any])?["observed_resident_bytes"]
        return RuntimeObservation(health: ready.boolValue ? .ready : .starting, models: models,
                                  loaded: ready.boolValue ? models : [], memoryBytes: bytes(actual) ?? bytes(fallback))
    }
}
