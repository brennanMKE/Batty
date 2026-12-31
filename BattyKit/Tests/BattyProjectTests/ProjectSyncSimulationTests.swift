// ProjectSyncSimulationTests.swift

import Foundation
import Testing
@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport

/// Two and three Macs edit, rename, delete, recreate, share and unshare the
/// same Projects in a random order that each seed fixes, with clocks that
/// differ, Macs that sleep through many changes, and full disks. Few seeds, to
/// stay fast; raise the range by hand after a change to the merge.
@MainActor
struct ProjectSyncSimulationTests {
    /// Every Mac syncs around each of its changes, so iCloud refuses none. The
    /// others may be asleep for any number of them.
    @Test(arguments: [2, 3], 1...2)
    func macsThatSyncAroundEachChangeEndUpEqual(macs: Int, seed: Int) throws {
        let world = try SyncWorld(macs: macs, seed: seed, races: false)
        for _ in 0..<40 { try world.step() }
        try world.settleAndCheck()
        #expect(world.cloud.refusals == 0)
        for mac in world.macs {
            for (id, record) in world.cloud.records {
                let project = try #require(mac.store.project(id: id))
                // A copy that became local here and was edited since stays local.
                guard project.isShared else { continue }
                #expect(project.syncRecord(home: SyncedMac.home) == record, "seed \(seed), Mac \(mac.index)")
            }
        }
    }

    /// Macs change things without having seen each other's changes, and iCloud
    /// refuses the later write. A Mac may then keep its newer version (#1216),
    /// but only with iCloud's in its history.
    @Test(arguments: [2, 3], 1...2)
    func changesThatCrossLeaveATraceAndNoLoop(macs: Int, seed: Int) throws {
        let world = try SyncWorld(macs: macs, seed: seed, races: true)
        for _ in 0..<40 { try world.step() }
        try world.settleAndCheck()
    }
}

/// iCloud's server. A write made from another version than the server's is
/// refused, and the writer gets the server's value.
@MainActor
private final class SimulatedCloud {
    var values: [String: (version: Int, data: Data?)] = [:]
    var refusals = 0

    var records: [UUID: ProjectSyncRecord] {
        var result: [UUID: ProjectSyncRecord] = [:]
        for (key, value) in values {
            guard let data = value.data, let id = ICloudKeyValueProjectSyncBackend.projectID(fromKey: key),
                  case .record(let record)? = ICloudKeyValueProjectSyncBackend.decode(data, id: id) else { continue }
            result[id] = record
        }
        return result
    }
}

/// One Mac's copy of iCloud's values.
@MainActor
private final class SimulatedKeyValueStore: KeyValueStoring {
    private var values: [String: Data] = [:]
    private var versions: [String: Int] = [:]
    private var unsent: Set<String> = []
    private(set) var writes = 0

    var dictionaryRepresentation: [String: Any] { values }
    func data(forKey key: String) -> Data? { values[key] }
    func set(_ data: Data, forKey key: String) {
        values[key] = data
        unsent.insert(key)
        writes += 1
    }
    func removeObject(forKey key: String) {
        values[key] = nil
        unsent.insert(key)
        writes += 1
    }
    func synchronize() -> Bool { true }

    /// Sends, then receives. Returns the keys the server changed here.
    func exchange(with cloud: SimulatedCloud) -> [String] {
        for key in unsent.sorted() {
            let server = cloud.values[key]?.version ?? 0
            if server == versions[key] ?? 0 {
                cloud.values[key] = (server + 1, values[key])
                versions[key] = server + 1
            } else {
                cloud.refusals += 1
            }
        }
        unsent = []
        var changed: [String] = []
        for (key, server) in cloud.values where versions[key] != server.version {
            versions[key] = server.version
            values[key] = server.data
            changed.append(key)
        }
        return changed.sorted()
    }
}

