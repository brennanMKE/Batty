// AppBundleLocatorResolveTargetTests.swift

import BattyXPCCore
import Foundation
import Testing
@testable import batty

nonisolated struct AppBundleLocatorResolveTargetTests {

    private let applicationsURL = URL(fileURLWithPath: "/Applications/Batty Beta.app", isDirectory: true)
    private let betaBuildURL = URL(fileURLWithPath: "/private/var/empty/beta-build/Products/Batty Beta.app", isDirectory: true)
    private let derivedURL = URL(fileURLWithPath: "/private/var/empty/DerivedData/Batty Beta.app", isDirectory: true)

    @Test func differentRunningBundleOfTheVariantIsTargeted() throws {
        let result = AppBundleLocator.resolveTarget(resolve: { .success(betaBuildURL) }, runningBundleURLs: { [applicationsURL] })
        #expect(try result.get().path == "/Applications/Batty Beta.app")
    }

    @Test func resolvedBundleIsTargetedWhenNothingIsRunning() throws {
        let result = AppBundleLocator.resolveTarget(resolve: { .success(betaBuildURL) }, runningBundleURLs: { [] })
        #expect(try result.get().path == betaBuildURL.path)
    }

    @Test func resolutionFailureWithNothingRunningPassesExpectedBundleMissingThrough() {
        let failure = AppBundleLocator.Failure.expectedBundleMissing(expectedPath: "/Applications/Batty Beta.app", otherClaimants: ["/x/Batty Beta.app"])
        let result = AppBundleLocator.resolveTarget(resolve: { .failure(failure) }, runningBundleURLs: { [] })
        #expect(result == .failure(failure))
    }

    @Test func ambiguousRunningInstancesFailWithMultipleInstancesRunning() {
        let result = AppBundleLocator.resolveTarget(resolve: { .success(derivedURL) }, runningBundleURLs: { [applicationsURL, betaBuildURL] })
        #expect(result == .failure(.multipleInstancesRunning(resolvedPath: derivedURL.path, runningPaths: [applicationsURL.path, betaBuildURL.path])))
    }

    @Test func multipleInstancesDiagnosticNamesEveryPath() {
        let failure = AppBundleLocator.Failure.multipleInstancesRunning(resolvedPath: derivedURL.path, runningPaths: [applicationsURL.path, betaBuildURL.path])
        let message = failure.diagnosticMessage
        #expect(message.contains(derivedURL.path))
        #expect(message.contains(applicationsURL.path))
        #expect(message.contains(betaBuildURL.path))
    }

    @Test func symlinkedRunningPathMatchesTheResolvedBundle() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("ResolveTarget-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: root) }
        let real = root.appendingPathComponent("Real/Batty Beta.app", isDirectory: true)
        try fm.createDirectory(at: real, withIntermediateDirectories: true)
        let link = root.appendingPathComponent("Link.app")
        try fm.createSymbolicLink(at: link, withDestinationURL: real)
        let other = root.appendingPathComponent("Other/Batty Beta.app", isDirectory: true)
        try fm.createDirectory(at: other, withIntermediateDirectories: true)

        let result = AppBundleLocator.resolveTarget(resolve: { .success(link) }, runningBundleURLs: { [real, other] })
        #expect(try result.get().path == real.resolvingSymlinksInPath().standardizedFileURL.path)
    }
}
