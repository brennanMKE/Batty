// PromptLedger.swift

import BelfryProtocol

/// The permission prompts that one server has told of and that aren't gone. A
/// prompt is new only once: an id stays known, whatever the user did with its
/// entry, until the server says that the prompt is gone.
nonisolated struct PromptLedger {
    /// What one snapshot adds to what was known.
    struct Change: Equatable {
        var new: [PermissionPrompt] = []
        var changed: [PermissionPrompt] = []
        /// Known ones that lost an unread entry while the server wasn't followed.
        var returned: [PermissionPrompt] = []
        var gone: Set<String> = []

        var isEmpty: Bool { new.isEmpty && changed.isEmpty && returned.isEmpty && gone.isEmpty }
    }

    /// A server that never says that a prompt is gone can't fill the memory.
    /// Further ones are left out, so that none is ever taken for new twice.
    static let limit = 256

    private(set) var prompts: [String: PermissionPrompt] = [:]
    private var withoutEntry: Set<String> = []

    mutating func take(_ snapshot: PromptsSnapshot) -> Change {
        var change = Change()
        var seen: Set<String> = []
        let listed = snapshot.prompts.prefix(PromptsService.maxPrompts).filter { PromptsService.isValidID($0.id) && seen.insert($0.id).inserted }
        if snapshot.missingMeansCleared, snapshot.prompts.count <= PromptsService.maxPrompts {
            change.gone = Set(prompts.keys).subtracting(seen)
            for id in change.gone { prompts[id] = nil }
            withoutEntry.subtract(change.gone)
        }
        for prompt in listed {
            guard let known = prompts[prompt.id] else {
                guard prompts.count < Self.limit else { continue }
                prompts[prompt.id] = prompt
                change.new.append(prompt)
                continue
            }
            prompts[prompt.id] = prompt
            if withoutEntry.remove(prompt.id) != nil {
                change.returned.append(prompt)
            } else if known != prompt {
                change.changed.append(prompt)
            }
        }
        return change
    }

    /// The server is no longer followed, which took these unread entries away.
    mutating func leave(unread: Set<String>) {
        withoutEntry.formUnion(unread.filter { prompts[$0] != nil })
    }
}
