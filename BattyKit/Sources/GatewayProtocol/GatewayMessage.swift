// GatewayMessage.swift

import BelfryProtocol
import Foundation

public nonisolated struct GatewayHello: Codable, Sendable, Equatable {
    public var protocolVersion: Int
    public var clientKind: String
    /// The client answers `tokenRequest`s for bound servers.
    public var providesTokens: Bool
    /// The client takes `streamSilence`. An older one closes the connection on
    /// a message type it doesn't know, so it must not be sent there.
    public var hearsSilence: Bool

    public init(protocolVersion: Int, clientKind: String, providesTokens: Bool = false, hearsSilence: Bool = false) {
        self.protocolVersion = protocolVersion
        self.clientKind = clientKind
        self.providesTokens = providesTokens
        self.hearsSilence = hearsSilence
    }

    private enum CodingKeys: String, CodingKey {
        case protocolVersion, clientKind, providesTokens, hearsSilence
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        protocolVersion = try container.decode(Int.self, forKey: .protocolVersion)
        clientKind = try container.decode(String.self, forKey: .clientKind)
        providesTokens = try container.decodeIfPresent(Bool.self, forKey: .providesTokens) ?? false
        hearsSilence = try container.decodeIfPresent(Bool.self, forKey: .hearsSilence) ?? false
    }
}

public nonisolated enum GatewayKeyProtection: String, Codable, Sendable, Equatable {
    case secureEnclave
    case software
}

public nonisolated struct GatewayKeyInfo: Codable, Sendable, Equatable {
    public var protection: GatewayKeyProtection
    /// Why a Secure Enclave key was asked for and a software key made. Known
    /// only to the run that created the key.
    public var fallbackReason: String?
    /// Hex `KeyPin` of the device key, for pairing.
    public var pin: String

    public init(protection: GatewayKeyProtection, fallbackReason: String?, pin: String) {
        self.protection = protection
        self.fallbackReason = fallbackReason
        self.pin = pin
    }
}

public nonisolated enum GatewayKeyStatus: Codable, Sendable, Equatable {
    case ready(GatewayKeyInfo)
    case failed(reason: String)

    public var isReady: Bool {
        if case .ready = self { true } else { false }
    }
}

public nonisolated struct GatewayHelloAck: Codable, Sendable, Equatable {
    public var protocolVersion: Int
    public var gatewayVersion: String
    public var pid: Int32
    public var key: GatewayKeyStatus
    /// The gateway takes `GatewayCall.rawOutput`. An older one closes the
    /// connection on a call it can't decode, so it must not be sent there.
    public var readsRawOutput: Bool
    /// The gateway passes a create's `requestID` on to the server. An older one drops it, so there
    /// a repeated create could start a second terminal.
    public var passesCreateIDs: Bool
    /// The gateway takes the run calls (`GatewayCall.runs` and the others). As for `readsRawOutput`,
    /// they must not be sent to an older one.
    public var takesRunCalls: Bool
    /// The gateway passes a start's `requestID` on to the server. As for `passesCreateIDs`: with an
    /// older one a repeated start could run the Project's commands twice.
    public var passesStartIDs: Bool
    /// The gateway passes on what a server says about a command that it left untyped
    /// (`TerminalInfo.inputNotTyped`, and in a `metadata` frame). An older one drops it, so there
    /// nobody would hear of it.
    public var passesInputNotTyped: Bool
    /// The gateway passes a slot restart's `requestID` and `replaces` on to the server. As for
    /// `passesStartIDs`: with an older one a repeated restart could run the Tab's command twice.
    public var passesRestartGuards: Bool
    /// The gateway takes `GatewayCall.streamFlush`. As for `readsRawOutput`, it must not be sent to
    /// an older one.
    public var confirmsSends: Bool

    public init(protocolVersion: Int, gatewayVersion: String, pid: Int32, key: GatewayKeyStatus, readsRawOutput: Bool = false,
                passesCreateIDs: Bool = false, takesRunCalls: Bool = false, passesStartIDs: Bool = false,
                passesInputNotTyped: Bool = false, passesRestartGuards: Bool = false,
                confirmsSends: Bool = false) {
        self.protocolVersion = protocolVersion
        self.gatewayVersion = gatewayVersion
        self.pid = pid
        self.key = key
        self.readsRawOutput = readsRawOutput
        self.passesCreateIDs = passesCreateIDs
        self.takesRunCalls = takesRunCalls
        self.passesStartIDs = passesStartIDs
        self.passesInputNotTyped = passesInputNotTyped
        self.passesRestartGuards = passesRestartGuards
        self.confirmsSends = confirmsSends
    }

    private enum CodingKeys: String, CodingKey {
        case protocolVersion, gatewayVersion, pid, key, readsRawOutput, passesCreateIDs, takesRunCalls, passesStartIDs, passesInputNotTyped,
             passesRestartGuards, confirmsSends
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        protocolVersion = try container.decode(Int.self, forKey: .protocolVersion)
        gatewayVersion = try container.decode(String.self, forKey: .gatewayVersion)
        pid = try container.decode(Int32.self, forKey: .pid)
        key = try container.decode(GatewayKeyStatus.self, forKey: .key)
        readsRawOutput = try container.decodeIfPresent(Bool.self, forKey: .readsRawOutput) ?? false
        passesCreateIDs = try container.decodeIfPresent(Bool.self, forKey: .passesCreateIDs) ?? false
        takesRunCalls = try container.decodeIfPresent(Bool.self, forKey: .takesRunCalls) ?? false
        passesStartIDs = try container.decodeIfPresent(Bool.self, forKey: .passesStartIDs) ?? false
        passesInputNotTyped = try container.decodeIfPresent(Bool.self, forKey: .passesInputNotTyped) ?? false
        passesRestartGuards = try container.decodeIfPresent(Bool.self, forKey: .passesRestartGuards) ?? false
        confirmsSends = try container.decodeIfPresent(Bool.self, forKey: .confirmsSends) ?? false
    }
}

