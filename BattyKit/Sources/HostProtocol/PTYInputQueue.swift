// PTYInputQueue.swift

import Foundation

/// Finds bracketed-paste markers (`ESC[200~`, `ESC[201~`) in a byte stream,
/// also when a marker is split across chunks.
public nonisolated struct BracketedPasteScanner: Codable, Equatable, Sendable {
    public static let start = Data("\u{1B}[200~".utf8)
    public static let end = Data("\u{1B}[201~".utf8)
    private static let common: [UInt8] = Array("\u{1B}[20".utf8)

    public private(set) var isInside = false
    /// How many bytes of a marker the stream ends with, 0...5.
    public private(set) var matched = 0
    private var matchesStart = false

    public init() {}

    /// Reads from `index` until a marker completes. Returns the index after
    /// it, or nil when the bytes ran out first.
    public mutating func scan(_ bytes: UnsafeRawBufferPointer, from index: Int) -> Int? {
        var index = index
        while index < bytes.count {
            if matched == 0 {
                guard let found = memchr(bytes.baseAddress! + index, 0x1B, bytes.count - index) else { return nil }
                index = UnsafeRawPointer(found) - bytes.baseAddress!
            }
            let completed = step(bytes[index])
            index += 1
            if completed { return index }
        }
        return nil
    }

    /// Whether the stream ends inside a paste, or inside one of its markers.
    public var isOpen: Bool { !closing.isEmpty }

    public mutating func feed(_ data: Data) {
        data.withUnsafeBytes { feed($0) }
    }

    mutating func feed(_ bytes: UnsafeRawBufferPointer) {
        var index = 0
        while let next = scan(bytes, from: index) { index = next }
    }

    /// Returns true when `byte` completes a marker.
    mutating func step(_ byte: UInt8) -> Bool {
        switch matched {
        case 0..<4 where byte == Self.common[matched]:
            matched += 1
        case 4 where byte == 0x30 || byte == 0x31:
            matchesStart = byte == 0x30
            matched = 5
        case 5 where byte == 0x7E:
            isInside = matchesStart
            matched = 0
            return true
        default:
            matched = byte == 0x1B ? 1 : 0
        }
        return false
    }

    /// What to send so that no paste, and no marker, is left open. Outside a
    /// paste, `ESC` and `ESC[` can be keys, so only a longer beginning counts
    /// as a cut marker; an end marker without a paste does nothing.
    var closing: Data {
        if matched == 5, matchesStart { return Data([0x7E]) + Self.end }
        if isInside || matched >= 3 { return Data(Self.end.dropFirst(matched)) }
        return Data()
    }
}

