// LoopbackLinkFixtures.swift

@testable import BattyKit
import Foundation

nonisolated enum LoopbackLinkFixtures {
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
}