public nonisolated struct GatewayErrorReply: Codable, Sendable, Equatable {
    public enum Code: String, Codable, Sendable {
        case protocolMismatch
        case helloRequired
        case malformed
    }

    public var code: Code
    public var message: String

    public init(code: Code, message: String) {
        self.code = code
        self.message = message
    }
}

public nonisolated enum GatewayMessage: Sendable, Equatable {
    case hello(GatewayHello)
    case helloAck(GatewayHelloAck)
    /// Gateway to app, pushed when the key status changes.
    case status(GatewayKeyStatus)
    case error(GatewayErrorReply)
    case request(GatewayRequest)
    case response(GatewayResponse)
    case streamOpen(GatewayStreamOpen)
    /// `frame` is a `StreamFrame.encoded()` message.
    case streamData(streamID: UInt64, frame: Data)
    case streamClose(GatewayStreamClose)
    case streamEnded(GatewayStreamEnded)
    case dataOpen(GatewayDataOpen)
    case dataOpened(GatewayDataOpened)
    case dataPause(GatewayDataControl)
    case dataResume(GatewayDataControl)
    case dataClose(GatewayDataControl)
    case dataPayload(GatewayDataPayload)
    case dataInterrupted(GatewayDataInterrupted)
    case dataEnded(GatewayDataEnded)
    /// Gateway to app, while the app asked for discovery.
    case discovery(GatewayDiscoveryEvent)
    case tokenRequest(GatewayTokenRequest)
    case tokenResponse(GatewayTokenResponse)
    case streamSilence(GatewayStreamSilence)

    public var type: GatewayMessageType {
        switch self {
        case .hello: .hello
        case .helloAck: .helloAck
        case .status: .status
        case .error: .error
        case .request: .request
        case .response: .response
        case .streamOpen: .streamOpen
        case .streamData: .streamData
        case .streamClose: .streamClose
        case .streamEnded: .streamEnded
        case .dataOpen: .dataOpen
        case .dataOpened: .dataOpened
        case .dataPause: .dataPause
        case .dataResume: .dataResume
        case .dataClose: .dataClose
        case .dataPayload: .dataPayload
        case .dataInterrupted: .dataInterrupted
        case .dataEnded: .dataEnded
        case .discovery: .discovery
        case .tokenRequest: .tokenRequest
        case .tokenResponse: .tokenResponse
        case .streamSilence: .streamSilence
        }
    }

    /// Empty when the payload can't be encoded, so nothing is sent.
    public func encoded() -> Data {
        (try? frame())?.encoded() ?? Data()
    }

    /// Throws rather than sending an empty payload.
    public func frame() throws -> GatewayFrame {
        let encoder = JSONEncoder()
        // Requests and responses carry Belfry models: Belfry's date format.
        let belfry = BelfryJSON.encoder()
        let payload: Data = switch self {
        case .hello(let value): try encoder.encode(value)
        case .helloAck(let value): try encoder.encode(value)
        case .status(let value): try encoder.encode(value)
        case .error(let value): try encoder.encode(value)
        case .request(let value): try belfry.encode(value)
        case .response(let value): try belfry.encode(value)
        case .streamOpen(let value): try belfry.encode(value)
        case .streamData(let id, let frame): GatewayStreamData.encode(streamID: id, frame: frame)
        case .streamClose(let value): try encoder.encode(value)
        case .streamEnded(let value): try belfry.encode(value)
        case .dataOpen(let value): try belfry.encode(value)
        case .dataOpened(let value): try belfry.encode(value)
        case .dataPause(let value), .dataResume(let value), .dataClose(let value): try encoder.encode(value)
        case .dataPayload(let value): value.encoded()
        case .dataInterrupted(let value): try belfry.encode(value)
        case .dataEnded(let value): try belfry.encode(value)
        case .discovery(let value): try encoder.encode(value)
        case .tokenRequest(let value): try encoder.encode(value)
        case .tokenResponse(let value): try encoder.encode(value)
        case .streamSilence(let value): try encoder.encode(value)
        }
        return GatewayFrame(type: type, payload: payload)
    }

    public init(frame: GatewayFrame) throws(GatewayFrameError) {
        if frame.type == .streamData {
            let (id, data) = try GatewayStreamData.decode(frame.payload)
            self = .streamData(streamID: id, frame: data)
            return
        }
        if frame.type == .dataPayload {
            self = .dataPayload(try GatewayDataPayload(decoding: frame.payload))
            return
        }
        let decoder = JSONDecoder()
        let belfry = BelfryJSON.decoder()
        do {
            switch frame.type {
            case .hello: self = .hello(try decoder.decode(GatewayHello.self, from: frame.payload))
            case .helloAck: self = .helloAck(try decoder.decode(GatewayHelloAck.self, from: frame.payload))
            case .status: self = .status(try decoder.decode(GatewayKeyStatus.self, from: frame.payload))
            case .error: self = .error(try decoder.decode(GatewayErrorReply.self, from: frame.payload))
            case .request: self = .request(try belfry.decode(GatewayRequest.self, from: frame.payload))
            case .response: self = .response(try belfry.decode(GatewayResponse.self, from: frame.payload))
            case .streamOpen: self = .streamOpen(try belfry.decode(GatewayStreamOpen.self, from: frame.payload))
            case .streamData: throw GatewayFrameError.malformed(.streamData)
            case .streamClose: self = .streamClose(try decoder.decode(GatewayStreamClose.self, from: frame.payload))
            case .streamEnded: self = .streamEnded(try belfry.decode(GatewayStreamEnded.self, from: frame.payload))
            case .dataOpen: self = .dataOpen(try belfry.decode(GatewayDataOpen.self, from: frame.payload))
            case .dataOpened: self = .dataOpened(try belfry.decode(GatewayDataOpened.self, from: frame.payload))
            case .dataPause: self = .dataPause(try decoder.decode(GatewayDataControl.self, from: frame.payload))
            case .dataResume: self = .dataResume(try decoder.decode(GatewayDataControl.self, from: frame.payload))
            case .dataClose: self = .dataClose(try decoder.decode(GatewayDataControl.self, from: frame.payload))
            case .dataPayload: throw GatewayFrameError.malformed(.dataPayload)
            case .dataInterrupted: self = .dataInterrupted(try belfry.decode(GatewayDataInterrupted.self, from: frame.payload))
            case .dataEnded: self = .dataEnded(try belfry.decode(GatewayDataEnded.self, from: frame.payload))
            case .discovery: self = .discovery(try decoder.decode(GatewayDiscoveryEvent.self, from: frame.payload))
            case .tokenRequest: self = .tokenRequest(try decoder.decode(GatewayTokenRequest.self, from: frame.payload))
            case .tokenResponse: self = .tokenResponse(try decoder.decode(GatewayTokenResponse.self, from: frame.payload))
            case .streamSilence: self = .streamSilence(try decoder.decode(GatewayStreamSilence.self, from: frame.payload))
            }
        } catch {
            throw .malformed(frame.type)
        }
    }
}