@MainActor
private final class SimulatedMac {
    let index: Int
    let files: ProjectsFolderFixture
    let keyValues = SimulatedKeyValueStore()
    let store: ProjectStore
    private let center = NotificationCenter()
    private let clock: Clock

    private final class Clock {
        var now: Date
        init(_ now: Date) { self.now = now }
    }

    init(index: Int, clockOffset: TimeInterval) throws {
        self.index = index
        files = try ProjectsFolderFixture()
        let clock = Clock(SyncedMac.start.addingTimeInterval(clockOffset))
        self.clock = clock
        let backend = ICloudKeyValueProjectSyncBackend(
            store: keyValues, notificationCenter: center, clock: { clock.now }, hasEntitlement: { true }, hasAccount: { true })
        // Prime steps, so two slow clocks don't give two edits one date.
        store = ProjectStore(fileURL: files.file, clock: { clock.now }, backend: backend, home: SyncedMac.home, stampStep: [7, 11, 13][index])
    }

    func pass(_ seconds: TimeInterval) { clock.now += seconds }

    func setWritable(_ writable: Bool) throws {
        try FileManager.default.setAttributes([.posixPermissions: writable ? 0o700 : 0o500], ofItemAtPath: files.folder.path)
    }

    func receive(from cloud: SimulatedCloud) {
        let changed = keyValues.exchange(with: cloud)
        guard !changed.isEmpty else { return }
        center.post(
            name: NSUbiquitousKeyValueStore.didChangeExternallyNotification, object: keyValues,
            userInfo: [NSUbiquitousKeyValueStoreChangeReasonKey: NSNumber(value: NSUbiquitousKeyValueStoreServerChange),
                       NSUbiquitousKeyValueStoreChangedKeysKey: changed])
    }

    func sync(with cloud: SimulatedCloud) {
        receive(from: cloud)
        store.mergeRemote()
    }

    func holds(_ marker: String) -> Bool {
        store.projects.contains { $0.rootPath.hasSuffix(marker) || $0.customColorHex == marker }
            || ((try? String(contentsOf: files.historyFile, encoding: .utf8))?.contains(marker) ?? false)
    }
}

@MainActor
private final class SyncWorld {
    let cloud = SimulatedCloud()
    let macs: [SimulatedMac]
    private let seed: Int
    private let races: Bool
    private var random: SeededGenerator
    private var made = 0
    /// Values a user gave a Project, each used once.
    private var markers: Set<String> = []
    /// The ones a user replaced or deleted while seeing them.
    private var replacedByTheUser: Set<String> = []

    init(macs count: Int, seed: Int, races: Bool) throws {
        self.seed = seed
        self.races = races
        random = SeededGenerator(state: UInt64(seed * 1_000 + count))
        macs = try (0..<count).map { try SimulatedMac(index: $0, clockOffset: [0, -400, 250][$0]) }
    }

    private func marker() -> Int {
        made += 1
        return made
    }

