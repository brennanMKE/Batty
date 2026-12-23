// UpdateSettingsModelTests.swift

import Testing
@testable import BattyKit

@MainActor
struct UpdateSettingsModelTests {
    /// Sparkle's rules: the install choice stays saved but reads false, and
    /// can't be set, while checks are off.
    private final class FakeSource: UpdateSettingsSource {
        enum Write: Equatable { case checks(Bool), installs(Bool) }

        private(set) var writes: [Write] = []
        private var checks: Bool
        private var savedInstall: Bool
        private var onChange: (@MainActor () -> Void)?

        init(checks: Bool = true, installs: Bool = false) {
            self.checks = checks
            savedInstall = installs
        }

        var checksAutomatically: Bool {
            get { checks }
            set {
                writes.append(.checks(newValue))
                checks = newValue
                onChange?()
            }
        }

        var installsAutomatically: Bool {
            get { allowsAutomaticInstall && savedInstall }
            set {
                writes.append(.installs(newValue))
                guard allowsAutomaticInstall else { return }
                savedInstall = newValue
                onChange?()
            }
        }

        var allowsAutomaticInstall: Bool { checks }

        func observe(_ onChange: @escaping @MainActor () -> Void) { self.onChange = onChange }

        func changeOutside(checks: Bool? = nil, installs: Bool? = nil) {
            if let checks { self.checks = checks }
            if let installs { savedInstall = installs }
            onChange?()
        }
    }

    private func values(_ model: UpdateSettingsModel) -> [Bool] {
        [model.checksAutomatically, model.installsAutomatically, model.allowsAutomaticInstall]
    }

    @Test func buildingAndReadingWritesNothing() {
        for source in [FakeSource(), FakeSource(checks: false, installs: true), FakeSource(installs: true)] {
            _ = values(UpdateSettingsModel(source: source))
            #expect(source.writes.isEmpty)
        }
    }

    @Test func untouchedSettingsReadChecksOnAndInstallOff() {
        #expect(values(UpdateSettingsModel(source: FakeSource())) == [true, false, true])
    }

    @Test func turningChecksOffAndOnReachesTheUpdaterEachTime() {
        let source = FakeSource()
        let model = UpdateSettingsModel(source: source)
        model.setChecksAutomatically(false)
        #expect(!model.checksAutomatically)
        model.setChecksAutomatically(true)
        #expect(model.checksAutomatically)
        #expect(source.writes == [.checks(false), .checks(true)])
    }

    @Test func settingTheSameValueWritesNothing() {
        let source = FakeSource(installs: true)
        let model = UpdateSettingsModel(source: source)
        model.setChecksAutomatically(true)
        model.setInstallsAutomatically(true)
        #expect(source.writes.isEmpty)
    }

    @Test func aSavedOffIsStillOffInANewModel() {
        let source = FakeSource(checks: false)
        #expect(!UpdateSettingsModel(source: source).checksAutomatically)
        #expect(!UpdateSettingsModel(source: source).checksAutomatically)
        #expect(source.writes.isEmpty)
    }

    @Test func aChangeMadeOutsideIsReflected() {
        let source = FakeSource()
        let model = UpdateSettingsModel(source: source)
        source.changeOutside(installs: true)
        #expect(values(model) == [true, true, true])
        source.changeOutside(checks: false)
        #expect(values(model) == [false, false, false])
        source.changeOutside(checks: true, installs: false)
        #expect(values(model) == [true, false, true])
        #expect(source.writes.isEmpty)
    }

    @Test func automaticInstallIsUnavailableWhileChecksAreOff() {
        let source = FakeSource(checks: false)
        let model = UpdateSettingsModel(source: source)
        #expect(!model.allowsAutomaticInstall)
        model.setInstallsAutomatically(true)
        #expect(!model.installsAutomatically)
        #expect(source.writes.isEmpty)
    }

    @Test func turningChecksBackOnRestoresTheInstallChoice() {
        let model = UpdateSettingsModel(source: FakeSource())
        model.setInstallsAutomatically(true)
        #expect(model.installsAutomatically)
        model.setChecksAutomatically(false)
        #expect(!model.installsAutomatically)
        model.setChecksAutomatically(true)
        #expect(model.installsAutomatically)
    }

    private func offer(hasFeedURL: Bool, backend: SparkleAutoConfirm.Backend) -> (model: UpdateSettingsModel?, sourcesMade: Int) {
        var made = 0
        func makeSource() -> FakeSource {
            made += 1
            return FakeSource()
        }
        let model = UpdateSettingsModel.offered(hasFeedURL: hasFeedURL, backend: backend, source: makeSource())
        return (model, made)
    }

    @Test func aFeedOffersTheSettings() {
        let offer = offer(hasFeedURL: true, backend: .standard)
        #expect(offer.model != nil)
        #expect(offer.sourcesMade == 1)
    }

    @Test func noFeedOffersNoSettings() {
        let offer = offer(hasFeedURL: false, backend: .standard)
        #expect(offer.model == nil)
        #expect(offer.sourcesMade == 0)
    }

    @Test func theAutoConfirmHookOffersNoSettings() {
        for mode in [SparkleAutoConfirm.Mode.installAndRelaunch, .installOnQuit] {
            let offer = offer(hasFeedURL: true, backend: .headless(mode))
            #expect(offer.model == nil)
            #expect(offer.sourcesMade == 0)
        }
    }
}
