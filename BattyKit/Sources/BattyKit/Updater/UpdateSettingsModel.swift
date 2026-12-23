// UpdateSettingsModel.swift

import Foundation
import Observation

/// Where the update settings live. In the app that is only Sparkle: a second
/// copy in Batty's defaults would drift from the checkbox in Sparkle's window.
@MainActor
protocol UpdateSettingsSource: AnyObject {
    var checksAutomatically: Bool { get set }
    /// Reads false, and ignores a write, while `allowsAutomaticInstall` is
    /// false.
    var installsAutomatically: Bool { get set }
    var allowsAutomaticInstall: Bool { get }
    /// `onChange` runs after any of the three changes, whoever changed it.
    func observe(_ onChange: @escaping @MainActor () -> Void)
}

/// Settings › General › Updates (#1030). Only the two setters write to the
/// source; building or reading the model never does, because Sparkle keeps a
/// written value as the user's choice.
@MainActor
@Observable
final class UpdateSettingsModel {
    private(set) var checksAutomatically: Bool
    private(set) var installsAutomatically: Bool
    private(set) var allowsAutomaticInstall: Bool
    @ObservationIgnored private let source: any UpdateSettingsSource

    init(source: any UpdateSettingsSource) {
        self.source = source
        checksAutomatically = source.checksAutomatically
        installsAutomatically = source.installsAutomatically
        allowsAutomaticInstall = source.allowsAutomaticInstall
        source.observe { [weak self] in self?.refresh() }
    }

    /// Nil without a feed, and for the headless Beta updater, which refuses
    /// scheduled checks. `source` is then never made.
    static func offered(
        hasFeedURL: Bool,
        backend: SparkleAutoConfirm.Backend,
        source: @autoclosure () -> any UpdateSettingsSource
    ) -> UpdateSettingsModel? {
        guard hasFeedURL, backend == .standard else { return nil }
        return UpdateSettingsModel(source: source())
    }

    func setChecksAutomatically(_ on: Bool) {
        guard on != checksAutomatically else { return }
        source.checksAutomatically = on
        refresh()
    }

    func setInstallsAutomatically(_ on: Bool) {
        guard allowsAutomaticInstall, on != installsAutomatically else { return }
        source.installsAutomatically = on
        refresh()
    }

    private func refresh() {
        checksAutomatically = source.checksAutomatically
        installsAutomatically = source.installsAutomatically
        allowsAutomaticInstall = source.allowsAutomaticInstall
    }
}
