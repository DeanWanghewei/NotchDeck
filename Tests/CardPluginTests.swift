import AppKit
import SwiftUI
import XCTest

@MainActor
final class CardPluginTests: XCTestCase {
    private func settings() -> SettingsStore {
        let suite = "com.notchdeck.card.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        return SettingsStore(defaults: defaults)
    }

    private func example() throws -> (CardPlugin, PluginListing) {
        let listing = try XCTUnwrap(PluginCatalog.bundled().plugins.first { $0.id == "world-clock" })
        let url = try XCTUnwrap(Bundle(for: CardPluginModule.self).url(forResource: "plugin", withExtension: "json",
                                subdirectory: "packages/\(listing.id)/\(listing.version)"))
        let data = try Data(contentsOf: url)
        XCTAssertEqual(PluginScriptStore.sha256Hex(data), listing.package?.sha256)
        return (try CardPlugin.decode(data, id: listing.id, version: listing.version), listing)
    }

    private func package(_ rows: [[String: String]], id: String = "clock-2", version: String = "1.0",
                         extra: [String: Any] = [:]) throws -> Data {
        var fields: [String: Any] = ["schemaVersion": 1, "id": id, "version": version, "rows": rows]
        fields.merge(extra) { _, new in new }
        return try JSONSerialization.data(withJSONObject: fields)
    }

    private let row = ["label": "本初子午线", "timeZone": "UTC", "kind": "time"]

    func testBundledCardCanRegisterWithoutANativePluginFactory() throws {
        let (card, listing) = try example()
        XCTAssertEqual(card.rows.map(\.label), ["北京", "东京", "伦敦", "纽约", "洛杉矶"])
        let instant = Date(timeIntervalSince1970: 1_704_067_200)
        XCTAssertEqual(card.rows.map { $0.value(at: instant, showSeconds: false) },
                       ["08:00", "09:00", "00:00", "19:00", "16:00"])
        let registry = ModuleRegistry()
        let settings = settings()
        let box = card.makeBox(listing: listing, settings: settings)
        XCTAssertEqual(box.id, card.id)
        XCTAssertEqual(box.title, listing.name)
        XCTAssertEqual(box.systemImage, listing.systemImage)
        XCTAssertNotNil(box.makeSettings)
        XCTAssertTrue(registry.register(box))
        registry.updateActivity(settings: settings)
        XCTAssertTrue(box.isActive)
        XCTAssertTrue(registry.unregister(box.id))
        XCTAssertFalse(box.isActive)
    }

    func testReplacingCardPreservesSelectionAndUsesCurrentMetadataForSettingsAndLayout() throws {
        let (card, listing) = try example()
        let settings = settings()
        let original = card.makeBox(listing: listing, settings: settings)
        let app = AppModel(settings: settings, modules: [original])
        defer { app.shutdown() }
        app.isExpanded = true
        XCTAssertEqual(app.activeTabID, card.id)
        XCTAssertEqual(SettingsPage.resolve(card.id, boxes: app.orderedBoxes), .module(card.id))
        var renamed = listing
        renamed.name = "五地时间"
        let replacement = card.makeBox(listing: renamed, settings: settings)
        XCTAssertTrue(app.registry.register(replacement, replacing: original))
        let settled = expectation(description: "应用重新绑定同一插件的新版实例")
        DispatchQueue.main.async { settled.fulfill() }
        wait(for: [settled], timeout: 1)
        XCTAssertFalse(original.isActive)
        XCTAssertTrue(replacement.isActive)
        XCTAssertEqual(app.activeTabID, card.id)
        XCTAssertEqual(app.tabModules.first?.title, renamed.name)
        XCTAssertEqual(SettingsPage.resolve(renamed.name, boxes: app.orderedBoxes), .module(card.id))
        settings.updateConfig(for: card.id) { $0.placement = .bottom }
        XCTAssertEqual(app.bottomModules.map(\.id), [card.id])
        XCTAssertEqual(app.presentationContext(for: replacement).placement, .bottom)
        XCTAssertTrue(app.tabModules.isEmpty)
    }

    func testRejectsUnknownFieldsUnsupportedSchemaAndWrongIdentity() throws {
        let valid = try package([row])
        XCTAssertThrowsError(try CardPlugin.decode(valid, id: "other", version: "1.0"))
        XCTAssertThrowsError(try CardPlugin.decode(valid, id: "clock-2", version: "1.0.0"))
        XCTAssertThrowsError(try CardPlugin.decode(try package([row], id: "../clock"), id: "../clock", version: "1.0"))
        XCTAssertThrowsError(try CardPlugin.decode(try package([row], version: "dev"), id: "clock-2", version: "dev"))
        for extra: [String: Any] in [["schemaVersion": 2], ["command": "date"], ["script": NSNull()],
                                     ["capabilities": ["network"]], ["label": "多余"]] {
            let data = try package([row], extra: extra)
            XCTAssertThrowsError(try CardPlugin.decode(data, id: "clock-2", version: "1.0"))
        }
        let tooLarge = valid + Data(repeating: 32, count: CardPlugin.maximumBytes + 1 - valid.count)
        XCTAssertThrowsError(try CardPlugin.decode(tooLarge, id: "clock-2", version: "1.0"))
    }

