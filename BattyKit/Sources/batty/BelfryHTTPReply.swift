// BelfryHTTPReply.swift

import Foundation

/// One HTTP/1.1 reply from Belfry's local tier.
nonisolated struct BelfryHTTPReply: Equatable, Sendable {
    enum Reading: Equatable, Sendable {
        case incomplete
        case complete(BelfryHTTPReply)
        /// Not a reply this reader knows, or too large.
        case unreadable
    }

    /// Head and body. An answer of 16 KiB can grow sixfold inside a JSON string.
    static let maxBytes = 128 * 1024
    /// For the list of all of a server's terminals.
    static let maxListBytes = 4 * 1024 * 1024
    /// For a terminal's output. Belfry reads at most 256 KiB of it, which JSON escapes make larger.
    static let maxOutputBytes = 1024 * 1024

    var status: Int
    var retryAfterSeconds: Int?
    var body: Data

    /// Reads all bytes received so far. A body without a `Content-Length` lasts until the stream has `ended`.
    static func read(_ data: Data, ended: Bool, maxBytes: Int = maxBytes) -> Reading {
        guard data.count <= maxBytes else { return .unreadable }
        guard let headEnd = data.range(of: Data("\r\n\r\n".utf8)) else { return ended ? .unreadable : .incomplete }
        guard let head = String(data: data[data.startIndex..<headEnd.lowerBound], encoding: .utf8) else { return .unreadable }
        var lines = head.components(separatedBy: "\r\n")
        let start = lines.removeFirst().split(separator: " ", maxSplits: 2, omittingEmptySubsequences: false)
        guard start.count >= 2, start[0] == "HTTP/1.1" || start[0] == "HTTP/1.0",
              start[1].utf8.count == 3, let status = number(start[1]), (200...599).contains(status)
        else { return .unreadable }

        var headers: [String: String] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":"), colon != line.startIndex else { return .unreadable }
            let name = line[..<colon].lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if name == "content-length", let earlier = headers[name], earlier != value { return .unreadable }
            headers[name] = value
        }
        guard headers["transfer-encoding"] == nil else { return .unreadable }

        var reply = BelfryHTTPReply(
            status: status, retryAfterSeconds: headers["retry-after"].flatMap { number($0) },
            body: Data(data[headEnd.upperBound...]))
        if let text = headers["content-length"] {
            guard let length = number(text), length <= maxBytes else { return .unreadable }
            guard reply.body.count >= length else { return ended ? .unreadable : .incomplete }
            reply.body = reply.body.prefix(length)
        } else if !ended {
            return .incomplete
        }
        return .complete(reply)
    }

    /// `Int` alone also takes a sign.
    private static func number(_ text: some StringProtocol) -> Int? {
        guard !text.isEmpty, text.utf8.allSatisfy({ (UInt8(ascii: "0")...UInt8(ascii: "9")).contains($0) }) else { return nil }
        return Int(text)
    }
}