/// Input for one PTY that its program hasn't read yet. Input is never cut: a
/// paste is taken or refused as a whole, decided at its start. A value type
/// without I/O; `PTYInputQueue+Write.swift` writes it to a master.
public nonisolated struct PTYInputQueue: Sendable {
    /// Unread bytes past which input is refused. An admitted paste may end
    /// above it.
    public static let defaultLimit = 64 * 1024 * 1024
    /// The room a paste needs at its start: the app's largest paste.
    public static let defaultPasteRoom = 16 * 1024 * 1024
    /// Keys and a program's own query replies: taken past the limit too, up
    /// to `smallWriteRoom` more.
    static let smallWrite = 1024
    /// A program that prints queries and never reads would otherwise fill
    /// the memory with their answers.
    public static let defaultSmallWriteRoom = 1024 * 1024

    private enum Mode {
        case outside
        case takingPaste
        case refusingPaste
    }

    /// A large text without markers arrives as full chunks and a rest, and is
    /// decided at its first chunk.
    private enum Run {
        case none
        case taking
        case refusing
    }

    private let limit: Int
    private let pasteRoom: Int
    private let smallWriteRoom: Int
    private var bytes = Data()
    private var offset = 0
    private var mode = Mode.outside
    private var run = Run.none
    /// The stream as it arrives, refused parts included.
    private var arriving = BracketedPasteScanner()
    /// The stream as taken: written plus waiting.
    private var accepted = BracketedPasteScanner()
    /// The stream as written to the PTY.
    public private(set) var written = BracketedPasteScanner()
    /// From the first small write dropped for lack of room until one is
    /// taken again. Not a refusal: the user pasted nothing.
    public private(set) var isDroppingSmallWrites = false
    /// Typed text was dropped, so the rest of its line is dropped too, up to
    /// Return or Ctrl-C: `./x` must not run where `rm -rf ./x` was typed.
    private var skipsLine = false

    public init(limit: Int = Self.defaultLimit, pasteRoom: Int = Self.defaultPasteRoom, smallWriteRoom: Int = Self.defaultSmallWriteRoom) {
        self.limit = limit
        self.pasteRoom = pasteRoom
        self.smallWriteRoom = smallWriteRoom
    }

    /// Input carried over from another process, and what its program had
    /// seen; nil means it wasn't inside a paste.
    public init(waiting: Data, written: BracketedPasteScanner?) {
        self.init()
        self.written = written ?? BracketedPasteScanner()
        accepted = self.written
        append(waiting)
    }

    public var count: Int { bytes.count - offset }
    public var isEmpty: Bool { count == 0 }
    public var waiting: Data { Data(bytes.dropFirst(offset)) }

    /// Returns true when it refused a paste or a large write, once for each.
    public mutating func accept(_ data: Data) -> Bool {
        data.withUnsafeBytes { accept($0) }
    }

    private mutating func accept(_ data: UnsafeRawBufferPointer) -> Bool {
        let markerLength = BracketedPasteScanner.start.count
        var refused = false
        var index = 0
        while index < data.count {
            let from = index
            switch mode {
            case .outside:
                var next: Int?
                var cursor = index
                while let found = arriving.scan(data, from: cursor) {
                    cursor = found
                    if arriving.isInside {
                        next = found
                        break
                    }
                }
                guard let next else {
                    refused = acceptOutside(data[from...], mayContinue: data.count == HostFrame.maxDataChunk) || refused
                    return refused
                }
                let earlier = max(0, markerLength - (next - from))
                let segment = data[from..<(next - (markerLength - earlier))]
                if !segment.isEmpty { refused = acceptOutside(segment, mayContinue: false) || refused }
                run = .none
                let sent = accepted.matched == earlier ? earlier : 0
                if limit - count >= pasteRoom {
                    mode = .takingPaste
                    append(BracketedPasteScanner.start.dropFirst(sent))
                } else {
                    mode = .refusingPaste
                    refused = true
                    // Its first bytes are already in: make it an empty paste.
                    if sent > 0 { append(BracketedPasteScanner.start.dropFirst(sent) + BracketedPasteScanner.end) }
                }
                index = next
            case .takingPaste, .refusingPaste:
                var cursor = index
                while arriving.isInside, let found = arriving.scan(data, from: cursor) { cursor = found }
                let end = arriving.isInside ? data.count : cursor
                if mode == .takingPaste { append(data[from..<end]) }
                if !arriving.isInside { mode = .outside }
                index = end
            }
        }
        return refused
    }

    private mutating func acceptOutside(_ segment: Slice<UnsafeRawBufferPointer>, mayContinue: Bool) -> Bool {
        let takes: Bool
        var refused = false
        switch run {
        case .taking: takes = true
        case .refusing: takes = false
        case .none where segment.count <= Self.smallWrite:
            takes = takesSmallWrite(segment)
            isDroppingSmallWrites = !takes
        case .none:
            takes = !skipsLine && limit - count >= (mayContinue ? max(pasteRoom, segment.count) : segment.count)
            refused = !takes
        }
        if takes { append(segment) }
        run = mayContinue ? (takes ? .taking : .refusing) : .none
        return refused
    }

    private mutating func takesSmallWrite(_ segment: Slice<UnsafeRawBufferPointer>) -> Bool {
        let hasRoom = limit + smallWriteRoom - count >= segment.count
        // A program's query replies, and keys that type no text.
        if segment.first == 0x1B { return hasRoom }
        if hasRoom, !skipsLine { return true }
        skipsLine = !Self.endsLine(segment.last)
        // With nothing waiting, Ctrl-C comes here instead of `cancel`.
        return hasRoom && segment.count == 1 && segment.first == 0x03
    }

    /// Whether what follows `last` begins a line of its own: after Return, or
    /// Ctrl-C.
    public static func endsLine(_ last: UInt8?) -> Bool {
        last == 0x0D || last == 0x0A || last == 0x03
    }

    /// Ends a paste whose rest won't arrive any more, and forgets one that
    /// was being refused. What follows is a new stream.
    public mutating func closeOpenPaste() {
        append(accepted.closing)
        mode = .outside
        run = .none
        arriving = BracketedPasteScanner()
    }

    // MARK: - Ctrl-C

    /// Whether a write is exactly Ctrl-C: the byte, or the kitty protocol's
    /// press or repeat, also with Caps Lock or Num Lock on.
    public static func isControlC(_ data: Data) -> Bool {
        if data == Data([0x03]) { return true }
        // 1 + Ctrl 4, + Caps Lock 64, + Num Lock 128.
        return data.count <= 12 && [5, 69, 133, 197].contains { modifiers in
            ["", ":1", ":2"].contains { data == Data("\u{1B}[99;\(modifiers)\($0)u".utf8) }
        }
    }

    /// Whether `data` is Ctrl-C with input waiting ahead of it. Inside an
    /// arriving paste it is text.
    public func cancels(_ data: Data) -> Bool {
        !isEmpty && isInterrupt(data)
    }

    /// Whether `data` is Ctrl-C, and not text of an arriving paste.
    public func isInterrupt(_ data: Data) -> Bool {
        mode == .outside && Self.isControlC(data)
    }

    /// Drops the waiting input, except the rest of a marker or character the
    /// program has begun to read, ends a paste it has seen, then adds `key`.
    public mutating func cancel(with key: Data) {
        let dropped = bytes.dropFirst(offset)
        var kept = Data()
        var state = written
        var rest = dropped.startIndex
        while state.matched > 0, rest < dropped.endIndex {
            kept.append(dropped[rest])
            _ = state.step(dropped[rest])
            rest += 1
        }
        var continuations = 0
        while continuations < 3, rest < dropped.endIndex, dropped[rest] & 0xC0 == 0x80 {
            kept.append(dropped[rest])
            rest += 1
            continuations += 1
        }
        bytes = Data()
        offset = 0
        accepted = written
        skipsLine = false
        append(kept)
        closeOpenPaste()
        append(key)
    }

    // MARK: - Storage

    func withWaiting<T>(atMost limit: Int, _ body: (UnsafeRawBufferPointer) -> T) -> T {
        bytes.withUnsafeBytes { body(UnsafeRawBufferPointer(rebasing: $0[offset..<min($0.count, offset + limit)])) }
    }

    mutating func consume(_ count: Int) {
        bytes.withUnsafeBytes { written.feed(UnsafeRawBufferPointer(rebasing: $0[offset..<(offset + count)])) }
        offset += count
        compact()
    }

    /// The PTY is gone.
    public mutating func removeAll() {
        bytes = Data()
        offset = 0
        accepted = written
    }

    private mutating func append(_ more: Data) {
        more.withUnsafeBytes { append($0[...]) }
    }

    private mutating func append(_ more: Slice<UnsafeRawBufferPointer>) {
        guard !more.isEmpty else { return }
        let buffer = UnsafeRawBufferPointer(rebasing: more)
        bytes.append(buffer.bindMemory(to: UInt8.self))
        accepted.feed(buffer)
    }

    private mutating func compact() {
        if offset == bytes.count {
            bytes = Data()
            offset = 0
        } else if offset >= 1024 * 1024, offset >= bytes.count / 2 {
            bytes = Data(bytes.dropFirst(offset))
            offset = 0
        }
    }
}
