// TopologyBackgroundPayload+Testing.swift

import BattyXPCCore

/// One of a background payload's two flat field groups, for comparing them.
nonisolated struct TopologyBackgroundValue: Equatable {
    let imagePath: String?
    let imageID: String?
    let imageName: String?
    let opacity: Int?
    let terminalOpacity: Int
}

nonisolated extension TopologyBackgroundPayload {
    var own: TopologyBackgroundValue? {
        ownTerminalOpacity.map { TopologyBackgroundValue(imagePath: ownImagePath, imageID: ownImageID, imageName: ownImageName, opacity: ownOpacity, terminalOpacity: $0) }
    }

    var effective: TopologyBackgroundValue? {
        effectiveTerminalOpacity.map { TopologyBackgroundValue(imagePath: effectiveImagePath, imageID: effectiveImageID, imageName: effectiveImageName, opacity: effectiveOpacity, terminalOpacity: $0) }
    }
}
