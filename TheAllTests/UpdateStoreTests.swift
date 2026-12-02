import XCTest
import Sparkle
@testable import TheAll

@MainActor
final class ReleaseHighlightsTests: XCTestCase {
    private func manifest(_ version: String) -> Data {
        Data("""
        {"version":"\(version)","locales":{
          "en":{"title":"What's new","dismiss":"OK","items":["A","B"],"macos":["C","D"]},
          "zh-Hans":{"title":"本次更新","dismiss":"知道了","items":["更新一"]}}}
        """.utf8)
    }

    func testUpgradeAppearsOnceAcrossWindowsAndRelaunches() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        func launch(_ version: String, existing: Bool = true) -> ReleaseHighlights {
            ReleaseHighlights(version: version, defaults: defaults, hasPreviousWorkspaces: existing)
        }

        let fresh = launch("0.1.9", existing: false)
        XCTAssertNil(fresh.take(language: "en", manifest: { self.manifest("0.1.9") }))
        XCTAssertNil(launch("0.1.9").take(language: "en", manifest: { self.manifest("0.1.9") }))
        let upgrade = launch("0.1.10")
        let otherWindow = launch("0.1.10")
        let notes = upgrade.take(language: "fr", manifest: { self.manifest("0.1.10") })
        XCTAssertEqual(notes?.bullets, ["A", "B", "C"])
        XCTAssertEqual(notes?.dismiss, "OK")
        XCTAssertNil(otherWindow.take(language: "fr", manifest: { self.manifest("0.1.10") }))
        XCTAssertNil(launch("0.1.8").take(language: "fr", manifest: { self.manifest("0.1.8") }))
        XCTAssertNil(launch("0.1.10").take(language: "fr", manifest: { self.manifest("0.1.10") }))
        XCTAssertEqual(launch("0.2.0").take(language: "zh_CN", manifest: { self.manifest("0.2.0") })?.bullets, ["更新一"])
    }

    func testLegacyInstallOnlyConsumesNotesForTheInstalledVersion() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let legacy = ReleaseHighlights(version: "1.0.0", defaults: defaults, hasPreviousWorkspaces: true)
        XCTAssertNil(legacy.take(language: "en", manifest: { nil }))
        XCTAssertNil(legacy.take(language: "en", manifest: { Data("bad".utf8) }))
        XCTAssertNil(legacy.take(language: "en", manifest: { self.manifest("0.9.0") }))
        XCTAssertEqual(legacy.take(language: "zh-Hans", manifest: { self.manifest("1.0.0") })?.title, "本次更新")
        XCTAssertNil(legacy.take(language: "en", manifest: { self.manifest("1.0.0") }))
    }
}

final class UpdateStoreTests: XCTestCase {

    func testDefaultStateIsIdle() {
        let s = UpdateStore(currentVersion: "0.1.0")
        XCTAssertEqual(s.state, .idle)
    }

    func testCurrentVersionIsStoredVerbatim() {
        let s = UpdateStore(currentVersion: "1.2.3")
        XCTAssertEqual(s.currentVersion, "1.2.3")
    }

    func testHasUpdateFalseWhenIdle() {
        let s = UpdateStore(currentVersion: "0.1.0")
        XCTAssertFalse(s.hasUpdate)
    }

    func testHasUpdateTrueWhenUpdateAvailable() {
        let s = UpdateStore(currentVersion: "0.1.0")
        s.setUpdateAvailable(version: "0.2.0", releaseNotes: "fix bug")
        XCTAssertTrue(s.hasUpdate)
        XCTAssertEqual(s.state, .updateAvailable(version: "0.2.0", releaseNotes: "fix bug"))
    }

    func testHasUpdateTrueWhileDownloading() {
        let s = UpdateStore(currentVersion: "0.1.0")
        s.setUpdateAvailable(version: "0.2.0", releaseNotes: nil)
        s.setDownloading(progress: 0.3)
        XCTAssertTrue(s.hasUpdate)
        XCTAssertEqual(s.state, .downloading(progress: 0.3))
    }

