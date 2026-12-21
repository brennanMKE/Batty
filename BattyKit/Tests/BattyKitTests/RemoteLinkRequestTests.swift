// RemoteLinkRequestTests.swift

@testable import BattyKit
import Foundation
import Testing

struct RemoteLinkRequestTests {
    @Test func acceptsHttpAndHttps() {
        #expect(RemoteLinkRequest(id: "1", urlString: "http://example.com/a")?.url.absoluteString == "http://example.com/a")
        #expect(RemoteLinkRequest(id: "1", urlString: "https://example.com/a?b=c#d") != nil)
    }

    @Test func schemeCheckIsCaseInsensitive() {
        #expect(RemoteLinkRequest(id: "1", urlString: "HTTPS://example.com") != nil)
    }

    @Test func rejectsFileMailtoJavascriptAndCustomSchemes() {
        for s in ["file:///etc/hosts", "mailto:a@b.com", "javascript:alert(1)", "batty://x", "ftp://example.com"] {
            #expect(RemoteLinkRequest(id: "1", urlString: s) == nil, "\(s)")
        }
    }

    @Test func rejectsAURLWithoutAHost() {
        #expect(RemoteLinkRequest(id: "1", urlString: "https:///path") == nil)
        #expect(RemoteLinkRequest(id: "1", urlString: "https:") == nil)
    }

    @Test func rejectsUserinfo() {
        #expect(RemoteLinkRequest(id: "1", urlString: "https://user:pass@example.com") == nil)
        #expect(RemoteLinkRequest(id: "1", urlString: "https://user@example.com") == nil)
    }

    @Test func rejectsControlCharactersAndWhitespace() {
        #expect(RemoteLinkRequest(id: "1", urlString: "https://example.com/a b") == nil)
        #expect(RemoteLinkRequest(id: "1", urlString: "https://example.com/\u{7}") == nil)
        #expect(RemoteLinkRequest(id: "1", urlString: "https://example.com/\n") == nil)
    }

    @Test func rejectsAURLOverTheLengthCap() {
        let base = "https://example.com/"
        let s = base + String(repeating: "a", count: RemoteLinkRequest.maxLength - base.utf8.count + 1)
        #expect(RemoteLinkRequest(id: "1", urlString: s) == nil)
    }

    @Test func acceptsAURLAtTheLengthCap() {
        let base = "https://example.com/"
        let s = base + String(repeating: "a", count: RemoteLinkRequest.maxLength - base.utf8.count)
        #expect(s.utf8.count == RemoteLinkRequest.maxLength)
        #expect(RemoteLinkRequest(id: "1", urlString: s) != nil)
    }

    @Test func displayStringShowsPunycodeForAnIDNHost() throws {
        let lookAlike = try #require(RemoteLinkRequest(id: "1", urlString: "https://xn--pple-43d.com/"))
        let shown = RemoteLinkOffer(id: "1", url: lookAlike.url, serverName: "s").displayString
        #expect(shown == "https://xn--pple-43d.com/")
        let raw = try #require(RemoteLinkRequest(id: "2", urlString: "https://\u{0435}\u{0432}\u{0438}\u{043B}.com/"))
        #expect(RemoteLinkOffer(id: "2", url: raw.url, serverName: "s").displayString == "https://xn--b1afkm.com/")
    }

    @Test func displayStringKeepsAPercentEncodedHostEncoded() throws {
        let request = try #require(RemoteLinkRequest(id: "1", urlString: "https://bank.example%40evil.example/"))
        let shown = RemoteLinkOffer(id: "1", url: request.url, serverName: "s").displayString
        #expect(shown.contains("%40"))
        #expect(!shown.contains("@"))
    }
}
