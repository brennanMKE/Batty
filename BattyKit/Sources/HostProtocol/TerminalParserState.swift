// TerminalParserState.swift

/// The states of Ghostty's parser (`parse_table.zig`), less what makes no
/// difference to where a sequence begins and ends.
nonisolated enum TerminalParserState: Sendable, Equatable {
    case ground, escape, escapeIntermediate, csi, osc
    case dcsEntry, dcsParameters, dcsIntermediate
    /// A DCS payload, also one Ghostty ignores.
    case dcs
    /// An APC, PM or SOS string.
    case apc

    func after(_ byte: UInt8) -> TerminalParserState {
        switch byte {
        case 0x1B: return .escape
        case 0x18, 0x1A: return .ground
        case 0x90 where !takesHighBytes: return .dcsEntry
        case 0x98, 0x9E, 0x9F: if !takesHighBytes { return .apc }
        case 0x9B where !takesHighBytes: return .csi
        case 0x9D where !takesHighBytes: return .osc
        case 0x80...0x9F where !takesHighBytes: return .ground
        default: break
        }
        switch self {
        case .escape:
            switch byte {
            case 0x20...0x2F: return .escapeIntermediate
            case UInt8(ascii: "["): return .csi
            case UInt8(ascii: "]"): return .osc
            case UInt8(ascii: "P"): return .dcsEntry
            case UInt8(ascii: "X"), UInt8(ascii: "^"), UInt8(ascii: "_"): return .apc
            case 0x30...0x7E: return .ground
            default: return self
            }
        case .escapeIntermediate: return (0x30...0x7E).contains(byte) ? .ground : self
        case .csi: return (0x40...0x7E).contains(byte) ? .ground : self
        case .osc: return byte == 0x07 ? .ground : self
        case .dcsEntry, .dcsParameters:
            switch byte {
            case 0x20...0x2F: return .dcsIntermediate
            case UInt8(ascii: ":"), 0x40...0x7E: return .dcs
            case 0x3C...0x3F: return self == .dcsEntry ? .dcsParameters : .dcs
            case 0x30...0x3B: return .dcsParameters
            default: return self
            }
        case .dcsIntermediate: return (0x30...0x7E).contains(byte) ? .dcs : self
        case .ground, .dcs, .apc: return self
        }
    }

    /// 0x80 and up is payload here; elsewhere 0x80...0x9F are C1 controls.
    private var takesHighBytes: Bool { self == .osc || self == .dcs }

    /// C0 controls such as BEL act here, even in the middle of a sequence.
    var executesControls: Bool {
        switch self {
        case .ground, .escape, .escapeIntermediate, .csi: true
        case .osc, .dcsEntry, .dcsParameters, .dcsIntermediate, .dcs, .apc: false
        }
    }
}