    func testHasUpdateFalseAfterUpToDate() {
        let s = UpdateStore(currentVersion: "0.1.0")
        s.setChecking()
        s.setUpToDate()
        XCTAssertFalse(s.hasUpdate)
        XCTAssertEqual(s.state, .upToDate)
    }

    func testErrorState() {
        let s = UpdateStore(currentVersion: "0.1.0")
        s.setError("Network error")
        XCTAssertEqual(s.state, .error("Network error"))
        XCTAssertFalse(s.hasUpdate)
    }

    func testResetToIdle() {
        let s = UpdateStore(currentVersion: "0.1.0")
        s.setUpdateAvailable(version: "0.2.0", releaseNotes: nil)
        s.resetToIdle()
        XCTAssertEqual(s.state, .idle)
    }

    func testProgressMonotonicAccepted() {
        let s = UpdateStore(currentVersion: "0.1.0")
        s.setDownloading(progress: 0.1)
        s.setDownloading(progress: 0.5)
        s.setDownloading(progress: 1.0)
        XCTAssertEqual(s.state, .downloading(progress: 1.0))
    }

    func testHasUpdateTrueWhenReadyToInstall() {
        let s = UpdateStore(currentVersion: "0.1.0")
        s.setReadyToInstall()
        XCTAssertTrue(s.hasUpdate)
        XCTAssertEqual(s.state, .readyToInstall)
    }

    @MainActor func testSparkleBridgeIsInactiveInTestHost() {
        // Both configurations compile the real driver; tests never start a live updater.
        XCTAssertFalse(SparkleBridge.shared.isActive)
    }
}

@MainActor
final class UpdateLifecycleTests: XCTestCase {
    private func makeDriver(_ store: UpdateStore, allowsInstall: Bool = true,
                            busy: @escaping () -> Bool = { false }, flush: @escaping () throws -> Void = {}) -> UpdateUserDriver {
        UpdateUserDriver(store: store, canInstall: { allowsInstall }, isBusy: busy, flush: flush)
    }

    func testSharedStoreAndChecksAreSingleFlight() {
        XCTAssertTrue(UpdateStore.shared === UpdateStore.shared)
        let store = UpdateStore(currentVersion: "0.1.6")
        XCTAssertTrue(store.beginCheck())
        XCTAssertFalse(store.beginCheck())
        store.setUpdateAvailable(version: "0.1.7", releaseNotes: nil)
        XCTAssertFalse(store.beginCheck())
        store.setDownloading(progress: .nan)
        XCTAssertEqual(store.state, .downloading(progress: 0))
        XCTAssertFalse(store.beginCheck())
        store.setWaitingToInstall()
        XCTAssertTrue(store.hasUpdate)
        XCTAssertFalse(store.beginCheck())
        store.setError("offline")
        XCTAssertTrue(store.showsSidebarNotice)
        XCTAssertTrue(store.beginCheck())
    }

    func testDownloadedUpdateWaitsForAllTasksAndFlushesBeforeInstallingOnce() {
        let store = UpdateStore(currentVersion: "0.1.6")
        var busy = true
        var events: [String] = []
        let driver = makeDriver(store, busy: { busy }, flush: {
            XCTAssertTrue(store.blocksNewMessages)
            events.append("flush")
        })
        driver.offer(version: "0.1.7", notes: "Changes") { _ in events.append("download") }
        driver.userRequestedDownloadAndInstall()
        driver.userRequestedDownloadAndInstall()
        XCTAssertEqual(events, ["download"])
        driver.showReady { choice in
            XCTAssertEqual(choice, .install)
            events.append("install")
        }
        XCTAssertEqual(store.state, .waitingToInstall)
        XCTAssertFalse(store.blocksNewMessages)
        driver.installation.continueWhenIdle()
        XCTAssertEqual(events, ["download"])
        busy = false
        driver.installation.continueWhenIdle()
        driver.installation.continueWhenIdle()
        XCTAssertEqual(events, ["download", "flush", "install"])
        XCTAssertEqual(store.state, .installing)
    }