    func testRejectsInvalidRowsAndAcceptsLimits() throws {
        func decode(_ rows: [[String: String]]) throws -> CardPlugin {
            try CardPlugin.decode(package(rows), id: "clock-2", version: "1.0")
        }
        var longest = row
        longest["label"] = String(repeating: "区", count: 32)
        XCTAssertEqual(try decode(Array(repeating: longest, count: 12)).rows.count, 12)
        XCTAssertThrowsError(try decode([]))
        XCTAssertThrowsError(try decode(Array(repeating: row, count: 13)))
        for key in row.keys {
            var missing = row
            missing[key] = nil
            XCTAssertThrowsError(try decode([missing]))
        }
        let invalid = [
            "label": ["", " 半角", "尾部 ", "换\n行", "内\u{202E}部", String(repeating: "区", count: 33)],
            "timeZone": ["", "CST", "GMT+0800", "unknown/invalid", "../UTC"],
            "kind": ["script", "command", "weather"],
            "url": ["https://example.com"], "version": ["1"]
        ]
        for (key, values) in invalid {
            for value in values {
                var bad = row
                bad[key] = value
                XCTAssertThrowsError(try decode([row, bad]), "\(key) = \(value)")
            }
        }
    }

    func testReadingsFollowLocalDayAndDaylightSavingInEachTimeZone() throws {
        let rows = ["time", "date", "weekday", "dateTime"].map {
            ["label": "纽约", "kind": $0, "timeZone": "America/New_York"]
        }
        let card = try CardPlugin.decode(package(rows), id: "clock-2", version: "1.0")
        let instant = Date(timeIntervalSince1970: 1_704_070_923)
        XCTAssertEqual(card.rows.map { $0.value(at: instant, showSeconds: false) },
                       ["20:02", "2023-12-31", "周日", "2023-12-31 20:02"])
        XCTAssertEqual(card.rows.map { $0.value(at: instant, showSeconds: true) },
                       ["20:02:03", "2023-12-31", "周日", "2023-12-31 20:02:03"])
        let spring = Date(timeIntervalSince1970: 1_710_054_000)
        XCTAssertEqual(card.rows[0].value(at: spring.addingTimeInterval(-1), showSeconds: true), "01:59:59")
        XCTAssertEqual(card.rows[0].value(at: spring, showSeconds: true), "03:00:00")
    }

    func testTimelineOnlyRunsWhileActiveAndExpandedAndPreferencesStayIsolated() throws {
        let (card, _) = try example()
        let settings = settings()
        let module = CardPluginModule(card: card, settings: settings)
        module.panelDidExpand()
        XCTAssertNil(module.refreshInterval)
        module.start()
        XCTAssertNil(module.refreshInterval)
        module.panelDidExpand()
        XCTAssertEqual(module.refreshInterval, 60)
        let date = Date(timeIntervalSinceReferenceDate: 119.9)
        XCTAssertEqual(CardPluginView.anchor(at: date, interval: 60), Date(timeIntervalSinceReferenceDate: 60))
        XCTAssertEqual(CardPluginView.anchor(at: date, interval: 1), Date(timeIntervalSinceReferenceDate: 119))
        module.preferences.update { $0.showSeconds = true }
        XCTAssertEqual(module.refreshInterval, 1)
        module.panelDidCollapse()
        XCTAssertNil(module.refreshInterval)
        module.panelDidExpand()
        XCTAssertEqual(module.refreshInterval, 1)
        module.stop()
        XCTAssertNil(module.refreshInterval)
        XCTAssertTrue(CardPluginModule(card: card, settings: settings).preferences.value.showSeconds)
        var dateRow = row
        dateRow["kind"] = "date"
        let calendar = try CardPlugin.decode(package([dateRow]), id: "clock-2", version: "1.0")
        let other = CardPluginModule(card: calendar, settings: settings)
        XCTAssertFalse(other.preferences.value.showSeconds)
        other.preferences.update { $0.showSeconds = true }
        other.start()
        other.panelDidExpand()
        XCTAssertEqual(other.refreshInterval, 60)
        other.stop()
    }

    func testRenderCardPluginWhenRequested() throws {
        guard let directory = ProcessInfo.processInfo.environment["NOTCHDECK_RENDER_DIR"] else { return }
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        let (card, _) = try example()
        let module = CardPluginModule(card: card, settings: settings())
        module.start()
        module.panelDidExpand()
        defer { module.stop() }
        let size = NSSize(width: 360, height: 300)
        for dark in [false, true] {
            module.preferences.update { $0.showSeconds = dark }
            for settings in [false, true] {
                let view = Group {
                    if settings {
                        Form { module.settingsContent() }.formStyle(.grouped)
                    } else {
                        module.content().padding()
                    }
                }
                .frame(width: size.width, height: size.height)
                .background(dark ? Color.black : Color.white)
                .environment(\.colorScheme, dark ? .dark : .light)
                let host = NSHostingView(rootView: view)
                let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                                      styleMask: [.borderless], backing: .buffered, defer: false)
                window.contentView = host
                window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                window.setFrameOrigin(NSPoint(x: -10000, y: -10000))
                window.orderFront(nil)
                defer { window.orderOut(nil) }
                let ready = expectation(description: "等待时间线首帧完成")
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { ready.fulfill() }
                wait(for: [ready], timeout: 2)
                host.layoutSubtreeIfNeeded()
                let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: bitmap)
                let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                let name = settings ? "world-clock-settings" : "world-clock"
                try data.write(to: URL(fileURLWithPath: directory + "/" + name + (dark ? "-dark.png" : "-light.png")))
            }
        }
    }
}
