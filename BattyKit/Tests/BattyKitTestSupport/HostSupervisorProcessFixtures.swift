// HostSupervisorProcessFixtures.swift

@testable import BattyKit
import BattyHostCore
import Darwin
import Foundation
import HostProtocol
import PTYShim

nonisolated enum HostSupervisorProcessFixtures {
    /// Registers each shell with the signal audit, which owns its own group.
    final class AuditedSpawner: PTYSpawner, @unchecked Sendable {
        func spawn(_ spec: SpawnSpec, xpixel: UInt16, ypixel: UInt16) throws -> SpawnedChild {
            let child = try ShimPTYSpawner().spawn(spec, xpixel: xpixel, ypixel: ypixel)
            SpawnedProcessRegistry.register(child.pid, ownGroup: true)
            return child
        }
    }
}