    func testWaitingWatcherInstallsAfterTheTaskFinishes() async throws {
        let store = UpdateStore(currentVersion: "0.1.6")
        var busy = true
        var installed = false
        let coordinator = UpdateInstallCoordinator(store: store, isBusy: { busy }, flush: {})
        coordinator.ready(install: { installed = true }, cancel: { XCTFail("Unexpected cancellation") })
        busy = false
        try await Task.sleep(nanoseconds: 700_000_000)
        XCTAssertTrue(installed)
        XCTAssertEqual(store.state, .installing)
    }

    func testCancelWaitingResolvesSparkleWithSkipAndNeverRestarts() {
        let store = UpdateStore(currentVersion: "0.1.6")
        var busy = true
        let driver = makeDriver(store, busy: { busy }, flush: { XCTFail("Cancelled update must not flush for installation") })
        driver.offer(version: "0.1.7", notes: nil) { _ in }
        driver.userRequestedDownloadAndInstall()
        var replies: [SPUUserUpdateChoice] = []
        driver.showReady { replies.append($0) }
        driver.cancel()
        busy = false
        driver.installation.continueWhenIdle()
        XCTAssertEqual(replies, [.skip])
        XCTAssertEqual(store.state, .idle)
    }

    func testCancelledDownloadCannotInstallFromLateCallback() {
        let store = UpdateStore(currentVersion: "0.1.6")
        let driver = makeDriver(store)
        driver.offer(version: "0.1.7", notes: nil) { _ in }
        driver.userRequestedDownloadAndInstall()
        var cancellationCount = 0
        driver.showDownloadInitiated { cancellationCount += 1 }
        XCTAssertTrue(store.canCancelDownload)
        driver.cancel(); driver.cancel()
        XCTAssertEqual(cancellationCount, 1)
        driver.showReady { XCTAssertEqual($0, .skip) }
        XCTAssertEqual(store.state, .idle)
        driver.prepareForCheck()
        driver.recordCycleError(URLError(.notConnectedToInternet))
        guard case .error = store.state else { return XCTFail("Retry failures must remain visible") }
    }

    func testDevelopmentBuildAndUnsolicitedReadyNeverInstall() {
        let store = UpdateStore(currentVersion: "0.1.6")
        let driver = makeDriver(store, allowsInstall: false)
        var replyCount = 0
        driver.offer(version: "0.1.7", notes: nil) { _ in replyCount += 1 }
        driver.userRequestedDownloadAndInstall()
        XCTAssertEqual(replyCount, 0)
        driver.showReady { XCTAssertEqual($0, .skip) }
        XCTAssertFalse(store.blocksNewMessages)
        let allowedDriver = makeDriver(store)
        allowedDriver.showReady { XCTAssertEqual($0, .skip) }
    }

    func testResumedStagedUpdateStillWaitsForBusyTasks() {
        let store = UpdateStore(currentVersion: "0.1.6")
        let driver = makeDriver(store, busy: { true })
        var replies: [SPUUserUpdateChoice] = []
        driver.offer(version: "0.1.7", notes: nil, alreadyInstalling: true) { replies.append($0) }
        driver.userRequestedDownloadAndInstall()
        XCTAssertEqual(store.state, .waitingToInstall)
        XCTAssertTrue(replies.isEmpty)
        driver.cancel()
        XCTAssertEqual(replies, [.skip])
    }

    func testNetworkAndCompatibilityErrorsAreNotReportedAsLatest() {
        let store = UpdateStore(currentVersion: "0.1.6")
        let driver = makeDriver(store)
        driver.recordCycleError(URLError(.badServerResponse))
        guard case .error = store.state else { return XCTFail("HTTP/feed failure must remain an error") }
        driver.dismissUpdateInstallation()
        guard case .error = store.state else { return XCTFail("Dismissing Sparkle UI must retain the error") }
        driver.recordCycleError(NSError(domain: SUSparkleErrorDomain, code: Int(SUError.noUpdateError.rawValue),
            userInfo: [SPUNoUpdateFoundReasonKey: NSNumber(value: SPUNoUpdateFoundReason.systemIsTooOld.rawValue)]))
        guard case .error = store.state else { return XCTFail("Incompatible OS is not up to date") }
        driver.recordCycleError(NSError(domain: SUSparkleErrorDomain, code: Int(SUError.noUpdateError.rawValue),
            userInfo: [SPUNoUpdateFoundReasonKey: NSNumber(value: SPUNoUpdateFoundReason.onLatestVersion.rawValue)]))
        XCTAssertEqual(store.state, .upToDate)
    }

