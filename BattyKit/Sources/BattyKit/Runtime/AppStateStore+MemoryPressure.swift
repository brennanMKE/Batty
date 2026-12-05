// AppStateStore+MemoryPressure.swift

import Foundation

extension AppStateStore {
    /// Drops the in-memory picker thumbnails, which are decoded again from
    /// files on disk when next shown. Never touches user-visible state.
    @discardableResult
    func releaseMemoryForPressure() -> Task<Void, Never> {
        let model = backgroundImages
        return Task {
            await model.thumbnailer.removeAllMemos()
            await model.hosted.thumbnails.removeAllMemos()
        }
    }
}
