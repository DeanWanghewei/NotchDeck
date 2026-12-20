import Combine
import SwiftUI
import XCTest

@MainActor
final class PluginUpdateCenterTests: XCTestCase {
    private let suite = "com.notchdeck.updates.\(UUID())"
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private lazy var settings = SettingsStore(defaults: UserDefaults(suiteName: suite)!)
    private lazy var scripts = PluginScriptStore(root: root.appendingPathComponent("scripts"))
    private lazy var packages = PluginScriptStore(root: root.appendingPathComponent("packages"), kind: .package)
    private var catalogResponse: PluginCatalogCompletion?
    private var scriptResponse: PluginScriptCompletion?
    private var cardResponse: ((Result<Data, PluginDownload.Failure>) -> Void)?
    private let script = Data("var adapter = {};".utf8)
    private let card = Data("""
        {"schemaVersion":1,"id":"world-clock","version":"1.1.0",
         "rows":[{"kind":"date","label":"日期","timeZone":"UTC"}]}
        """.utf8)

    private func makeMarket(registry: ModuleRegistry = ModuleRegistry(), includeCard: Bool = true) throws -> PluginMarketplace {
        let root = self.root
        let suite = self.suite
        addTeardownBlock {
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        var bundle = try PluginCatalog.bundled()
        bundle.plugins = bundle.plugins.filter { $0.id == "subscriptions" || (includeCard && $0.id == "world-clock") }
        let implementation = PluginImplementation(descriptor: UpdateFixture.descriptor, version: bundle.plugins[0].version,
                                                   makeModule: { _ in ModuleBox(UpdateFixture()) })
        return PluginMarketplace(settings: settings, registry: registry, implementations: [implementation],
                                 bundledCatalog: bundle, appVersion: "1.2.0", fetch: { [weak self] completion in
            self?.catalogResponse = completion
            return AnyCancellable {}
        }, scriptStore: scripts, packageStore: packages, packageFetch: { [weak self] _, completion in
            self?.cardResponse = completion
            return AnyCancellable {}
        }, scriptFetch: { [weak self] _, completion in
            self?.scriptResponse = completion
            return AnyCancellable {}
        })
    }

    private func release() throws -> PluginCatalog {
        var directory = try PluginCatalog.bundled()
        directory.plugins = directory.plugins.filter { $0.id == "subscriptions" || $0.id == "world-clock" }
        directory.plugins[0].version = "2.0"
        directory.plugins[0].minimumAppVersion = "9"
        directory.plugins[0].script = .init(
            url: "https://raw.githubusercontent.com/DeanWanghewei/NotchDeck-Plugins/main/adapters/subscriptions/2.0/glm.js",
            sha256: PluginScriptStore.sha256Hex(script), version: "2.0", releaseNotes: "修订额度解析")
        directory.plugins[1].version = "1.1.0"
        directory.plugins[1].minimumAppVersion = "1.2.0"
        directory.plugins[1].package = .init(format: "card-v1",
            url: "https://raw.githubusercontent.com/DeanWanghewei/NotchDeck-Plugins/main/packages/world-clock/1.1.0/plugin.json",
            sha256: PluginScriptStore.sha256Hex(card))
        return directory
    }

    private func refresh(_ market: PluginMarketplace, _ catalog: PluginCatalog) throws {
        market.refresh()
        try XCTUnwrap(catalogResponse)(.success(JSONEncoder().encode(catalog)))
        settle()
    }

    private func settle() {
        let done = expectation(description: "市场回调")
        DispatchQueue.main.async { done.fulfill() }
        wait(for: [done], timeout: 2)
    }

    func testBulkUpdateSkipsOptionalFirstInstallAndHostUpgrades() throws {
        let market = try makeMarket()
        defer { market.shutdown() }
        XCTAssertTrue(market.install("subscriptions"))
        XCTAssertTrue(market.install("world-clock"))
        try refresh(market, release())
        XCTAssertEqual(market.updates.map(\.kind), [.native, .package])
        XCTAssertEqual(market.updateAll(), 1)
        XCTAssertNil(scriptResponse)
        try XCTUnwrap(cardResponse)(.success(card))
        settle()
        XCTAssertEqual(market.installedVersion("world-clock"), "1.1.0")
        XCTAssertEqual(market.updates.map(\.kind), [.native])
        XCTAssertEqual(market.updateAll(), 0)
    }

    func testSerialQueueAdvancesAfterFailureAndScriptRollbackReloadsExactlyOnce() throws {
        let first = Data("// v1".utf8)
        try scripts.install(pluginID: "subscriptions", data: first,
                            manifest: .init(version: "1", sha256: PluginScriptStore.sha256Hex(first), downloadedAt: Date()))
        let market = try makeMarket()
        defer { market.shutdown() }
        XCTAssertTrue(market.install("world-clock"))
        XCTAssertTrue(market.install("subscriptions"))
        XCTAssertTrue(market.setEnabled("subscriptions", enabled: false))
        try refresh(market, release())
        XCTAssertEqual(market.updates.first?.notes, "修订额度解析")
        XCTAssertEqual(market.updateAll(), 2)
        XCTAssertEqual(market.updateAll(), 0)
        XCTAssertEqual(market.transfers["world-clock"], .queued)
        XCTAssertNil(cardResponse)
        try XCTUnwrap(scriptResponse)(.failure(.network))
        settle()
        XCTAssertEqual(market.transfers["subscriptions"], .failed(PluginScriptError.network.message))
        XCTAssertEqual(market.transfers["world-clock"], .downloading)
        try XCTUnwrap(cardResponse)(.success(card))
        settle()
        XCTAssertEqual(market.updateAll(), 1)
        try XCTUnwrap(scriptResponse)(.success(script))
        settle()
        XCTAssertFalse(market.updateScript(for: "subscriptions"))
        XCTAssertEqual(market.previousVersion("subscriptions"), "1")
        var notifications = 0
        let observer = NotificationCenter.default.publisher(for: .pluginScriptDidUpdate).sink { note in
            if note.object as? String == "subscriptions" { notifications += 1 }
        }
        defer { observer.cancel() }
        XCTAssertTrue(market.rollback("subscriptions"))
        XCTAssertFalse(market.rollback("subscriptions"))
        XCTAssertEqual(notifications, 1)
        XCTAssertEqual(market.scriptState(for: "subscriptions"), .updatable(installed: "1", available: "2.0"))
        XCTAssertEqual(market.installationState("subscriptions"), .disabled)
    }

    func testNativeAndCardOrderSurvivesRestart() throws {
        let first = try makeMarket()
        XCTAssertTrue(first.install("subscriptions"))
        XCTAssertTrue(first.install("world-clock"))
        first.shutdown()
        let registry = ModuleRegistry()
        let market = try makeMarket(registry: registry)
        defer { market.shutdown() }
        XCTAssertEqual(registry.boxes.map(\.id), ["subscriptions", "world-clock"])
    }

    func testOldClientCacheWithStrippedPackageRecoversOnRefresh() throws {
        struct Cache: Encodable { let catalog: PluginCatalog; let fetchedAt: Date }
        var legacy = try release()
        legacy.plugins[1].package = nil
        settings.cachedPluginCatalog = try JSONEncoder().encode(Cache(catalog: legacy, fetchedAt: Date()))
        let market = try makeMarket(includeCard: false)
        defer { market.shutdown() }
        XCTAssertFalse(market.install("world-clock"))
        try refresh(market, release())
        XCTAssertNil(market.errorMessage)
        XCTAssertTrue(market.install("world-clock"))
        try XCTUnwrap(cardResponse)(.success(card))
        settle()
        XCTAssertTrue(market.isEnabled("world-clock"))
    }

    func testCatalogRejectsNativeTakeoverAndRepublishingSameVersion() throws {
        let market = try makeMarket()
        defer { market.shutdown() }
        let original = market.listings
        var conflict = try release()
        conflict.plugins[0].script = nil
        conflict.plugins[0].package = .init(format: "card-v1",
            url: "https://raw.githubusercontent.com/DeanWanghewei/NotchDeck-Plugins/main/packages/subscriptions/2.0/plugin.json",
            sha256: PluginScriptStore.sha256Hex(card))
        try refresh(market, conflict)
        XCTAssertNotNil(market.errorMessage)
        XCTAssertEqual(market.listings, original)
        var rewrite = try release()
        let initial = try XCTUnwrap(original.last?.package)
        rewrite.plugins[1].version = "1.0.0"
        rewrite.plugins[1].package = .init(format: "card-v1", url: initial.url, sha256: PluginScriptStore.sha256Hex(card))
        try refresh(market, rewrite)
        XCTAssertNotNil(market.errorMessage)
        XCTAssertNil(settings.cachedPluginCatalog)
        XCTAssertEqual(market.listings, original)
    }

    func testCatalogBindsPackageToExactFormatIDVersionAndRepository() throws {
        var catalog = try release()
        let valid = try XCTUnwrap(catalog.plugins[1].package)
        XCTAssertNoThrow(try catalog.validated())
        for source in [
            PluginPackageSource(format: "native", url: valid.url, sha256: valid.sha256),
            .init(format: valid.format, url: valid.url + "?a=1", sha256: valid.sha256),
            .init(format: valid.format, url: valid.url.replacingOccurrences(of: "world-clock", with: "other"), sha256: valid.sha256),
            .init(format: valid.format, url: valid.url.replacingOccurrences(of: "1.1.0", with: "1.1"), sha256: valid.sha256),
            .init(format: valid.format, url: valid.url, sha256: "not-a-hash")
        ] {
            catalog.plugins[1].package = source
            XCTAssertThrowsError(try catalog.validated())
        }
        catalog.plugins[1].package = valid
        XCTAssertThrowsError(try PluginCatalog(schemaVersion: 1, plugins: [catalog.plugins[1]]).validated())
        catalog.plugins[1].script = catalog.plugins[0].script
        XCTAssertThrowsError(try catalog.validated())
        catalog.plugins[1].script = nil
        catalog.plugins[0].script?.releaseNotes = " "
        XCTAssertThrowsError(try catalog.validated())
        catalog.plugins[0].script = nil
        catalog.plugins[1].releaseNotes = String(repeating: "字", count: 1001)
        XCTAssertThrowsError(try catalog.validated())
    }
}

private final class UpdateFixture: NotchModule {
    static let descriptor = ModuleDescriptor(id: "subscriptions", title: "订阅额度", systemImage: "circle", summary: "测试")
    func start() {}
    func stop() {}
    func content() -> some View { EmptyView() }
}