    func testErrorInvalidatesPendingInstallationAndUnblocksMessages() {
        let store = UpdateStore(currentVersion: "0.1.6")
        var busy = true
        let driver = makeDriver(store, busy: { busy })
        driver.offer(version: "0.1.7", notes: nil) { _ in }
        driver.userRequestedDownloadAndInstall()
        driver.showReady { _ in XCTFail("An errored installation must not resume") }
        driver.recordCycleError(NSError(domain: SUSparkleErrorDomain, code: Int(SUError.signatureError.rawValue)))
        busy = false
        driver.installation.continueWhenIdle()
        guard case .error = store.state else { return XCTFail("Signature failure must be visible") }
        XCTAssertFalse(store.blocksNewMessages)
    }

    func testFailedCheckpointKeepsAppOpenAndCanRetryWithoutRedownloading() {
        let store = UpdateStore(currentVersion: "0.1.6")
        var diskIsFull = true
        var installs = 0
        let driver = makeDriver(store, flush: {
            if diskIsFull { throw CocoaError(.fileWriteOutOfSpace) }
        })
        driver.offer(version: "0.1.7", notes: nil) { _ in }
        driver.userRequestedDownloadAndInstall()
        driver.showReady { choice in
            XCTAssertEqual(choice, .install)
            installs += 1
        }
        XCTAssertEqual(installs, 0)
        XCTAssertFalse(store.blocksNewMessages)
        XCTAssertTrue(store.canCancelInstallation)
        guard case .error = store.state else { return XCTFail("Save failure must be actionable") }
        diskIsFull = false
        driver.installation.continueWhenIdle()
        XCTAssertEqual(installs, 1)
        XCTAssertEqual(store.state, .installing)
    }

    func testFailedCheckpointCanBeCancelledAndNeverResumesFromLateCallbacks() {
        let store = UpdateStore(currentVersion: "0.1.6")
        let driver = makeDriver(store, flush: { throw CocoaError(.fileWriteOutOfSpace) })
        var choices: [SPUUserUpdateChoice] = []
        driver.offer(version: "0.1.7", notes: nil) { _ in }
        driver.userRequestedDownloadAndInstall()
        driver.showReady { choices.append($0) }
        XCTAssertTrue(driver.installation.hasPendingInstallation)
        driver.cancel()
        XCTAssertEqual(choices, [.skip])
        XCTAssertFalse(driver.installation.hasPendingInstallation)
        driver.installation.continueWhenIdle()
        driver.showReady { XCTAssertEqual($0, .skip) }
        XCTAssertEqual(store.state, .idle)
        XCTAssertFalse(store.blocksNewMessages)
    }

    func testBackgroundCheckFailureDoesNotCreateANewVersionBanner() {
        let store = UpdateStore(currentVersion: "0.1.6")
        store.setError("HTTP 404")
        XCTAssertFalse(store.showsSidebarNotice)
        store.setUpdateAvailable(version: "0.1.7", releaseNotes: nil)
        store.setError("Download interrupted")
        XCTAssertTrue(store.showsSidebarNotice)
    }

