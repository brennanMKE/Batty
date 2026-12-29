// PhotonServe.swift

import BattyServe
import BattyXPCCore
import Foundation

extension PhotonServeCommand {
    /// The line typed into the terminal Pane.
    public static func commandLine(photon: URL, root: String, port: UInt16) -> String {
        arguments(photon: photon, root: root, port: port).map(ShellQuote.posix).joined(separator: " ")
    }
}

public nonisolated enum PhotonInstall {
    public static let command = "curl -fsSL https://photon-http.sstools.co/install.sh | bash"
    public static let gettingStartedURL = URL(string: "https://photon-http.sstools.co/docs/getting-started.md")!
    /// The Docs page quotes this text; keep the two identical.
    public static let notInstalledMessage = "`photon` (PhotonHTTP) isn't installed. Install it from Settings, or run `curl -fsSL https://photon-http.sstools.co/install.sh | bash` (macOS 15+, Swift 6.4 toolchain), then check with `photon --help`. See https://photon-http.sstools.co/docs/getting-started.md"
}

extension StopBounds {
    /// PhotonHTTP drains for up to 10 s after the first signal, and a second
    /// signal doesn't shorten the drain.
    public nonisolated static let photonServe = StopBounds(interrupt: .seconds(11), terminate: .seconds(2))
}

/// UI tests never look for the real `photon`. Under UI-test mode,
/// `BATTY_UI_TEST_FAKE_PHOTON=present` serves a stub that never listens;
/// unset or `absent` means not installed.
public enum PhotonUITestFake {
    public static let environmentVar = "BATTY_UI_TEST_FAKE_PHOTON"

    /// Nil outside UI-test mode; otherwise the fake's answer.
    static func override(environment: [String: String]) -> URL?? {
        guard environment[QuitConfirmation.testModeEnvVar] == "1" else { return nil }
        guard environment[environmentVar] == "present" else { return .some(nil) }
        return .some(writeStub())
    }

    private static func writeStub() -> URL? {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("batty-uitest-photon", isDirectory: true)
        let stub = directory.appendingPathComponent("photon")
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try "#!/bin/sh\nexec sleep 3600\n".write(to: stub, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stub.path)
        } catch {
            return nil
        }
        return stub
    }
}
