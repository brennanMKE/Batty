// OutputModeTracker.swift

import Foundation

/// Watches a Terminal Session's output for the state a raw replay of the ring
/// can lose (#0696 Phase 3): DEC private modes, whether the alternate screen
/// is up and where it was entered, and the last OSC 0/2 title and OSC 7 cwd.
/// A byte scanner, not a VT emulator; sequences split across reads are
/// handled.
public nonisolated struct OutputModeTracker: Sendable, Codable, Equatable {
    /// Modes re-asserted after a replay. Not 2026 (synchronized output: left
    /// on it would hold the screen) and not the alternate screen (entering it
    /// again would clear it).
    public static let trackedModes: Set<Int> = [1, 25, 1000, 1002, 1003, 1004, 1005, 1006, 1015, 2004]
    static let alternateScreenModes: Set<Int> = [47, 1047, 1049]
    private static let maxParameters = 64
    private static let maxOSC = 4096

    private enum State: String, Sendable, Codable {
        case ground
        case escape
        case csi
        case osc
        case oscEscape
    }

    private var state: State = .ground
    private var parameters: [UInt8] = []
    private var intermediate = false
    private var osc: [UInt8] = []
    private var sequenceStart: UInt64 = 0

    /// Bytes seen so far; the same count as the ring's `totalWritten`.
    public private(set) var position: UInt64 = 0
    /// Last set (true) or reset (false) of each tracked mode seen.
    public private(set) var modes: [Int: Bool] = [:]
    public private(set) var alternateScreenActive = false
    /// Where the escape sequence that entered the alternate screen began.
    public private(set) var alternateScreenEnteredAt: UInt64?
    public private(set) var title: String?
    public private(set) var workingDirectory: String?

    public init() {}

    public mutating func feed(_ data: Data) {
        for byte in data {
            step(byte)
            position += 1
        }
    }

    private mutating func step(_ byte: UInt8) {
        switch state {
        case .ground:
            if byte == 0x1B {
                state = .escape
                sequenceStart = position
            }
        case .escape:
            switch byte {
            case UInt8(ascii: "["):
                state = .csi
                parameters.removeAll(keepingCapacity: true)
                intermediate = false
            case UInt8(ascii: "]"):
                state = .osc
                osc.removeAll(keepingCapacity: true)
            case UInt8(ascii: "c"):
                modes.removeAll()
                alternateScreenActive = false
                alternateScreenEnteredAt = nil
                state = .ground
            case 0x1B:
                sequenceStart = position
            default:
                state = .ground
            }
        case .csi:
            switch byte {
            case 0x30...0x3F:
                if parameters.count < Self.maxParameters { parameters.append(byte) }
            case 0x20...0x2F:
                intermediate = true
            case 0x40...0x7E:
                dispatchCSI(final: byte)
                state = .ground
            case 0x1B:
                state = .escape
                sequenceStart = position
            case 0x18, 0x1A:
                state = .ground
            default:
                break
            }
        case .osc:
            switch byte {
            case 0x07:
                dispatchOSC()
                state = .ground
            case 0x1B:
                state = .oscEscape
            case 0x18, 0x1A:
                state = .ground
            default:
                if osc.count < Self.maxOSC { osc.append(byte) }
            }
        case .oscEscape:
            if byte == UInt8(ascii: "\\") {
                dispatchOSC()
                state = .ground
            } else {
                // An escape that isn't ST starts a new sequence.
                state = .escape
                sequenceStart = position - 1
                step(byte)
            }
        }
    }

    private mutating func dispatchCSI(final: UInt8) {
        guard !intermediate, final == UInt8(ascii: "h") || final == UInt8(ascii: "l"), parameters.first == UInt8(ascii: "?") else { return }
        let on = final == UInt8(ascii: "h")
        let text = String(decoding: parameters.dropFirst(), as: UTF8.self)
        for part in text.split(separator: ";") {
            guard let mode = Int(part) else { continue }
            if Self.alternateScreenModes.contains(mode) {
                if on, !alternateScreenActive {
                    alternateScreenActive = true
                    alternateScreenEnteredAt = sequenceStart
                } else if !on {
                    alternateScreenActive = false
                    alternateScreenEnteredAt = nil
                }
            } else if Self.trackedModes.contains(mode) {
                modes[mode] = on
            }
        }
    }

    private mutating func dispatchOSC() {
        let text = String(decoding: osc, as: UTF8.self)
        guard let separator = text.firstIndex(of: ";") else { return }
        let value = String(text[text.index(after: separator)...])
        switch text[..<separator] {
        case "0", "2":
            title = value
        case "7":
            if let url = URL(string: value), url.isFileURL {
                workingDirectory = url.path
            } else if value.hasPrefix("/") {
                workingDirectory = value
            }
        default:
            break
        }
    }

    /// What to send on attach instead of the raw ring. `ring` holds the
    /// newest bytes, ending at `position`. With the alternate screen up,
    /// only the bytes since it was entered; otherwise the ring, cut after its
    /// first newline when older output was dropped (so it doesn't start
    /// mid-sequence). Then the tracked modes are re-asserted, because their
    /// last set or reset may have fallen out of the ring.
    public func replay(of ring: Data) -> Data {
        let ringStart = position - UInt64(ring.count)
        var body: Data
        if alternateScreenActive {
            if let entered = alternateScreenEnteredAt, entered >= ringStart {
                body = ring.subdata(in: Int(entered - ringStart)..<ring.count)
            } else {
                body = Data("\u{1B}[?1049h".utf8) + Self.trimmed(ring)
            }
        } else {
            body = ringStart > 0 ? Self.trimmed(ring) : ring
        }
        for (mode, on) in modes.sorted(by: { $0.key < $1.key }) {
            body.append(contentsOf: Array("\u{1B}[?\(mode)\(on ? "h" : "l")".utf8))
        }
        return body
    }

    /// A line rarely runs past this; with no newline in it, the ring is
    /// sent whole rather than dropped.
    static let trimSearchLimit = 64 * 1024

    static func trimmed(_ ring: Data) -> Data {
        guard let newline = ring.prefix(trimSearchLimit).firstIndex(of: 0x0A) else { return ring }
        return ring.subdata(in: ring.index(after: newline)..<ring.endIndex)
    }
}
