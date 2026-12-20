import Combine
import Foundation
import XCTest

final class PluginPackageTests: XCTestCase {
    private typealias Download = (url: URL, finish: (Result<Data, PluginDownload.Failure>) -> Void)
    private let id = "world-clock"
    private let suite = "com.notchdeck.packages.\(UUID())"
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent("notchdeck-packages-\(UUID())")
    private var bundled: PluginListing!
    private var settings: SettingsStore!
    private var registry: ModuleRegistry!
    private var packages: PluginScriptStore!
    private var catalogResponse: PluginCatalogCompletion?
    private var downloads: [Download] = []
    private var cancelled = Set<Int>()

    override func setUpWithError() throws {
        bundled = try XCTUnwrap(PluginCatalog.bundled().plugins.first { $0.id == id })
    }

    override func tearDown() {
        registry?.stopAll()
        UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: root)
    }

    private func makeMarket(includeBundle: Bool = true) -> PluginMarketplace {
        registry?.stopAll()
        registry = ModuleRegistry()
        settings = SettingsStore(defaults: UserDefaults(suiteName: suite)!)
        packages = PluginScriptStore(root: root.appendingPathComponent("Packages"), kind: .package)
        let bundle = PluginCatalog(schemaVersion: 2, plugins: includeBundle ? [bundled] : [])
        return PluginMarketplace(settings: settings, registry: registry, implementations: [],
                                 bundledCatalog: bundle, appVersion: "9.0.0", fetch: { [weak self] completion in
            self?.catalogResponse = completion
            return AnyCancellable {}
        }, scriptStore: PluginScriptStore(root: root.appendingPathComponent("Plugins")),
           packageStore: packages, packageFetch: { [weak self] url, completion in
            guard let self else { return AnyCancellable {} }
            let index = self.downloads.count
            self.downloads.append((url, completion))
            return AnyCancellable { [weak self] in self?.cancelled.insert(index) }
        }, scriptFetch: { _, _ in
            XCTFail("卡片安装不应请求适配脚本")
            return AnyCancellable {}
        })
    }

    private func release(_ version: String, contentID: String? = nil) -> (entry: PluginListing, data: Data) {
        var entry = bundled!
        entry.version = version
        entry.name = "多地时钟 \(version)"
        entry.releaseNotes = "增加 UTC"
        let data = Data("""
        {"schemaVersion":1,"id":"\(contentID ?? id)","version":"\(version)",
         "rows":[{"label":"UTC","kind":"time","timeZone":"UTC"}]}
        """.utf8)
        let url = "https://raw.githubusercontent.com/DeanWanghewei/NotchDeck-Plugins/main/packages/\(id)/\(version)/plugin.json"
        entry.package = .init(format: "card-v1", url: url, sha256: PluginScriptStore.sha256Hex(data))
        return (entry, data)
    }

    @MainActor private func settle() {
        let ready = expectation(description: "应用目录或安装回调")
        DispatchQueue.main.async { ready.fulfill() }
        wait(for: [ready], timeout: 1)
    }

    @MainActor private func publish(_ entries: [PluginListing], to market: PluginMarketplace) throws {
        market.refresh()
        let complete = try XCTUnwrap(catalogResponse)
        catalogResponse = nil
        complete(.success(try JSONEncoder().encode(PluginCatalog(schemaVersion: 2, plugins: entries))))
        settle()
        XCTAssertNil(market.errorMessage)
        XCTAssertEqual(market.catalog.plugins, entries)
    }

    @MainActor private func receive(_ data: Data, index: Int? = nil) throws {
        let offset = index ?? downloads.count - 1
        let download = try XCTUnwrap(downloads.indices.contains(offset) ? downloads[offset] : nil)
        download.finish(.success(data))
        settle()
    }

    @MainActor
    func testBundledWorldClockInstallsOfflineAndRemovalCleansFilesAndRegistry() throws {
        let market = makeMarket()
        defer { market.shutdown() }
        let bytes = try XCTUnwrap(PluginPackages.bundledData(for: bundled))
        XCTAssertEqual(PluginScriptStore.sha256Hex(bytes), bundled.package?.sha256)
        XCTAssertTrue(market.install(id))
        XCTAssertEqual(market.installationState(id), .installed)
        XCTAssertEqual(market.installedVersion(id), bundled.version)
        XCTAssertTrue(market.hasSettings(id))
        let box = try XCTUnwrap(registry.boxes.first)
        XCTAssertEqual(box.id, id)
        XCTAssertTrue(box.isActive)
        XCTAssertEqual(packages.installedManifest(pluginID: id)?.listing, bundled)
        XCTAssertFalse(market.install(id))
        XCTAssertTrue(market.remove(id))
        XCTAssertFalse(box.isActive)
        XCTAssertTrue(registry.boxes.isEmpty)
        XCTAssertFalse(packages.hasArtifact(pluginID: id))
        XCTAssertEqual(market.installationState(id), .notInstalled)
        XCTAssertNil(catalogResponse)
        XCTAssertTrue(downloads.isEmpty)
    }

    @MainActor
    func testDisabledUpgradeAndRollbackKeepLayoutPreferencesAndActivity() throws {
        let market = makeMarket()
        defer { market.shutdown() }
        XCTAssertTrue(market.install(id))
        let original = try XCTUnwrap(registry.boxes.first)
        settings.updateConfig(for: id) { $0.placement = .bottom }
        settings.modulePreferences(for: id, default: CardPluginPreferences()).update { $0.showSeconds = true }
        XCTAssertTrue(market.setEnabled(id, enabled: false))
        let layout = settings.config(for: id)
        let next = release("2.0.0")
        try publish([next.entry], to: market)
        let update = try XCTUnwrap(market.updates.first)
        XCTAssertEqual(update.kind, .package)
        XCTAssertEqual(update.current, bundled.version)
        XCTAssertEqual(update.available, next.entry.version)
        XCTAssertEqual(update.notes, next.entry.releaseNotes)
        XCTAssertTrue(downloads.isEmpty)
        XCTAssertTrue(market.update(update))
        XCTAssertFalse(market.updatePackage(for: id))
        XCTAssertEqual(downloads.map(\.url), [try XCTUnwrap(next.entry.validPackageURL)])
        XCTAssertEqual(market.transfers[id], .downloading)
        XCTAssertTrue(registry.boxes.first === original)
        try receive(next.data)
        let updated = try XCTUnwrap(registry.boxes.first)
        XCTAssertFalse(updated === original)
        XCTAssertEqual(updated.title, next.entry.name)
        XCTAssertFalse(updated.isActive)
        XCTAssertEqual(market.installationState(id), .disabled)
        XCTAssertEqual(market.installedVersion(id), next.entry.version)
        XCTAssertEqual(market.previousVersion(id), bundled.version)
        XCTAssertEqual(settings.config(for: id), layout)
        XCTAssertTrue(market.updates.isEmpty)

        XCTAssertTrue(market.rollback(id))
        XCTAssertFalse(market.rollback(id))
        XCTAssertNil(market.previousVersion(id))
        XCTAssertEqual(registry.boxes.count, 1)
        XCTAssertEqual(registry.boxes.first?.title, bundled.name)
        XCTAssertEqual(registry.boxes.first?.isActive, false)
        XCTAssertEqual(market.installedVersion(id), bundled.version)
        XCTAssertEqual(settings.config(for: id), layout)
        XCTAssertTrue(settings.modulePreferences(for: id, default: CardPluginPreferences()).value.showSeconds)
        XCTAssertEqual(market.updates.first?.available, next.entry.version)
        XCTAssertEqual(downloads.count, 1)
    }

    @MainActor
    func testDownloadedPackageSurvivesRemovalFromBothCatalogsAndOfflineRestart() throws {
        let first = makeMarket()
        let next = release("2.0.0")
        try publish([next.entry], to: first)
        XCTAssertTrue(first.install(id))
        XCTAssertFalse(first.isInstalled(id))
        XCTAssertTrue(registry.boxes.isEmpty)
        try receive(next.data)
        XCTAssertTrue(first.isEnabled(id))
        settings.updateConfig(for: id) { $0.placement = .top }
        try publish([], to: first)
        XCTAssertEqual(first.listings, [next.entry])
        first.shutdown()

        let restored = makeMarket(includeBundle: false)
        defer { restored.shutdown() }
        XCTAssertTrue(restored.catalog.plugins.isEmpty)
        XCTAssertEqual(restored.listings, [next.entry])
        XCTAssertTrue(restored.unavailableInstalledIDs.isEmpty)
        XCTAssertEqual(restored.installedVersion(id), next.entry.version)
        XCTAssertEqual(settings.config(for: id).placement, .top)
        registry.updateActivity(settings: settings)
        XCTAssertEqual(registry.boxes.first?.isActive, true)
        XCTAssertNil(catalogResponse)
        XCTAssertEqual(downloads.count, 1)
        XCTAssertTrue(restored.remove(id))
        XCTAssertTrue(restored.listings.isEmpty)
    }

    @MainActor
    func testIncompatibleNewVersionOnlyOffersBundledInstallation() throws {
        let market = makeMarket()
        defer { market.shutdown() }
        var next = release("2.0.0").entry
        next.minimumAppVersion = "99.0"
        try publish([next], to: market)
        XCTAssertEqual(market.installableListing(id), bundled)
        XCTAssertTrue(market.install(id))
        XCTAssertEqual(market.installedVersion(id), bundled.version)
        let update = try XCTUnwrap(market.updates.first)
        XCTAssertNotNil(update.requirement)
        XCTAssertFalse(update.inApp)
        XCTAssertFalse(market.updatePackage(for: id))
        XCTAssertTrue(downloads.isEmpty)
    }

    @MainActor
    func testDamagedInstallOnRestartCanBeRepairedWithoutLosingRollbackOrDisabledState() throws {
        let first = makeMarket()
        XCTAssertTrue(first.install(id))
        let next = release("2.0.0")
        try publish([next.entry], to: first)
        XCTAssertTrue(first.updatePackage(for: id))
        try receive(next.data)
        XCTAssertTrue(first.setEnabled(id, enabled: false))
        first.shutdown()
        try Data("{}".utf8).write(to: root.appendingPathComponent("Packages/\(id)/package.json"))

        let restored = makeMarket()
        defer { restored.shutdown() }
        XCTAssertTrue(restored.isInstalled(id))
        XCTAssertTrue(registry.boxes.isEmpty)
        let repair = try XCTUnwrap(restored.updates.first)
        XCTAssertNil(repair.current)
        XCTAssertTrue(restored.update(repair))
        try receive(next.data)
        XCTAssertEqual(restored.installedVersion(id), next.entry.version)
        XCTAssertEqual(restored.installationState(id), .disabled)
        XCTAssertEqual(restored.previousVersion(id), bundled.version)
        XCTAssertTrue(restored.rollback(id))
        XCTAssertEqual(restored.installedVersion(id), bundled.version)
        XCTAssertEqual(restored.installationState(id), .disabled)
    }

    @MainActor
    func testRemovedListingAndDamagedCardCanRecoverOrCleanAllFiles() throws {
        let first = makeMarket()
        XCTAssertTrue(first.install(id))
        let release = release("2.0.0")
        try publish([release.entry], to: first)
        XCTAssertTrue(first.updatePackage(for: id))
        try receive(release.data)
        try publish([], to: first)
        first.shutdown()
        let file = root.appendingPathComponent("Packages/\(id)/package.json")
        try Data("broken".utf8).write(to: file)
        let recovery = makeMarket(includeBundle: false)
        XCTAssertEqual(recovery.unavailableInstalledIDs, [id])
        XCTAssertEqual(recovery.previousVersion(id), bundled.version)
        XCTAssertTrue(recovery.rollback(id))
        XCTAssertTrue(recovery.isEnabled(id))
        recovery.shutdown()

        try Data("broken".utf8).write(to: file)
        let damaged = makeMarket(includeBundle: false)
        defer { damaged.shutdown() }
        XCTAssertEqual(damaged.unavailableInstalledIDs, [id])
        XCTAssertTrue(damaged.remove(id))
        XCTAssertFalse(packages.hasArtifact(pluginID: id))
    }

    @MainActor
    func testWrongHashOrForgedPackageIdentityKeepsActiveModuleAndFiles() throws {
        let market = makeMarket()
        defer { market.shutdown() }
        XCTAssertTrue(market.install(id))
        let original = try XCTUnwrap(registry.boxes.first)
        let wrongHash = release("2.0.0")
        let forged = release("3.0.0", contentID: "other-clock")
        for (listing, bytes) in [(wrongHash.entry, wrongHash.data + Data([32])), (forged.entry, forged.data)] {
            try publish([listing], to: market)
            XCTAssertTrue(market.updatePackage(for: id))
            try receive(bytes)
            XCTAssertEqual(market.transfers[id], .failed(PluginPackageError.invalid.message))
            XCTAssertTrue(registry.boxes.first === original)
            XCTAssertTrue(original.isActive)
            XCTAssertEqual(market.installedVersion(id), bundled.version)
            XCTAssertEqual(packages.installedManifest(pluginID: id)?.listing, bundled)
            XCTAssertNil(market.previousVersion(id))
        }
    }

    @MainActor
    func testCatalogChangeCancellationAndRemovalDiscardLateDownloads() throws {
        let market = makeMarket()
        defer { market.shutdown() }
        XCTAssertTrue(market.install(id))
        let second = release("2.0.0")
        let third = release("3.0.0")
        try publish([second.entry], to: market)
        XCTAssertTrue(market.updatePackage(for: id))
        try publish([third.entry], to: market)
        try receive(second.data, index: 0)
        XCTAssertEqual(market.transfers[id], .failed(PluginPackageError.stale.message))
        XCTAssertEqual(market.installedVersion(id), bundled.version)

        XCTAssertTrue(market.updatePackage(for: id))
        market.cancelUpdate(id)
        XCTAssertTrue(cancelled.contains(1))
        XCTAssertNil(market.transfers[id])
        XCTAssertTrue(market.updatePackage(for: id))
        try receive(third.data, index: 1)
        XCTAssertEqual(market.transfers[id], .downloading)
        XCTAssertEqual(market.installedVersion(id), bundled.version)
        XCTAssertTrue(market.remove(id))
        XCTAssertTrue(cancelled.contains(2))
        XCTAssertTrue(market.installBundledPackage(id))
        try receive(third.data, index: 2)
        XCTAssertEqual(market.installedVersion(id), bundled.version)
        XCTAssertEqual(packages.installedManifest(pluginID: id)?.listing, bundled)
        XCTAssertNil(market.previousVersion(id))
    }
}
