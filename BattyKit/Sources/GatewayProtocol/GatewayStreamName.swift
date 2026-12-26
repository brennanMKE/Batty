// GatewayStreamName.swift

import CryptoKit
import Foundation

/// What the gateway calls its controller stream on a server that takes names (Belfry's
/// `stream.controllerStream`). One name for each app and terminal, and the same at every attach: so
/// an attach that reached the server while its answer was lost locks nothing out, and the app knows
/// its own stream in the server's list, also after a crash. A label, never a proof.
public nonisolated enum GatewayStreamName {
    /// `client` is the app's name on its servers (`batty`, `batty-beta`).
    public static func of(terminalID: String, client: String) -> UUID {
        var bytes = Array(SHA256.hash(data: Data("batty.stream\0\(client)\0\(terminalID)".utf8)).prefix(16))
        // RFC 9562's version 8: a UUID made in a way of its own.
        bytes[6] = bytes[6] & 0x0F | 0x80
        bytes[8] = bytes[8] & 0x3F | 0x80
        return bytes.withUnsafeBytes { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) }
    }
}
