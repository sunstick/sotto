import Carbon.HIToolbox
import Foundation

enum DictationMode: String, CaseIterable, Identifiable {
    case clean
    case raw

    var id: String { rawValue }
    var label: String {
        switch self {
        case .clean: return "Clean (LLM)"
        case .raw: return "Raw (Fast)"
        }
    }
}

enum StyleOption: String, CaseIterable, Identifiable {
    case auto
    case `default`
    case chat
    case email
    case code

    var id: String { rawValue }
    var label: String {
        switch self {
        case .auto: return "Auto (by App)"
        case .default: return "Default"
        case .chat: return "Chat"
        case .email: return "Email"
        case .code: return "Code"
        }
    }
}

enum HotkeyChoice: String, CaseIterable, Identifiable {
    case optionSpace
    case controlSpace
    case rightOption
    case fnKey
    case rightCommand

    var id: String { rawValue }

    /// Carbon RegisterEventHotKey combos work with ZERO Accessibility / Input Monitoring permissions.
    var requiresAccessibility: Bool {
        switch self {
        case .optionSpace, .controlSpace:
            return false
        case .rightOption, .fnKey, .rightCommand:
            return true
        }
    }

    var label: String {
        switch self {
        case .optionSpace: return "Option + Space (⌥␣ · No AX)"
        case .controlSpace: return "Control + Space (⌃␣ · No AX)"
        case .rightOption: return "Right Option (⌥)"
        case .fnKey: return "Fn / Globe (🌐)"
        case .rightCommand: return "Right Command (⌘)"
        }
    }

    var shortHint: String {
        switch self {
        case .optionSpace: return "⌥ + Space (+⇧ Command)"
        case .controlSpace: return "⌃ + Space (+⇧ Command)"
        case .rightOption: return "Right ⌥ (+⇧ Command)"
        case .fnKey: return "Fn (+⇧ Command)"
        case .rightCommand: return "Right ⌘ (+⇧ Command)"
        }
    }

    /// Virtual key code used by CGEventTap (single-modifier choices).
    var keyCode: Int64 {
        switch self {
        case .optionSpace, .controlSpace: return Int64(kVK_Space)
        case .rightOption: return 61
        case .fnKey: return 63
        case .rightCommand: return 54
        }
    }

    /// Carbon modifier mask used by RegisterEventHotKey (zero-permission combo choices).
    var carbonModifiers: UInt32 {
        switch self {
        case .optionSpace: return UInt32(optionKey)
        case .controlSpace: return UInt32(controlKey)
        default: return 0
        }
    }
}

enum HUDPhase: Equatable {
    case hidden
    case recording(isCommand: Bool, style: String)
    case finalizing(isCommand: Bool)
    case done(summary: String)
    case error(message: String)
}

struct DictionaryEntry: Decodable, Identifiable, Equatable {
    let term: String
    let note: String
    var id: String { term }
}

struct DictionaryResponse: Decodable {
    let terms: [DictionaryEntry]
}

struct SnippetEntry: Decodable, Identifiable, Equatable {
    let trigger: String
    let expansion: String
    var id: String { trigger }
}

struct SnippetsResponse: Decodable {
    let snippets: [SnippetEntry]
}

// MARK: - sottod API payloads

struct ProcessMem: Decodable {
    let rss_mb: Double?
    let footprint_mb: Double?
}

struct WorkerStatus: Decodable {
    let state: String
    let model: String
    let pid: Int?
    let port: Int?
    let idle_s: Double?
    let memory: ProcessMem
}

struct DaemonInfo: Decodable {
    let pid: Int
    let uptime_s: Double
    let socket: String
    let http_url: String?
    let memory: ProcessMem
}

struct DaemonStatusResponse: Decodable {
    let daemon: DaemonInfo
    let asr: WorkerStatus
    let llm: WorkerStatus
    let combined_footprint_mb: Double
    let dictionary_terms: Int
    let snippets_count: Int?
}

struct HistoryItem: Decodable, Identifiable {
    let id: Int
    let created_at: Double
    let source: String
    let mode: String
    let duration_s: Double?
    let raw_text: String
    let clean_text: String
    let timings_ms: [String: AnyCodableValue]?
}

struct HistoryResponse: Decodable {
    let items: [HistoryItem]
}

enum AnyCodableValue: Decodable {
    case double(Double)
    case int(Int)
    case bool(Bool)
    case string(String)
    case null

    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if let v = try? c.decode(Bool.self) { self = .bool(v) }
        else if let v = try? c.decode(Int.self) { self = .int(v) }
        else if let v = try? c.decode(Double.self) { self = .double(v) }
        else if let v = try? c.decode(String.self) { self = .string(v) }
        else { self = .null }
    }

    var doubleValue: Double? {
        switch self {
        case .double(let d): return d
        case .int(let i): return Double(i)
        default: return nil
        }
    }

    var intValue: Int? {
        switch self {
        case .int(let i): return i
        case .double(let d): return Int(d)
        default: return nil
        }
    }
}
