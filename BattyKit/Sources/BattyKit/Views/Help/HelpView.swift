// HelpView.swift

import SwiftUI
import BattyXPCCore

public struct HelpView: View {
    private let sections: [HelpSection]
    @State private var selection: HelpSection.ID
    @State private var contentCache: [String: Result<String, Error>] = [:]

    public init(featureFlags: FeatureFlags) {
        let sections = HelpCatalog.sections(flags: featureFlags)
        self.sections = sections
        _selection = State(initialValue: HelpRequest.initialSelection(sections: sections, requested: HelpRequest.shared.sectionID))
    }

    public var body: some View {
        NavigationSplitView {
            HelpSidebarView(sections: sections, selection: $selection)
        } detail: {
            detail
        }
        .task(id: selection) {
            await loadIfNeeded(selection)
        }
        // `serial` changes only from a Learn More click, so this write follows
        // an event, not a layout or focus change.
        .onChange(of: HelpRequest.shared.serial) {
            if let id = HelpRequest.shared.sectionID, sections.contains(where: { $0.id == id }) {
                selection = id
            }
        }
    }

    @ViewBuilder
    private var detail: some View {
        Group {
            if let result = contentCache[selection] {
                switch result {
                case .success(let text):
                    HelpSuccessPaneView(text: text)
                case .failure(let error):
                    HelpErrorPaneView(
                        error: error,
                        sectionTitle: sectionTitle(for: selection)
                    )
                }
            } else {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .navigationSplitViewColumnWidth(min: 480, ideal: 540)
    }

    private func sectionTitle(for id: HelpSection.ID) -> String {
        sections.first(where: { $0.id == id })?.title ?? id
    }

    private func loadIfNeeded(_ id: HelpSection.ID) async {
        if contentCache[id] != nil { return }
        guard let section = sections.first(where: { $0.id == id }) else { return }
        contentCache[id] = readMarkdown(for: section)
    }

    private func readMarkdown(for section: HelpSection) -> Result<String, Error> {
        guard let url = Bundle.module.url(
            forResource: section.resourceName,
            withExtension: "md",
            subdirectory: "Help"
        ) else {
            return .failure(HelpLoadError.resourceMissing(section.resourceName))
        }
        do {
            let text = try String(contentsOf: url, encoding: .utf8)
            return .success(text)
        } catch {
            return .failure(error)
        }
    }
}
