// StaticFileContentsTests.swift

import Foundation
import Testing
@testable import BattyKit
@testable import BattyKitTestSupport
@testable import BattyServe

nonisolated struct StaticFileContentsTests {
    private static let port: UInt16 = 4000
    private static let piece = StaticFileContents.pieceSize

    /// Records each read, and runs `change` once, after read number `after`.
    private final class Reader {
        private(set) var offsets: [Int] = []
        private(set) var bytesRead = 0
        private let after: Int
        private let change: () -> Void

        init(after: Int = 0, change: @escaping () -> Void = {}) {
            self.after = after
            self.change = change
        }

        func read(_ descriptor: Int32, _ buffer: UnsafeMutableRawPointer, _ count: Int, _ offset: Int) -> Int {
            if offsets.count == after { change() }
            offsets.append(offset)
            let result = StaticFileContents.systemRead(descriptor, buffer, count, offset)
            bytesRead += max(0, result)
            return result
        }
    }

    /// Bytes that differ by position, so a wrong offset shows.
    private static func pattern(_ count: Int) -> Data {
        Data((0..<count).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ $0 >> 8) })
    }

    private static func withFile(_ contents: Data, named name: String = "app.js", _ body: (URL, StaticServerFixture) throws -> Void) throws {
        let fixture = try StaticServerFixture()
        defer { fixture.remove() }
        let file = fixture.root.appendingPathComponent(name)
        try contents.write(to: file)
        try body(file, fixture)
    }

    private static func respond(
        _ target: String, method: String = "GET", range: String? = nil, inject: Bool = false,
        fixture: StaticServerFixture, reader: Reader
    ) throws -> StaticResponse {
        let extra = range.map { "Range: \($0)\r\n" } ?? ""
        let head = try HTTPRequestHead.parse(Data("\(method) \(target) HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\n\(extra)\r\n".utf8)).get()
        let resolver = try #require(StaticFilePathResolver(root: fixture.root))
        return StaticHTTPResponder.respond(
            to: head, resolver: resolver, options: StaticResponderOptions(port: port, injectsReloadScript: inject), read: reader.read)
    }

    @Test func aFileCutShortBeforeTheReadIsSentWithItsNewLength() throws {
        let contents = Self.pattern(3 * Self.piece)
        try Self.withFile(contents) { file, fixture in
            let reader = Reader { truncate(file.path, 100) }
            let response = try Self.respond("/app.js", fixture: fixture, reader: reader)
            #expect(response.status == 200)
            #expect(response.body == contents.prefix(100))
            #expect(response.header("Content-Length") == "100")
        }
    }

    @Test func aFileCutShortBetweenTwoReadsIsSentAsFarAsItWasRead() throws {
        let contents = Self.pattern(3 * Self.piece)
        try Self.withFile(contents) { file, fixture in
            let reader = Reader(after: 1) { truncate(file.path, 0) }
            let response = try Self.respond("/app.js", fixture: fixture, reader: reader)
            #expect(response.status == 200)
            #expect(response.body == contents.prefix(Self.piece))
            #expect(response.header("Content-Length") == String(Self.piece))
        }
    }

    @Test func anHTMLPageCutShortStillGetsTheScript() throws {
        try Self.withFile(Data("<p>one</p><p>two</p></body>".utf8), named: "page.html") { file, fixture in
            let reader = Reader { truncate(file.path, 10) }
            let response = try Self.respond("/page.html", inject: true, fixture: fixture, reader: reader)
            #expect(response.status == 200)
            #expect(response.body == Data(("<p>one</p>" + ReloadScriptInjector.script).utf8))
            #expect(response.header("Content-Length") == String(response.body.count))
        }
    }

    @Test func aRangeOfAFileCutShortIs416() throws {
        try Self.withFile(Self.pattern(1000)) { file, fixture in
            let reader = Reader { truncate(file.path, 550) }
            let response = try Self.respond("/app.js", range: "bytes=500-599", fixture: fixture, reader: reader)
            #expect(response.status == 416)
            #expect(response.header("Content-Range") == "bytes */550")
        }
    }

    @Test func aRangeReadsOnlyItsPart() throws {
        let contents = Self.pattern(4 * Self.piece)
        try Self.withFile(contents) { _, fixture in
            let start = Self.piece + 7
            let reader = Reader()
            let response = try Self.respond(
                "/app.js", range: "bytes=\(start)-\(start + Self.piece + 9)", fixture: fixture, reader: reader)
            #expect(response.status == 206)
            #expect(response.body == contents.subdata(in: start..<(start + Self.piece + 10)))
            #expect(response.header("Content-Length") == String(Self.piece + 10))
            #expect(reader.offsets == [start, start + Self.piece])
            #expect(reader.bytesRead == Self.piece + 10)
        }
    }

    @Test func aFileThatGrowsWhileItIsReadKeepsTheFirstSize() throws {
        let contents = Self.pattern(2 * Self.piece)
        try Self.withFile(contents) { file, fixture in
            let reader = Reader(after: 1) { truncate(file.path, off_t(5 * Self.piece)) }
            let response = try Self.respond("/app.js", fixture: fixture, reader: reader)
            #expect(response.status == 200)
            #expect(response.body == contents)
            #expect(response.header("Content-Length") == String(contents.count))
        }
    }

    @Test func headReadsNoBody() throws {
        try Self.withFile(Self.pattern(1000)) { _, fixture in
            let reader = Reader()
            let whole = try Self.respond("/app.js", method: "HEAD", fixture: fixture, reader: reader)
            #expect(whole.status == 200)
            #expect(whole.header("Content-Length") == "1000")
            let part = try Self.respond("/app.js", method: "HEAD", range: "bytes=10-19", fixture: fixture, reader: reader)
            #expect(part.status == 206)
            #expect(part.header("Content-Length") == "10")
            #expect(part.header("Content-Range") == "bytes 10-19/1000")
            #expect(whole.body.isEmpty && part.body.isEmpty)
            #expect(reader.offsets.isEmpty)
        }
    }

    @Test func anEmptyFileIs200WithLengthZero() throws {
        try Self.withFile(Data()) { _, fixture in
            let response = try Self.respond("/app.js", fixture: fixture, reader: Reader())
            #expect(response.status == 200)
            #expect(response.body.isEmpty)
            #expect(response.header("Content-Length") == "0")
        }
    }

    @Test func aFailedReadIs404() throws {
        try Self.withFile(Self.pattern(10)) { _, fixture in
            let resolver = try #require(StaticFilePathResolver(root: fixture.root))
            let head = try HTTPRequestHead.parse(Data("GET /app.js HTTP/1.1\r\nHost: 127.0.0.1:\(Self.port)\r\n\r\n".utf8)).get()
            let response = StaticHTTPResponder.respond(
                to: head, resolver: resolver, options: StaticResponderOptions(port: Self.port, injectsReloadScript: false)
            ) { _, _, _, _ in
                errno = EIO
                return -1
            }
            #expect(response.status == 404)
        }
    }

    @Test func onlyARegularFileIsOpened() throws {
        let fixture = try StaticServerFixture()
        defer { fixture.remove() }
        #expect(StaticFileContents(path: fixture.root.appendingPathComponent("pipe").path) == nil)
        #expect(StaticFileContents(path: fixture.root.path) == nil)
        #expect(StaticFileContents(path: fixture.root.appendingPathComponent("missing").path) == nil)
    }

    /// A build tool that writes in place, as fast as it can, while the file is
    /// served. In a child process, because with a mapped file this ends in
    /// `SIGBUS`: a file cut between its size being taken and its mapping is
    /// mapped past its end. That took 150 reads at most, so 1000 are ample.
    /// They are also more than the files the child may have open, so a file
    /// left open after its request fails the test too.
    @Test func aFileRewrittenWhileItIsServedDoesNotCrashBatty() async {
        await #expect(processExitsWith: .success) {
            var openFiles = rlimit()
            try #require(getrlimit(RLIMIT_NOFILE, &openFiles) == 0)
            openFiles.rlim_cur = 256
            try #require(setrlimit(RLIMIT_NOFILE, &openFiles) == 0)
            let fixture = try StaticServerFixture()
            defer { fixture.remove() }
            let contents = [UInt8](repeating: 1, count: 1 << 20)
            let file = open(fixture.root.appendingPathComponent("app.js").path, O_CREAT | O_RDWR, 0o600)
            try #require(file >= 0)
            try #require(pwrite(file, contents, contents.count, 0) == contents.count)
            let resolver = try #require(StaticFilePathResolver(root: fixture.root))
            let head = try HTTPRequestHead.parse(Data("GET /app.js HTTP/1.1\r\nHost: 127.0.0.1:80\r\n\r\n".utf8)).get()
            Thread.detachNewThread {
                while true {
                    ftruncate(file, 0)
                    pwrite(file, contents, contents.count, 0)
                }
            }
            for _ in 0..<1000 {
                let response = StaticHTTPResponder.respond(
                    to: head, resolver: resolver, options: StaticResponderOptions(port: 80, injectsReloadScript: false))
                // `StaticFileServer.send` copies the body like this.
                var payload = response.serializedHead
                payload.append(response.body)
                try #require(response.status == 200)
            }
        }
    }
}
