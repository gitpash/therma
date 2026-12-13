import Foundation

/// What the fan hardware of this Mac allows. Probed once at helper startup (and re-probed while not controllable).
public enum FanCapability: Equatable, Sendable {
    case controllable
    case fanless
    case unsupported(String)

    public var wireName: String {
        switch self {
        case .controllable: return "controllable"
        case .fanless: return "fanless"
        case .unsupported: return "unsupported"
        }
    }

    public var reason: String? {
        if case .unsupported(let r) = self { return r }
        return nil
    }

    public init?(wireName: String, reason: String?) {
        switch wireName {
        case "controllable": self = .controllable
        case "fanless": self = .fanless
        case "unsupported": self = .unsupported(reason ?? "unknown")
        default: return nil
        }
    }

    public var humanDescription: String {
        switch self {
        case .controllable: return "Fans are controllable"
        case .fanless: return "No controllable fans"
        case .unsupported(let r): return "Fan control unsupported: \(r)"
        }
    }
}

public struct FanCapabilityReport: Equatable, Sendable {
    public var capability: FanCapability
    /// Informational facts (e.g. "Ftst present; not used").
    public var notes: [String]
}

/// Read-only probe of the SMC fan keys. Never writes.
public enum FanCapabilityProbe {
    public static func probe(_ writer: SMCWriter) -> FanCapabilityReport {
        let hw = GuardedSMCWriter(writer)
        var notes: [String] = []

        // Ftst: detected and reported only. Therma does not write it (unverified on current firmware).
        if let info = writer.keyInfo("Ftst") {
            notes.append("Ftst present (\(info.type.trimmingCharacters(in: .whitespaces))/\(info.size)); not used by Therma")
        } else if (try? writer.readNumber("Ftst")) != nil {
            notes.append("Ftst present; not used by Therma")
        }

        let n: Int
        do { n = try hw.rawFanCount() } catch {
            return .init(capability: .unsupported("FNum unreadable"), notes: notes)
        }
        if n == 0 { return .init(capability: .fanless, notes: notes) }

        for i in 0..<n {
            for (key, type, size) in [("F\(i)Md", "ui8 ", 1), ("F\(i)Tg", "flt ", 4)] {
                if let info = writer.keyInfo(key) {
                    guard info.type == type, info.size == size else {
                        return .init(
                            capability: .unsupported("\(key) is \(info.type.trimmingCharacters(in: .whitespaces))/\(info.size), expected \(type.trimmingCharacters(in: .whitespaces))/\(size)"),
                            notes: notes)
                    }
                } else if (try? writer.readNumber(key)) == nil {
                    return .init(capability: .unsupported("\(key) unreadable"), notes: notes)
                }
            }
            do { _ = try hw.limits(fan: i) } catch {
                return .init(capability: .unsupported("F\(i)Mn/F\(i)Mx invalid (need 0 < Mn <= Mx)"), notes: notes)
            }
        }
        return .init(capability: .controllable, notes: notes)
    }
}
