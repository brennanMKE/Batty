// StorageMountWatcher.swift

import DiskArbitration
import Foundation
import OSLog

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "StorageMountWatcher")

/// Says that volumes may have been mounted, ejected or renamed.
@MainActor
protocol StorageMountWatching: AnyObject {
    /// `onChange` may also come when nothing the view shows has changed, many
    /// times in a row, and after `stop()` when it was already on its way.
    func start(onChange: @escaping @MainActor () -> Void)
    func stop()
}

/// Watches through DiskArbitration, which neither opens nor reads anything on a
/// volume. No approval callbacks: with one, Batty could hold up an eject.
@MainActor
final class DiskArbitrationMountWatcher: StorageMountWatching {
    /// Registering asks `diskarbitrationd`, which may keep the caller waiting,
    /// so it never happens on the main thread. One queue for all Storage Panes:
    /// a daemon that hangs holds one thread.
    private nonisolated static let queue = DispatchQueue(label: "co.sstools.Batty.StorageMountWatcher", qos: .utility)

    private var registration: Registration?

    func start(onChange: @escaping @MainActor () -> Void) {
        stop()
        let registration = Registration(onChange: onChange)
        self.registration = registration
        Self.queue.async { registration.register(on: Self.queue) }
    }

    func stop() {
        guard let registration else { return }
        self.registration = nil
        Self.queue.async { registration.unregister() }
    }

    deinit {
        guard let registration else { return }
        Self.queue.async { registration.unregister() }
    }

    /// The callbacks' context. DiskArbitration doesn't retain it, so it holds
    /// itself from `register` to `unregister`. Both, and every callback, run on
    /// the one serial queue, so none can be running when it lets go.
    private nonisolated final class Registration: @unchecked Sendable {
        private static let appeared: DADiskAppearedCallback = { _, context in Registration.changed(context) }
        private static let disappeared: DADiskDisappearedCallback = { _, context in Registration.changed(context) }
        private static let described: DADiskDescriptionChangedCallback = { _, _, context in Registration.changed(context) }

        private let onChange: @MainActor () -> Void
        private var session: DASession?

        init(onChange: @escaping @MainActor () -> Void) {
            self.onChange = onChange
        }

        func register(on queue: DispatchQueue) {
            guard let session = DASessionCreate(kCFAllocatorDefault) else {
                logger.error("no DiskArbitration session; volumes update only at the regular refresh")
                return
            }
            self.session = session
            let context = Unmanaged.passRetained(self).toOpaque()
            // A mount, an unmount and a rename change the description of a disk
            // that is already there.
            let watched = [kDADiskDescriptionVolumePathKey, kDADiskDescriptionVolumeNameKey] as CFArray
            DARegisterDiskAppearedCallback(session, nil, Self.appeared, context)
            DARegisterDiskDisappearedCallback(session, nil, Self.disappeared, context)
            DARegisterDiskDescriptionChangedCallback(session, nil, watched, Self.described, context)
            DASessionSetDispatchQueue(session, queue)
        }

        func unregister() {
            guard let session else { return }
            self.session = nil
            let context = Unmanaged.passUnretained(self)
            DAUnregisterCallback(session, unsafeBitCast(Self.appeared, to: UnsafeMutableRawPointer.self), context.toOpaque())
            DAUnregisterCallback(session, unsafeBitCast(Self.disappeared, to: UnsafeMutableRawPointer.self), context.toOpaque())
            DAUnregisterCallback(session, unsafeBitCast(Self.described, to: UnsafeMutableRawPointer.self), context.toOpaque())
            DASessionSetDispatchQueue(session, nil)
            context.release()
        }

        private static func changed(_ context: UnsafeMutableRawPointer?) {
            guard let context else { return }
            let onChange = Unmanaged<Registration>.fromOpaque(context).takeUnretainedValue().onChange
            Task { @MainActor in onChange() }
        }
    }
}
