// StaticHTTPResponder.swift

import Foundation

public nonisolated struct StaticResponderOptions: Sendable {
    public var port: UInt16
    public var injectsReloadScript: Bool
    /// Extra `Host` header values accepted besides loopback, lowercased.
    public var allowedHosts: Set<String>

    public init(port: UInt16, injectsReloadScript: Bool, allowedHosts: Set<String> = []) {
        self.port = port
        self.injectsReloadScript = injectsReloadScript
        self.allowedHosts = allowedHosts
    }
}

public nonisolated struct StaticResponse: Sendable {
    public enum Kind: Sendable { case complete, eventStream }

    public var status: Int
    public var headers: [(String, String)]
    public var body: Data
    public var kind: Kind = .complete

    public func header(_ name: String) -> String? {
        headers.first { $0.0.caseInsensitiveCompare(name) == .orderedSame }?.1
    }

    public var serializedHead: Data {
        var text = "HTTP/1.1 \(status) \(StaticHTTPResponder.reason(status))\r\n"
        for (name, value) in headers { text += "\(name): \(value)\r\n" }
        text += "\r\n"
        return Data(text.utf8)
    }
}

/// Turns one parsed request into a response. Pure apart from reading the
/// resolved file.
public nonisolated enum StaticHTTPResponder {
    public static func respond(to head: HTTPRequestHead, resolver: StaticFilePathResolver, options: StaticResponderOptions) -> StaticResponse {
        respond(to: head, resolver: resolver, options: options, read: StaticFileContents.systemRead)
    }

    static func respond(
        to head: HTTPRequestHead,
        resolver: StaticFilePathResolver,
        options: StaticResponderOptions,
        read: @escaping StaticFileContents.Read
    ) -> StaticResponse {
        guard head.method == "GET" || head.method == "HEAD" else {
            var response = simple(405)
            response.headers.append(("Allow", "GET, HEAD"))
            return response
        }
        guard isAllowedHost(head.header("host"), port: options.port, extra: options.allowedHosts) else { return simple(403) }
        let isHead = head.method == "HEAD"

        if StaticFilePathResolver.rawPath(of: head.target) == ReloadScriptInjector.endpoint {
            guard !isHead else { return simple(200) }
            return StaticResponse(
                status: 200,
                headers: [("Content-Type", "text/event-stream"), ("Cache-Control", "no-store"), ("X-Content-Type-Options", "nosniff")],
                body: Data(": connected\n\n".utf8),
                kind: .eventStream)
        }

        let injects = options.injectsReloadScript
        var response: StaticResponse
        switch resolver.resolve(target: head.target) {
        case .forbidden:
            response = simple(403)
        case .notFound, .reserved:
            response = simple(404)
        case .redirect(let location):
            response = simple(301)
            response.headers.append(("Location", location))
        case .listing(let directory, let relativePath):
            var body = StaticDirectoryListing.html(for: directory, relativePath: relativePath)
            if injects { body = ReloadScriptInjector.inject(into: body) }
            response = make(200, type: "text/html; charset=utf-8", body: body)
        case .file(let url):
            guard let file = StaticFileContents(path: url.path, read: read) else { return simple(404) }
            let type = StaticFileMIMEType.mimeType(forPathExtension: url.pathExtension)
            if injects, StaticFileMIMEType.isHTML(type) {
                guard let data = file.bytes(in: 0..<file.size) else { return simple(404) }
                response = make(200, type: type, body: ReloadScriptInjector.inject(into: data))
            } else {
                response = self.response(for: file, type: type, range: head.header("range"), isHead: isHead)
                response.headers.append(("Accept-Ranges", "bytes"))
            }
        }
        if isHead { response.body = Data() }
        return response
    }

    /// A HEAD request reads nothing: the size gives every header.
    private static func response(for file: StaticFileContents, type: String, range: String?, isHead: Bool) -> StaticResponse {
        switch ByteRange.parse(header: range, size: file.size) {
        case .full:
            if isHead { return make(200, type: type, body: Data(), length: file.size) }
            guard let data = file.bytes(in: 0..<file.size) else { return simple(404) }
            return make(200, type: type, body: data)
        case .partial(let range):
            var body = Data()
            if !isHead {
                guard let data = file.bytes(in: Range(range)) else { return simple(404) }
                guard data.count == range.count else { return unsatisfiable(size: file.currentSize) }
                body = data
            }
            var response = make(206, type: type, body: body, length: range.count)
            response.headers.append(("Content-Range", "bytes \(range.lowerBound)-\(range.upperBound)/\(file.size)"))
            return response
        case .unsatisfiable:
            return unsatisfiable(size: file.size)
        }
    }

    private static func unsatisfiable(size: Int) -> StaticResponse {
        var response = simple(416)
        response.headers.append(("Content-Range", "bytes */\(size)"))
        return response
    }

    public static func isAllowedHost(_ host: String?, port: UInt16, extra: Set<String> = []) -> Bool {
        guard let host = host?.lowercased() else { return false }
        return ["127.0.0.1:\(port)", "localhost:\(port)", "[::1]:\(port)"].contains(host) || extra.contains(host)
    }

    public static func simple(_ status: Int) -> StaticResponse {
        make(status, type: "text/plain; charset=utf-8", body: Data("\(status) \(reason(status))\n".utf8))
    }

    static func make(_ status: Int, type: String, body: Data, length: Int? = nil) -> StaticResponse {
        StaticResponse(status: status, headers: [
            ("Content-Type", type),
            ("Content-Length", String(length ?? body.count)),
            ("Cache-Control", "no-store"),
            ("X-Content-Type-Options", "nosniff"),
            ("Connection", "close"),
        ], body: body)
    }

    static func reason(_ status: Int) -> String {
        switch status {
        case 200: "OK"
        case 206: "Partial Content"
        case 301: "Moved Permanently"
        case 400: "Bad Request"
        case 403: "Forbidden"
        case 404: "Not Found"
        case 405: "Method Not Allowed"
        case 416: "Range Not Satisfiable"
        case 431: "Request Header Fields Too Large"
        default: "Error"
        }
    }
}
