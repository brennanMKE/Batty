// LoopbackLinkTests.swift

@testable import BattyKit
import Foundation
import Testing

nonisolated struct LoopbackLinkTests {
    private static func link(_ text: String) throws -> LoopbackLink {
        let url = try #require(URL(string: text), "\(text)")
        return try #require(LoopbackLink(url), "\(text)")
    }

    static let loopbackHosts = [
        "localhost", "LOCALHOST", "LocalHost", "localhost.", "localhost..", "%6cocalhost", "%4C%4fcalhost",
        "\u{FF4C}ocalhost", "%EF%BD%8Cocalhost", "app.localhost", "A.B.LOCALHOST.",
        "127.0.0.1", "127.0.0.1.", "127.1", "127.8.9.10", "127.255.255.255", "0", "0.0.0.0", "0x7f.1", "0177.0.0.1", "2130706433",
        "0x", "0X.", "0.0x", "0x7f.0x", "0x7f.0x.0x.1", "127.0X..",
        "localhost%E3%80%82%E3%80%82", "localhost%EF%BC%8E%EF%BD%A1.", "%EF%BD%8Cocalhost%E3%80%82%E3%80%82", "a%E3%80%82localhost%E3%80%82%E3%80%82",
        "127.0.0.1%E3%80%82%E3%80%82",
        "\u{FF11}\u{FF12}\u{FF17}.0.0.1", "127\u{3002}0\u{3002}0\u{3002}1",
        "[::1]", "[::]", "[0:0:0:0:0:0:0:1]", "[::1%25lo0]", "[::ffff:127.0.0.1]", "[::FFFF:7f00:1]", "[::ffff:127.9.9.9]",
        "[::ffff:0.0.0.0]", "[::127.0.0.1]",
    ]

    @Test(arguments: loopbackHosts)
    func loopbackHostsAreRecognized(host: String) throws {
        for text in ["http://\(host)", "http://\(host)/a?b#c", "http://\(host):3000/", "HTTPS://\(host):3000", "ftp://\(host)/", "http://u:p@\(host)/"] {
            let url = try #require(URL(string: text), "\(text)")
            #expect(LoopbackLink(url) != nil, "\(text)")
        }
    }

    @Test(arguments: [
        "localhost.example.com", "127.example.com", "127.0.0.1.nip.io", "notlocalhost", "localhosts", "128.0.0.1", "126.255.255.255",
        "192.168.1.5", "1", "0x1", "128.0x", "0xg", "x0", "[fe80::1]", "[fe80::1%25lo0]", "[::2]", "[::ffff:128.0.0.1]", "[1::1]", "gordon.tail1234.ts.net",
    ])
    func otherHostsAreNot(host: String) throws {
        for text in ["http://\(host)/", "https://\(host):3000/localhost", "http://localhost@\(host)/"] {
            let url = try #require(URL(string: text), "\(text)")
            #expect(LoopbackLink(url) == nil, "\(text)")
        }
    }

    @Test func otherSchemesAndLinksWithoutAHostAreNot() throws {
        for text in ["mailto:a@localhost", "file://localhost/tmp", "http:/localhost/", "http:localhost:3000", "http:///a"] {
            let url = try #require(URL(string: text), "\(text)")
            #expect(LoopbackLink(url) == nil, "\(text)")
        }
    }

    @Test func tailnetURLKeepsPathQueryAndFragment() throws {
        let link = try Self.link("http://LOCALHOST.:3000/a%2Fb/%20c?x=1%262&y=%3D#top%20")
        #expect(link.url(onTailnetHost: "gordon.tail1234.ts.net")?.absoluteString
            == "https://gordon.tail1234.ts.net:3000/a%2Fb/%20c?x=1%262&y=%3D#top%20")
        #expect(try Self.link("http://[::]:3000").url(onTailnetHost: "g.ts.net")?.absoluteString == "https://g.ts.net:3000")
    }

    @Test func defaultPortsAreWrittenOut() throws {
        #expect(try Self.link("http://localhost/a").url(onTailnetHost: "g.ts.net")?.absoluteString == "https://g.ts.net:80/a")
        #expect(try Self.link("https://localhost/a").url(onTailnetHost: "g.ts.net")?.absoluteString == "https://g.ts.net:443/a")
    }

    @Test(arguments: [
        "http://app.localhost:3000/", "http://[::1]:3000/", "http://127.0.0.2:3000/", "http://[::ffff:127.0.0.1]:3000/",
        "ftp://localhost/", "http://user@localhost:3000/", "http://user:pw@127.0.0.1/", "http://localhost:0/", "http://localhost:99999/",
    ])
    func formsThatServeCannotReachDoNotUseTheTailnet(text: String) throws {
        let link = try Self.link(text)
        #expect(!link.canUseTailnet)
        #expect(!link.canBeShared)
        #expect(link.url(onTailnetHost: "g.ts.net") == nil)
    }

    @Test func plainFormsUseTheTailnetAndOnlyHTTPCanBeShared() throws {
        for host in ["localhost", "127.0.0.1", "127.1", "0.0.0.0", "[::]"] {
            let http = try Self.link("http://\(host):3000/")
            #expect(http.canUseTailnet && http.canBeShared, "\(host)")
            let https = try Self.link("https://\(host):3000/")
            #expect(https.canUseTailnet && !https.canBeShared, "\(host)")
        }
    }

    @Test func addressShowsHostAndPortOnly() throws {
        #expect(try Self.link("http://user:secret@localhost:3000/token?x=1#y").address == "localhost:3000")
        #expect(try Self.link("http://localhost/token").address == "localhost")
        #expect(try Self.link("http://[::1]:3000/").address == "[::1]:3000")
        #expect(try Self.link("http://%E2%80%AEa.localhost:1/").address.unicodeScalars.allSatisfy(\.isASCII))
    }

    @Test func longAddressKeepsItsEnd() throws {
        let address = try Self.link("http://\(String(repeating: "a", count: 50)).localhost:3000/").address
        #expect(address.count == 40)
        #expect(address.hasPrefix("\u{2026}a"))
        #expect(address.hasSuffix("a.localhost:3000"))
    }

    @Test(arguments: [
        "redirect_uri=http://localhost:8085/cb", "a=1&REDIRECT_URI=http%3A%2F%2F127.0.0.1%3A8085%2Fcb",
        "redirect_url=https://[::1]/", "callback=http://localhost", "Callback_Url=http%3A%2F%2Fapp.localhost%2F",
    ])
    func signInReturningToLoopbackIsFound(query: String) throws {
        let url = try #require(URL(string: "https://example.com/auth?\(query)"))
        #expect(LoopbackLink.returnsToLoopback(url))
    }

    @Test(arguments: [
        "next=http://localhost:8085/cb", "redirect_uri=https://example.com/cb", "redirect_uri=ftp://localhost/", "redirect_uri=localhost",
        "redirect_uri", "redirect_uri=https://example.com/?redirect_uri=http://localhost", "",
    ])
    func otherQueryItemsAreIgnored(query: String) throws {
        let url = try #require(URL(string: "https://example.com/auth?\(query)"))
        #expect(!LoopbackLink.returnsToLoopback(url))
    }
}