    func testHistoryCheckpointRetainsFailedWritesAndReportsRecovery() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let blocked = root.appendingPathComponent("blocked")
        try Data("not a directory".utf8).write(to: blocked)
        let history = AIChatHistoryStore(directory: blocked.appendingPathComponent("history"), notifications: NotificationCenter())
        let id = UUID()
        var saveResults: [Bool] = []
        history.save(AIChatSnapshot(provider: .claude, directory: "/tmp", model: "", input: "draft api-secret", messages: [], conversationID: "session"),
                     for: id, redacting: ["api-secret"]) { saveResults.append($0) }
        XCTAssertThrowsError(try history.flushForUpdate())
        XCTAssertThrowsError(try history.flushForUpdate())
        try FileManager.default.removeItem(at: blocked)
        try history.flushForUpdate()
        let restored = try XCTUnwrap(history.load(for: id))
        XCTAssertEqual(restored.input, "draft ••••")
        XCTAssertEqual(restored.conversationID, "session")
        // Also let the original throttled save run; retrying must never call an
        // already-resolved completion again, even after successful recovery.
        RunLoop.current.run(until: Date().addingTimeInterval(0.35))
        XCTAssertEqual(saveResults, [false])
    }

    func testOnlyExactHTTPSReleaseAssetsAreEligible() {
        let valid = "https://github.com/AbadOrangeCat/TheALL/releases/download/v0.1.7/TheAll-0.1.7-macos-arm64.dmg"
        XCTAssertTrue(UpdateUserDriver.isReleaseAsset(URL(string: valid)))
        for invalid in [valid.replacingOccurrences(of: "https:", with: "http:"),
                        valid.replacingOccurrences(of: "AbadOrangeCat", with: "attacker"),
                        valid.replacingOccurrences(of: "github.com", with: "github.com.attacker.example"),
                        valid + "?redirect=elsewhere", "file:///tmp/TheAll.dmg"] {
            XCTAssertFalse(UpdateUserDriver.isReleaseAsset(URL(string: invalid)))
        }
    }
}

extension UpdateStoreTests {
    @MainActor func testClickingCLIUpdateVerifiesExecutableBeforeDismissingOffer() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let bin = root.appendingPathComponent("bin")
        let entry = root.appendingPathComponent("lib/node_modules/@openai/codex/bin/codex.js")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: entry.deletingLastPathComponent(), withIntermediateDirectories: true)
        func script(_ file: URL, _ body: String) throws {
            try Data(("#!/bin/sh\n" + body + "\n").utf8).write(to: file)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        }
        let version = bin.appendingPathComponent("version")
        try Data("codex-cli 1.0.0".utf8).write(to: version)
        try script(entry, #"cat "$(dirname "$0")/version""#)
        let link = bin.appendingPathComponent("codex"), npm = bin.appendingPathComponent("npm")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: entry)
        try script(npm, "exit 0")
        let store = CLIUpdateStore(resolve: { $0 == .openai ? link.path : nil }, latestVersion: { _ in "1.1.0" })
        await store.check()
        XCTAssertEqual(store.offers[.openai]?.installed, "1.0.0")
        await store.install(.openai)
        XCTAssertTrue(store.errors.contains(.openai))
        XCTAssertNotNil(store.offers[.openai], "A successful process exit alone cannot verify the update")
        try script(npm, #"echo 'codex-cli 1.1.0' > "$(dirname "$0")/version""#)
        await store.install(.openai)
        XCTAssertNil(store.offers[.openai])
        XCTAssertEqual(store.installedVersions[.openai], "1.1.0")
        XCTAssertFalse(store.errors.contains(.openai))
    }

    func testCLIUpdateUsesSameGlobalPrefixAndPinsCheckedVersion() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let bin = root.appendingPathComponent("bin")
        let binary = root.appendingPathComponent("lib/node_modules/@openai/codex/bin/codex.js")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: binary.deletingLastPathComponent(), withIntermediateDirectories: true)
        for file in [binary, bin.appendingPathComponent("npm")] {
            try Data().write(to: file)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        }
        let link = bin.appendingPathComponent("codex")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: binary)
        let installation = CLIInstallation(provider: .openai, binary: link.path)
        XCTAssertEqual(installation.command(for: "1.2.3")?.arguments,
                       ["install", "--global", "--prefix", root.path, "--registry=https://registry.npmjs.org", "@openai/codex@1.2.3"])
        XCTAssertNil(installation.command(for: "1.2.3; invalid"))
        XCTAssertNil(CLIInstallation(provider: .claude, binary: link.path).command(for: "1.2.3"))
        XCTAssertTrue(CLIInstallation.isNewer("1.10.0", than: "1.9.9"))
        XCTAssertNil(CLIInstallation.stableVersion("codex-cli 1.2.3-beta.1"))
    }
}
