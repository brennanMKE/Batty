// HostHandoffStateTests.swift

import BattyHostCore
import Foundation
import HostProtocol
import Testing

nonisolated struct HostHandoffStateTests {
    static func sampleState() -> HostHandoffState {
        var tracker = OutputModeTracker()
        tracker.feed(Data("\u{1B}]2;build\u{07}\u{1B}]7;file:///tmp/work\u{07}\u{1B}[?1049h\u{1B}[?2004h\u{1B}]0;half".utf8))
        let exited = HostHandoffState.Session(id: UUID(), pid: 501, masterFD: -1, cols: 80, rows: 24, createdAt: Date(timeIntervalSince1970: 100), startedUptimeNanoseconds: 7, clientMetadata: nil, exitStatus: 3, closing: false, pendingInput: Data(), unclaimedDeadline: nil, ring: .init(capacity: 16, contents: Data("bye".utf8), totalWritten: 3), modes: OutputModeTracker())
        let running = HostHandoffState.Session(id: UUID(), pid: 502, masterFD: 9, cols: 132, rows: 43, createdAt: Date(timeIntervalSince1970: 200), startedUptimeNanoseconds: 123_456_789, clientMetadata: Data([1, 2, 3]), exitStatus: nil, closing: true, pendingInput: Data("ls\n".utf8), unclaimedDeadline: Date(timeIntervalSince1970: 300), ring: .init(capacity: 8, contents: Data("abcdefgh".utf8), totalWritten: 1000), modes: tracker)
        return HostHandoffState(writtenByHelperVersion: "0716.1", protocolVersion: 1, writtenAt: Date(timeIntervalSince1970: 250), sessions: [exited, running], terminations: [.init(pgid: 502, remainingSignals: [SIGKILL], dueAt: Date(timeIntervalSince1970: 251))])
    }

    @Test func roundTripsEverySessionField() throws {
        let state = Self.sampleState()
        let data = try HostHandoffEnvelope.encode(state, helperPID: 77)
        let decoded = try HostHandoffEnvelope.decode(data, expectedHelperPID: 77)
        #expect(decoded == state)
        #expect(decoded.sessions[1].modes.title == "build")
        #expect(decoded.sessions[1].modes.workingDirectory == "/tmp/work")
        #expect(decoded.sessions[1].modes.alternateScreenActive)
        #expect(decoded.liveMasterFDs == [9])
    }

    @Test func roundTripsPendingTerminations() throws {
        let state = Self.sampleState()
        let decoded = try HostHandoffEnvelope.decode(try HostHandoffEnvelope.encode(state, helperPID: 1), expectedHelperPID: 1)
        #expect(decoded.terminations == [.init(pgid: 502, remainingSignals: [SIGKILL], dueAt: Date(timeIntervalSince1970: 251))])
    }

    @Test func rejectsUnknownStateVersion() throws {
        var state = Self.sampleState()
        state.stateVersion = 99
        let data = try HostHandoffEnvelope.encode(state, helperPID: 1)
        #expect(throws: HostHandoffEnvelope.DecodeError.unknownStateVersion(99)) { try HostHandoffEnvelope.decode(data, expectedHelperPID: 1) }
        guard case .salvage(let entries, _) = HostHandoffEnvelope.read(data, expectedHelperPID: 1) else {
            Issue.record("expected salvage")
            return
        }
        #expect(entries == [HostHandoffSalvageEntry(pid: 502, masterFD: 9)])
    }

    @Test func rejectsBadMagicAndTruncatedPayload() throws {
        let data = try HostHandoffEnvelope.encode(Self.sampleState(), helperPID: 1)
        var bad = data
        bad[0] = 0
        #expect(throws: HostHandoffEnvelope.DecodeError.badMagic) { try HostHandoffEnvelope.decode(bad, expectedHelperPID: 1) }
        #expect(HostHandoffEnvelope.salvageTable(bad) == nil)
        #expect(throws: HostHandoffEnvelope.DecodeError.truncated) { try HostHandoffEnvelope.decode(data.prefix(data.count - 10), expectedHelperPID: 1) }
    }

    @Test func salvageTableReadableWhenPayloadIsNot() throws {
        var data = try HostHandoffEnvelope.encode(Self.sampleState(), helperPID: 1)
        data[data.count - 20] ^= 0xFF
        data[data.count - 40] ^= 0xFF
        guard case .salvage(let entries, _) = HostHandoffEnvelope.read(data, expectedHelperPID: 1) else {
            Issue.record("a corrupted payload decoded")
            return
        }
        #expect(entries == [HostHandoffSalvageEntry(pid: 502, masterFD: 9)])
    }

    @Test func salvageTableListsAnExitedSessionsMaster() throws {
        var state = Self.sampleState()
        state.sessions[0].masterFD = 11
        let data = try HostHandoffEnvelope.encode(state, helperPID: 1)
        #expect(HostHandoffEnvelope.salvageTable(data) == [HostHandoffSalvageEntry(pid: 501, masterFD: 11), HostHandoffSalvageEntry(pid: 502, masterFD: 9)])
    }

    private static func stateInsideAPaste() -> HostHandoffState {
        var state = sampleState()
        var queue = PTYInputQueue(waiting: Data("\u{1B}[200~".utf8), written: nil)
        queue.closeOpenPaste()
        state.sessions[1].writtenPaste = queue.written
        return state
    }

    @Test func stateWithoutThePasteFieldDecodes() throws {
        let encoded = try PropertyListEncoder().encode(Self.stateInsideAPaste())
        var plist = try #require(try PropertyListSerialization.propertyList(from: encoded, format: nil) as? [String: Any])
        var sessions = try #require(plist["sessions"] as? [[String: Any]])
        #expect(sessions[1].removeValue(forKey: "writtenPaste") != nil)
        plist["sessions"] = sessions
        let older = try PropertyListSerialization.data(fromPropertyList: plist, format: .binary, options: 0)
        let decoded = try PropertyListDecoder().decode(HostHandoffState.self, from: older)
        #expect(decoded.sessions[1].writtenPaste == nil)
        #expect(decoded.sessions[1].pendingInput == Data("ls\n".utf8))
    }

    @Test func handoffWithoutKittyFlagsDecodes() throws {
        let encoded = try PropertyListEncoder().encode(Self.sampleState())
        var plist = try #require(try PropertyListSerialization.propertyList(from: encoded, format: nil) as? [String: Any])
        var sessions = try #require(plist["sessions"] as? [[String: Any]])
        var modes = try #require(sessions[1]["modes"] as? [String: Any])
        for key in ["mainKitty", "alternateKitty", "usesKitty"] { #expect(modes.removeValue(forKey: key) != nil) }
        sessions[1]["modes"] = modes
        plist["sessions"] = sessions
        let older = try PropertyListSerialization.data(fromPropertyList: plist, format: .binary, options: 0)
        let decoded = try PropertyListDecoder().decode(HostHandoffState.self, from: older)
        #expect(decoded.sessions[1].modes.title == "build")
        #expect(decoded.sessions[1].modes.modes == [2004: true])
        #expect(!decoded.sessions[1].modes.usesKitty)
    }

    @Test func stateWithoutTheInputCountDecodes() throws {
        var state = Self.sampleState()
        state.sessions[1].inputStream = UUID()
        state.sessions[1].inputReceived = 12
        let encoded = try PropertyListEncoder().encode(state)
        #expect(try PropertyListDecoder().decode(HostHandoffState.self, from: encoded) == state)
        #expect(try PropertyListDecoder().decode(OlderState.self, from: encoded).sessions[1].pendingInput == Data("ls\n".utf8))
        var plist = try #require(try PropertyListSerialization.propertyList(from: encoded, format: nil) as? [String: Any])
        var sessions = try #require(plist["sessions"] as? [[String: Any]])
        for key in ["inputStream", "inputReceived"] { #expect(sessions[1].removeValue(forKey: key) != nil) }
        plist["sessions"] = sessions
        let older = try PropertyListSerialization.data(fromPropertyList: plist, format: .binary, options: 0)
        #expect(try PropertyListDecoder().decode(HostHandoffState.self, from: older).sessions[1].inputReceived == nil)
    }

    /// The first update to this version: 1.6.7's helper noted nothing.
    @Test func stateWithoutMissedAlertsDecodes() throws {
        let unchanged = Self.sampleState()
        var state = unchanged
        state.sessions[1].missedAlerts = MissedAlerts(.notification(title: "", body: "ask"), at: Date(timeIntervalSince1970: 7))
        let encoded = try PropertyListEncoder().encode(state)
        #expect(try PropertyListDecoder().decode(HostHandoffState.self, from: encoded) == state)
        #expect(try PropertyListDecoder().decode(OlderState.self, from: encoded).sessions[1].pendingInput == Data("ls\n".utf8))
        var plist = try #require(try PropertyListSerialization.propertyList(from: encoded, format: nil) as? [String: Any])
        var sessions = try #require(plist["sessions"] as? [[String: Any]])
        #expect(sessions[1].removeValue(forKey: "missedAlerts") != nil)
        plist["sessions"] = sessions
        let older = try PropertyListSerialization.data(fromPropertyList: plist, format: .binary, options: 0)
        #expect(try PropertyListDecoder().decode(HostHandoffState.self, from: older) == unchanged)
    }

    /// Notes that can't be read cost the notes, never the Sessions.
    @Test(arguments: [true, false])
    func damagedMissedAlertsDoNotFailTheState(isText: Bool) throws {
        let damage: Any = isText ? "text" : ["bellAt": "soon", "notification": 5]
        var state = Self.sampleState()
        state.sessions[1].missedAlerts = MissedAlerts(.bell, at: Date(timeIntervalSince1970: 7))
        var plist = try #require(try PropertyListSerialization.propertyList(from: PropertyListEncoder().encode(state), format: nil) as? [String: Any])
        var sessions = try #require(plist["sessions"] as? [[String: Any]])
        sessions[1]["missedAlerts"] = damage
        plist["sessions"] = sessions
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .binary, options: 0)
        state.sessions[1].missedAlerts = MissedAlerts()
        #expect(try PropertyListDecoder().decode(HostHandoffState.self, from: data) == state)
    }

    /// What a helper from before the field reads of a Session.
    private struct OlderState: Decodable {
        struct Session: Decodable {
            var id: UUID
            var pendingInput: Data
            var unclaimedDeadline: Date?
            var modes: OutputModeTracker
        }

        var stateVersion: Int
        var sessions: [Session]
    }

    @Test func anOlderHelperIgnoresThePasteField() throws {
        let state = Self.stateInsideAPaste()
        #expect(HostHandoffVersion.readable.contains(state.stateVersion) && state.stateVersion == 1)
        let decoded = try PropertyListDecoder().decode(OlderState.self, from: PropertyListEncoder().encode(state))
        #expect(decoded.stateVersion == 1)
        #expect(decoded.sessions[1].pendingInput == Data("ls\n".utf8))
    }

    @Test func rejectsForeignHelperPID() throws {
        let data = try HostHandoffEnvelope.encode(Self.sampleState(), helperPID: 1234)
        #expect(throws: HostHandoffEnvelope.DecodeError.foreignHelper(1234)) { try HostHandoffEnvelope.decode(data, expectedHelperPID: 4321) }
    }
}

nonisolated struct HostHandoffProbeReplyTests {
    @Test func parsesProbeOutput() {
        let line = HostHandoffProbeReply(handoffReadable: [1], handoffCurrent: 1, protocolVersion: 1, helperVersion: "0716.1").encodedLine()
        #expect(line == #"{"handoffCurrent":1,"handoffReadable":[1],"helperVersion":"0716.1","protocolVersion":1}"#)
        #expect(HostHandoffProbeReply.parse(Data((line + "\nextra\n").utf8)) == HostHandoffProbeReply(handoffReadable: [1], handoffCurrent: 1, protocolVersion: 1, helperVersion: "0716.1"))
    }

    @Test func garbageIsNoAnswer() {
        #expect(HostHandoffProbeReply.parse(Data("listening on co.sstools…\n".utf8)) == nil)
        #expect(HostHandoffProbeReply.parse(Data()) == nil)
    }

    @Test(arguments: [
        (1, [1], true),
        (2, [1], false),
        (1, [1, 2], true),
    ])
    func compatibilityRule(current: Int, readable: [Int], compatible: Bool) {
        let reply = HostHandoffProbeReply(handoffReadable: readable, handoffCurrent: readable.max() ?? 0, protocolVersion: 1, helperVersion: "x")
        #expect(reply.isCompatible(current: current) == compatible)
    }
}

nonisolated struct HostLaunchArgumentsTests {
    @Test func resumeWithFD() {
        #expect(HostLaunchArguments.parse(["/x/BattyHost", "--resume", "5"]) == .resume(fd: 5))
    }

    @Test func handoffVersions() {
        #expect(HostLaunchArguments.parse(["/x/BattyHost", "--handoff-versions"]) == .handoffVersions)
    }

    @Test func noArgumentsIsFresh() {
        #expect(HostLaunchArguments.parse(["/x/BattyHost"]) == .fresh)
    }

    @Test func malformedResumeIsFresh() {
        #expect(HostLaunchArguments.parse(["/x/BattyHost", "--resume"]) == .fresh)
        #expect(HostLaunchArguments.parse(["/x/BattyHost", "--resume", "two"]) == .fresh)
        #expect(HostLaunchArguments.parse(["/x/BattyHost", "--resume", "1"]) == .fresh)
    }
}
