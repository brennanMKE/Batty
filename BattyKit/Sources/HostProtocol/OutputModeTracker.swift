// OutputModeTracker.swift

import Foundation

/// Watches a Terminal Session's output for the state a raw replay of the ring
/// can lose (#0696 Phase 3): DEC private modes, the kitty keyboard flags and
/// modifyOtherKeys, whether the alternate screen is up and where it was
/// entered, and the last OSC 0/2 title and OSC 7 cwd.
/// A byte scanner, not a VT emulator; sequences split across reads are
/// handled.
public nonisolated struct OutputModeTracker: Sendable, Codable, Equatable {
    /// Modes re-asserted after a replay. Not 2026 (synchronized output: left
    /// on it would hold the screen) and not the alternate screen (entering it
    /// again would clear it).
    public static let trackedModes: Set<Int> = [1, 7, 9, 25, applicationKeypad, 1000, 1002, 1003, 1004, 1005, 1006, 1007, 1015, 1016, 2004, 2031]
    /// DECNKM, which `ESC =` and `ESC >` also set and reset.
    private static let applicationKeypad = 66
    static let alternateScreenModes: Set<Int> = [47, 1047, 1049]
    /// Which mouse events are reported, and in which format. Within each
    /// group the last mode set or reset decides, whatever the others say.
    private static let mouseEventModes: Set<Int> = [9, 1000, 1002, 1003]
    private static let mouseFormatModes: Set<Int> = [1005, 1006, 1015, 1016]
    private static let maxParameters = 64
    private static let maxOSC = 4096

    /// The kitty keyboard flags of one screen: the flags without a push, then
    /// each push. The last entry is in force.
    public struct KittyFlags: Sendable, Codable, Equatable {
        /// What a terminal keeps, the first entry included; a push past it
        /// drops the oldest.
        static let limit = 8
        private static let allFlags = 0x1F

        public private(set) var entries: [Int] = [0]

        init() {}

        /// Repairs a list no terminal could have, which comes only from a
        /// damaged file.
        public init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            let stored = try container.decode([Int].self, forKey: .entries)
            entries = stored.isEmpty ? [0] : stored.suffix(Self.limit).map { $0 & Self.allFlags }
        }

        mutating func push(_ flags: Int) {
            guard flags <= Self.allFlags else { return }
            entries.append(flags)
            if entries.count > Self.limit { entries.removeFirst() }
        }

        mutating func pop(_ count: Int) {
            entries = count < entries.count ? entries.dropLast(count) : [0]
        }

        mutating func set(_ flags: Int, mode: Int) {
            guard flags <= Self.allFlags else { return }
            let last = entries.count - 1
            switch mode {
            case 1: entries[last] = flags
            case 2: entries[last] |= flags
            case 3: entries[last] &= ~flags
            default: break
            }
        }

        /// Puts a screen in any state into this one.
        var sequence: String {
            "\u{1B}[<\(Self.limit)u"
                + (entries[0] == 0 ? "" : "\u{1B}[=\(entries[0]);1u")
                + entries.dropFirst().map { "\u{1B}[>\($0)u" }.joined()
        }
    }

    /// Never add a case: an older helper resuming this state couldn't read it.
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
    /// The mode set or reset last in each mouse group; nil when none was, or
    /// when an older helper didn't keep it.
    public private(set) var lastMouseEventMode: Int?
    public private(set) var lastMouseFormatMode: Int?
    public private(set) var alternateScreenActive = false
    /// Where the escape sequence that entered the alternate screen began.
    public private(set) var alternateScreenEnteredAt: UInt64?
    public private(set) var mainKitty = KittyFlags()
    public private(set) var alternateKitty = KittyFlags()
    /// A kitty keyboard sequence was seen, so a replay sets the flags.
    public private(set) var usesKitty = false
    /// xterm's modifyOtherKeys level; nil when never set.
    public private(set) var modifyOtherKeys: Int?
    /// The position just after the last sequence that changed the modes, the
    /// screen or the keyboard flags. Mode 25 doesn't count: programs switch
    /// the cursor on every redraw.
    public private(set) var changedAt: UInt64 = 0
    public private(set) var title: String?
    public private(set) var workingDirectory: String?

    public init() {}

    private enum CodingKeys: String, CodingKey {
        case state, parameters, intermediate, osc, sequenceStart, position, modes, alternateScreenActive, alternateScreenEnteredAt
        case mainKitty, alternateKitty, usesKitty, modifyOtherKeys, changedAt, title, workingDirectory
        case lastMouseEventMode, lastMouseFormatMode
    }

    /// The helper hands its trackers to the next one in `HostHandoffState`,
    /// where a missing key would cost the user's Sessions: a field added
    /// after the first version is read with `decodeIfPresent`.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        state = try container.decode(State.self, forKey: .state)
        parameters = try container.decode([UInt8].self, forKey: .parameters)
        intermediate = try container.decode(Bool.self, forKey: .intermediate)
        osc = try container.decode([UInt8].self, forKey: .osc)
        sequenceStart = try container.decode(UInt64.self, forKey: .sequenceStart)
        position = try container.decode(UInt64.self, forKey: .position)
        modes = try container.decode([Int: Bool].self, forKey: .modes)
        alternateScreenActive = try container.decode(Bool.self, forKey: .alternateScreenActive)
        alternateScreenEnteredAt = try container.decodeIfPresent(UInt64.self, forKey: .alternateScreenEnteredAt)
        mainKitty = try container.decodeIfPresent(KittyFlags.self, forKey: .mainKitty) ?? KittyFlags()
        alternateKitty = try container.decodeIfPresent(KittyFlags.self, forKey: .alternateKitty) ?? KittyFlags()
        usesKitty = try container.decodeIfPresent(Bool.self, forKey: .usesKitty) ?? false
        modifyOtherKeys = try container.decodeIfPresent(Int.self, forKey: .modifyOtherKeys)
        changedAt = try container.decodeIfPresent(UInt64.self, forKey: .changedAt) ?? 0
        lastMouseEventMode = try container.decodeIfPresent(Int.self, forKey: .lastMouseEventMode)
        lastMouseFormatMode = try container.decodeIfPresent(Int.self, forKey: .lastMouseFormatMode)
        title = try container.decodeIfPresent(String.self, forKey: .title)
        workingDirectory = try container.decodeIfPresent(String.self, forKey: .workingDirectory)
    }

    public mutating func feed(_ data: Data) {
        data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            guard let base = bytes.baseAddress else { return }
            var index = 0
            while index < bytes.count {
                if state == .ground {
                    let rest = bytes.count - index
                    let next = memchr(base + index, 0x1B, rest).map { UnsafeRawPointer($0) - (base + index) } ?? rest
                    index += next
                    position += UInt64(next)
                    guard index < bytes.count else { return }
                }
                step(bytes[index])
                position += 1
                index += 1
            }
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
                noteChange()
                modes.removeAll()
                lastMouseEventMode = nil
                lastMouseFormatMode = nil
                mainKitty = KittyFlags()
                alternateKitty = KittyFlags()
                usesKitty = false
                modifyOtherKeys = nil
                alternateScreenActive = false
                alternateScreenEnteredAt = nil
                state = .ground
            case UInt8(ascii: "="), UInt8(ascii: ">"):
                setMode(Self.applicationKeypad, byte == UInt8(ascii: "="))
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
        guard !intermediate else { return }
        if final == UInt8(ascii: "u") { return dispatchKitty() }
        if final == UInt8(ascii: "m") { return dispatchModifyOtherKeys() }
        guard final == UInt8(ascii: "h") || final == UInt8(ascii: "l"), parameters.first == UInt8(ascii: "?") else { return }
        let on = final == UInt8(ascii: "h")
        let text = String(decoding: parameters.dropFirst(), as: UTF8.self)
        for part in text.split(separator: ";") {
            guard let mode = Int(part) else { continue }
            if Self.alternateScreenModes.contains(mode) {
                if on, !alternateScreenActive {
                    noteChange()
                    alternateScreenActive = true
                    alternateScreenEnteredAt = sequenceStart
                } else if !on, alternateScreenActive {
                    noteChange()
                    alternateScreenActive = false
                    alternateScreenEnteredAt = nil
                }
            } else if Self.trackedModes.contains(mode) {
                setMode(mode, on)
            }
        }
    }

    /// `CSI > f u` pushes, `CSI < n u` pops, `CSI = f ; m u` changes the
    /// flags in force. `CSI u` and `CSI ? u` change nothing.
    private mutating func dispatchKitty() {
        guard let kind = parameters.first, [UInt8(ascii: ">"), UInt8(ascii: "<"), UInt8(ascii: "=")].contains(kind) else { return }
        let values = parameters.dropFirst().split(separator: UInt8(ascii: ";"), omittingEmptySubsequences: false).map { Int(String(decoding: $0, as: UTF8.self)) }
        let first = values.first ?? nil
        let second = values.count > 1 ? values[1] : nil
        usesKitty = true
        var flags = alternateScreenActive ? alternateKitty : mainKitty
        switch kind {
        case UInt8(ascii: ">"): flags.push(first ?? 0)
        case UInt8(ascii: "<"): flags.pop(max(1, first ?? 1))
        default: flags.set(first ?? 0, mode: second ?? 1)
        }
        if flags != (alternateScreenActive ? alternateKitty : mainKitty) { noteChange() }
        if alternateScreenActive { alternateKitty = flags } else { mainKitty = flags }
    }

    /// `CSI > 4 ; n m`, or `CSI > 4 m` for off.
    private mutating func dispatchModifyOtherKeys() {
        guard parameters.first == UInt8(ascii: ">") else { return }
        let values = parameters.dropFirst().split(separator: UInt8(ascii: ";"), omittingEmptySubsequences: false).map { Int(String(decoding: $0, as: UTF8.self)) }
        guard values.first == 4 else { return }
        let level = values.count > 1 ? values[1] ?? 0 : 0
        if modifyOtherKeys != level { noteChange() }
        modifyOtherKeys = level
    }

    private mutating func setMode(_ mode: Int, _ on: Bool) {
        if mode != 25, modes[mode] != on { noteChange() }
        modes[mode] = on
        if Self.mouseEventModes.contains(mode), lastMouseEventMode != mode {
            noteChange()
            lastMouseEventMode = mode
        } else if Self.mouseFormatModes.contains(mode), lastMouseFormatMode != mode {
            noteChange()
            lastMouseFormatMode = mode
        }
    }

    /// Called while the sequence's last byte is read, so `position` is that byte's.
    private mutating func noteChange() {
        changedAt = position + 1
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
    /// newest bytes, ending at `position`. When older output was dropped, it
    /// is cut after the string payload or line it starts in (so it doesn't
    /// start mid-sequence; see `ReplayBoundary`). With the alternate screen
    /// up, the main screen's output goes first, for when the program ends;
    /// if the ring starts after the switch, that output is gone and the
    /// replay switches first. Then the tracked modes are re-asserted, because
    /// their last set or reset may have fallen out of the ring. They go before
    /// a sequence or character the ring ends inside, which the live output that
    /// follows finishes. Clipboard sequences are left out (`ReplayBoundary`).
    public func replay(of ring: Data) -> Data {
        ReplayBoundary.withoutClipboard(screens(of: ring))
    }

    private func screens(of ring: Data) -> Data {
        let start = position - UInt64(ring.count)
        let cut = { (front: Data) in start > 0 ? Self.trimmed(front) : front }
        guard alternateScreenActive else { return asserted(cut(ring)) }
        guard let entered = alternateScreenEnteredAt, entered >= start else {
            return withAlternateScreen(cut(ring), after: Data(), entering: true)
        }
        let entry = Int(entered - start)
        return withAlternateScreen(Data(ring.dropFirst(entry)), after: cut(Data(ring.prefix(entry))), entering: false)
    }

    /// The main screen's output, its kitty keyboard flags, then the alternate
    /// screen's output with the assertion. Each screen has its own flags, so
    /// the main screen's go before the switch, which is `alternate`'s first
    /// sequence unless `entering`.
    private func withAlternateScreen(_ alternate: Data, after main: Data, entering: Bool) -> Data {
        var output = main
        if usesKitty { output.append(Data(mainKitty.sequence.utf8)) }
        if entering { output.append(Data("\u{1B}[?1049h".utf8)) }
        output.append(asserted(alternate))
        return output
    }

    /// `output` with the assertion at its end, but before a sequence or
    /// character it doesn't finish.
    private func asserted(_ output: Data) -> Data {
        let unfinished = ReplayBoundary.unfinishedCount(output)
        return Data(output.dropLast(unfinished)) + Data(assertion.utf8) + output.suffix(unfinished)
    }

    /// The tracked modes, and the flags of the screen that is up. Setting or
    /// resetting a mouse mode overrides the others of its group, so each
    /// group's last one goes last. Resets go first for a group whose last mode
    /// isn't known.
    private var assertion: String {
        let last = [lastMouseEventMode, lastMouseFormatMode].compactMap { $0 }
        let others = modes.keys.filter { !last.contains($0) }.sorted()
        var text = ""
        for mode in others.filter({ modes[$0] == false }) + others.filter({ modes[$0] == true }) + last {
            guard let on = modes[mode] else { continue }
            text += "\u{1B}[?\(mode)\(on ? "h" : "l")"
        }
        if let modifyOtherKeys { text += "\u{1B}[>4;\(modifyOtherKeys)m" }
        if usesKitty { text += (alternateScreenActive ? alternateKitty : mainKitty).sequence }
        return text
    }

    /// Counts on from `position`, output in between being lost: whatever
    /// sequence it was in is over, and the modes stay.
    public mutating func skip(to position: UInt64) {
        self.position = position
        state = .ground
    }

    /// Feeds `reply`, output that starts at `start`, and returns what gives a
    /// new, empty terminal both that output and the modes. The modes are
    /// those at `position`; `reply` ends at or after it, and its part before
    /// it only needs drawing. As in `replay(of:)`, a sequence or character
    /// that `reply` ends inside stays whole. Unlike it, this keeps all of `reply`.
    public mutating func restore(over reply: Data, from start: UInt64) -> Data {
        // Known up to `start`, but inside a sequence: the terminal gets only the
        // end of that, so the modes go behind it.
        if position < start || (position == start && state == .ground) {
            let restored = opening
            if position < start { skip(to: start) }
            feed(reply)
            return restored + reply
        }
        feed(Data(reply.dropFirst(Int(position - start))))
        guard alternateScreenActive else { return asserted(reply) }
        let entry = Int(clamping: max(alternateScreenEnteredAt ?? 0, start) - start)
        return withAlternateScreen(Data(reply.dropFirst(entry)), after: Data(reply.prefix(entry)), entering: (alternateScreenEnteredAt ?? 0) < start)
    }

    /// What puts a terminal that shows an empty main screen into these modes.
    public var opening: Data {
        var text = ""
        if alternateScreenActive {
            if usesKitty { text += mainKitty.sequence }
            text += "\u{1B}[?1049h"
        }
        return Data((text + assertion).utf8)
    }

    /// The modes a server follows and names when its reply starts later than
    /// the terminal's first byte (Belfry's `TerminalModes`). It names those
    /// that are on, so any other one of these is off.
    static let serverModes: Set<Int> = [1, 9, applicationKeypad, 1000, 1002, 1003, 1004, 1005, 1006, 1015, 1016, 2004]
    /// Of the other tracked modes, those a new terminal has on.
    private static let modesOnAtFirst: Set<Int> = [7, 25, 1007]

    /// The modes at `position`, from the escape sequences `named` by a server.
    /// Only modes are taken from them, and nothing of the text itself is ever
    /// given to a terminal. `known` tells the modes that a server doesn't
    /// follow. A program that has left the alternate screen since took them
    /// with it: else a shell has no cursor, or gets color scheme reports as text.
    public init(named: String, at position: UInt64, known: OutputModeTracker?) {
        var read = OutputModeTracker()
        read.feed(Data(named.utf8))
        modes = read.modes
        for mode in Self.serverModes where modes[mode] == nil { modes[mode] = false }
        let hasLeft = known?.alternateScreenActive == true && !read.alternateScreenActive
        for (mode, on) in known?.modes ?? [:] where !Self.serverModes.contains(mode) && modes[mode] == nil {
            modes[mode] = hasLeft ? Self.modesOnAtFirst.contains(mode) : on
        }
        lastMouseEventMode = read.lastMouseEventMode
        lastMouseFormatMode = read.lastMouseFormatMode
        alternateScreenActive = read.alternateScreenActive
        mainKitty = read.mainKitty
        alternateKitty = read.alternateKitty
        usesKitty = true
        modifyOtherKeys = read.modifyOtherKeys ?? 0
        title = known?.title
        workingDirectory = known?.workingDirectory
        self.position = position
        changedAt = position
    }

    /// `known`, and what a server names besides. The rest stays as it is known,
    /// for a server that may not know of everything that is on.
    public init(adding named: String, at position: UInt64, to known: OutputModeTracker) {
        let read = OutputModeTracker(named: named, at: position, known: nil)
        self = known
        skip(to: position)
        changedAt = position
        for (mode, on) in read.modes where on { modes[mode] = true }
        lastMouseEventMode = read.lastMouseEventMode ?? lastMouseEventMode
        lastMouseFormatMode = read.lastMouseFormatMode ?? lastMouseFormatMode
        if read.alternateScreenActive, !alternateScreenActive {
            alternateScreenActive = true
            alternateScreenEnteredAt = nil
        }
        if read.mainKitty != KittyFlags() { mainKitty = read.mainKitty }
        if read.alternateKitty != KittyFlags() { alternateKitty = read.alternateKitty }
        usesKitty = usesKitty || mainKitty != KittyFlags() || alternateKitty != KittyFlags()
        if let level = read.modifyOtherKeys, level != 0 { modifyOtherKeys = level }
    }

    /// What takes a terminal in the modes `old` into these, output in between
    /// being lost; `clearing` moves the visible lines away. Lines of the main
    /// screen stay in its history, so the alternate screen is left before
    /// that. A program that has it still, or again, keeps the main screen behind it.
    public func opening(after old: OutputModeTracker?, clearing: Data) -> Data {
        let (enter, leave) = ("\u{1B}[?47h", "\u{1B}[?47l")
        // CAN: the output may have stopped inside a sequence.
        var text = "\u{18}"
        if alternateScreenActive, let old, old.alternateScreenActive {
            if old.mainKitty != mainKitty { text += leave + mainKitty.sequence + enter }
            return Data(text.utf8) + clearing + Data(assertion.utf8)
        }
        // Size reports (2048) aren't tracked; they would be typed into the shell.
        if old?.alternateScreenActive ?? true { text += "\u{1B}[?1049l\u{1B}[?2048l" }
        if !alternateScreenActive, old.map({ $0.alternateKitty != alternateKitty }) ?? true { text += enter + alternateKitty.sequence + leave }
        return Data(text.utf8) + clearing + opening
    }

    /// The modes for a file, nil while none was ever set.
    public var savedModes: SavedTerminalModes? {
        guard changedAt > 0 else { return nil }
        return SavedTerminalModes(
            modes: modes.filter { $0.key != 25 }, lastMouseEventMode: lastMouseEventMode, lastMouseFormatMode: lastMouseFormatMode, alternateScreen: alternateScreenActive, alternateScreenEnteredAt: alternateScreenEnteredAt,
            mainKitty: mainKitty, alternateKitty: alternateKitty, usesKitty: usesKitty, modifyOtherKeys: modifyOtherKeys, offset: changedAt)
    }

    public init(_ saved: SavedTerminalModes) {
        modes = saved.modes.filter { Self.trackedModes.contains($0.key) }
        lastMouseEventMode = saved.lastMouseEventMode.flatMap { Self.mouseEventModes.contains($0) ? $0 : nil }
        lastMouseFormatMode = saved.lastMouseFormatMode.flatMap { Self.mouseFormatModes.contains($0) ? $0 : nil }
        alternateScreenActive = saved.alternateScreen
        alternateScreenEnteredAt = saved.alternateScreen ? saved.alternateScreenEnteredAt : nil
        mainKitty = saved.mainKitty
        alternateKitty = saved.alternateKitty
        usesKitty = saved.usesKitty
        modifyOtherKeys = saved.modifyOtherKeys
        position = saved.offset
        changedAt = saved.offset
    }

    /// The ring without the partial payload or line at its front; whole when
    /// neither ends within reach.
    static func trimmed(_ ring: Data) -> Data {
        ReplayBoundary.trimmed(ring, newlineFallback: true)
    }
}