    private func id() -> UUID {
        let bytes = (0..<16).map { _ in UInt8.random(in: 0 ... .max, using: &random) }
        return bytes.withUnsafeBytes { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) }
    }

    private func folder() -> String { "/tmp/v\(String(format: "%05d", marker()))" }
    private func color() -> String { "#A" + String(format: "%05d", marker()) }

    func step() throws {
        for mac in macs { mac.pass(.random(in: 0...20, using: &random)) }
        let mac = macs.randomElement(using: &random)!
        if races {
            // Only what iCloud brings, the merge as well, or neither.
            switch Int.random(in: 0..<4, using: &random) {
            case 0: mac.sync(with: cloud)
            case 1: mac.receive(from: cloud)
            default: break
            }
        } else {
            mac.sync(with: cloud)
        }
        let diskIsFull = Int.random(in: 0..<10, using: &random) == 0
        if diskIsFull { try mac.setWritable(false) }
        let writes = mac.keyValues.writes
        let before = mac.store.projects
        do {
            try change(mac)
            if diskIsFull { #expect(mac.store.projects == before) }
        } catch {
            #expect(mac.keyValues.writes == writes, "seed \(seed): a refused change was sent")
        }
        if diskIsFull {
            if races { mac.sync(with: cloud) }
            try mac.setWritable(true)
        }
        if !races { mac.sync(with: cloud) }
        try checkNames(mac)
    }

    private func change(_ mac: SimulatedMac) throws {
        let names = ["Foo", "foo", "Foo 2", "Bar", "Baz"]
        let project = mac.store.projects.randomElement(using: &random)
        let action = Int.random(in: 0..<12, using: &random)
        guard let project, action > 1 else {
            let new = Project(
                id: id(),
                name: names.randomElement(using: &random)!, rootPath: folder(),
                isShared: Int.random(in: 0..<4, using: &random) > 0, customColorHex: color())
            try mac.store.upsert(new)
            markers.formUnion([Self.mark(new.rootPath), new.customColorHex!])
            return
        }
        var edited = project
        switch action {
        case 2:
            try mac.store.delete(id: project.id)
            replacedByTheUser.formUnion([Self.mark(project.rootPath), project.customColorHex!])
        case 3:
            try mac.store.setShared(id: project.id, !project.isShared)
        case 4, 5:
            edited.name = names.randomElement(using: &random)!
            try mac.store.upsert(edited)
        case 6, 7, 8:
            edited.rootPath = folder()
            try mac.store.upsert(edited)
            markers.insert(Self.mark(edited.rootPath))
            replacedByTheUser.insert(Self.mark(project.rootPath))
        default:
            edited = Self.recolored(edited, color())
            try mac.store.upsert(edited)
            markers.insert(edited.customColorHex!)
            replacedByTheUser.insert(project.customColorHex!)
        }
    }

    private static func mark(_ path: String) -> String { String(path.suffix(6)) }

    private static func recolored(_ project: Project, _ hex: String) -> Project {
        var result = project
        let look = Project(name: "", rootPath: "", customColorHex: hex)
        result.color = look.color
        result.customColorHex = look.customColorHex
        return result
    }

    private func checkNames(_ mac: SimulatedMac) throws {
        let names = mac.store.projects.map { $0.name.lowercased() }
        #expect(Set(names).count == names.count, "seed \(seed), Mac \(mac.index): \(names)")
    }

    /// Lets every change arrive, then checks what must hold.
    func settleAndCheck() throws {
        for _ in 0..<2 { for mac in macs { mac.sync(with: cloud) } }
        let writes = macs.map(\.keyValues.writes), files = macs.map { try? Data(contentsOf: $0.files.file) }
        for _ in 0..<3 { for mac in macs { mac.sync(with: cloud) } }
        #expect(macs.map(\.keyValues.writes) == writes, "seed \(seed): a merge publishes")
        #expect(macs.map { try? Data(contentsOf: $0.files.file) } == files, "seed \(seed): the lists never settle")

        let records = cloud.records
        for mac in macs {
            try checkNames(mac)
            #expect(mac.files.store().projects == mac.store.projects, "seed \(seed): the file differs from the list")
            for project in mac.store.projects where project.isShared {
                #expect(records[project.id] != nil, "seed \(seed), Mac \(mac.index): Shared here and not in iCloud")
            }
            for (id, record) in records {
                let project = try #require(mac.store.project(id: id), "seed \(seed), Mac \(mac.index): missing")
                if project.syncRecord(home: SyncedMac.home) == record { continue }
                #expect(Date.isLater(project.modifiedAt, than: record.modifiedAt), "seed \(seed), Mac \(mac.index): an older version stays")
            }
        }
        let lost = markers.subtracting(replacedByTheUser).filter { marker in !macs.contains { $0.holds(marker) } }
        #expect(lost.isEmpty, "seed \(seed): lost without a trace")
    }
}

private struct SeededGenerator: RandomNumberGenerator {
    var state: UInt64
    /// SplitMix64.
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