/// A terminal's modes for a file: no output, title or folder. It changes only
/// when a program really changes a mode, so saving it on change is cheap.
public nonisolated struct SavedTerminalModes: Codable, Sendable, Equatable {
    var modes: [Int: Bool]
    var lastMouseEventMode: Int?
    var lastMouseFormatMode: Int?
    var alternateScreen: Bool
    var alternateScreenEnteredAt: UInt64?
    var mainKitty: OutputModeTracker.KittyFlags
    var alternateKitty: OutputModeTracker.KittyFlags
    var usesKitty: Bool
    var modifyOtherKeys: Int?
    /// The terminal's output offset just after the last change.
    public private(set) var offset: UInt64

    init(modes: [Int: Bool], lastMouseEventMode: Int?, lastMouseFormatMode: Int?, alternateScreen: Bool, alternateScreenEnteredAt: UInt64?, mainKitty: OutputModeTracker.KittyFlags, alternateKitty: OutputModeTracker.KittyFlags, usesKitty: Bool, modifyOtherKeys: Int?, offset: UInt64) {
        self.modes = modes
        self.lastMouseEventMode = lastMouseEventMode
        self.lastMouseFormatMode = lastMouseFormatMode
        self.alternateScreen = alternateScreen
        self.alternateScreenEnteredAt = alternateScreenEnteredAt
        self.mainKitty = mainKitty
        self.alternateKitty = alternateKitty
        self.usesKitty = usesKitty
        self.modifyOtherKeys = modifyOtherKeys
        self.offset = offset
    }
}
