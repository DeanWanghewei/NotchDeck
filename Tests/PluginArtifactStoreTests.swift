import Foundation
import XCTest

final class PluginArtifactStoreTests: XCTestCase {
    private let id = "demo"
    private typealias Manifest = PluginScriptStore.Manifest

    private func temporaryRoot() -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("notchdeck-artifact-\(UUID())")
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    private func manifest(_ version: String, _ data: Data, listing: PluginListing? = nil) -> Manifest {
        Manifest(version: version, sha256: PluginScriptStore.sha256Hex(data), downloadedAt: Date(), listing: listing)
    }

    private func install(_ version: String, into store: PluginScriptStore) throws {
        let data = Data("// v\(version)".utf8)
        try store.install(pluginID: id, data: data, manifest: manifest(version, data))
    }

    func testLegacyLayoutSupportsReinstallAndOneExplicitRollbackAcrossRestarts() throws {
        let root = temporaryRoot()
        let directory = root.appendingPathComponent(id)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let bytes = Data("// legacy".utf8)
        let legacy = #"{"version":"1.0","sha256":"\#(PluginScriptStore.sha256Hex(bytes))","downloadedAt":0}"#
        try bytes.write(to: directory.appendingPathComponent("adapter.js"))
        try Data(legacy.utf8).write(to: directory.appendingPathComponent("manifest.json"))

        let store = PluginScriptStore(root: root)
        XCTAssertEqual(store.installed(pluginID: id)?.source, "// legacy")
        XCTAssertNil(store.previous(pluginID: id))
        try install("2.0", into: store)
        try install("2.0.0", into: store)
        XCTAssertEqual(store.previous(pluginID: id)?.source, "// legacy")
        try install("3.0", into: store)

        let reopened = PluginScriptStore(root: root)
        XCTAssertEqual(reopened.installedManifest(pluginID: id)?.version, "3.0")
        XCTAssertEqual(reopened.previous(pluginID: id)?.manifest.version, "2.0.0")
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("previous/previous").path))
        try reopened.rollback(pluginID: id)
        XCTAssertEqual(store.installed(pluginID: id)?.source, "// v2.0.0")
        XCTAssertNil(store.previous(pluginID: id))
        XCTAssertThrowsError(try store.rollback(pluginID: id))
        XCTAssertEqual(store.installedManifest(pluginID: id)?.version, "2.0.0")
    }

    func testFailedValidationAndFailedStagingPreserveCurrentAndPrevious() throws {
        let root = temporaryRoot()
        let store = PluginScriptStore(root: root)
        try install("1", into: store)
        try install("2", into: store)
        let next = Data("// new".utf8)
        XCTAssertThrowsError(try store.install(pluginID: id, data: next, manifest: manifest("3", Data()))) {
            XCTAssertEqual($0 as? PluginScriptError, .checksumMismatch)
        }
        for data in [Data(), Data([0xff]), Data(repeating: 65, count: PluginScriptClient.maximumBytes + 1)] {
            XCTAssertThrowsError(try store.install(pluginID: id, data: data, manifest: manifest("3", data)))
        }
        // JSONEncoder 无法编码非有限日期，模拟已创建暂存目录后的写入失败。
        let broken = Manifest(version: "3", sha256: PluginScriptStore.sha256Hex(next),
                              downloadedAt: Date(timeIntervalSinceReferenceDate: .infinity))
        XCTAssertThrowsError(try store.install(pluginID: id, data: next, manifest: broken))
        XCTAssertEqual(store.installed(pluginID: id)?.source, "// v2")
        XCTAssertEqual(store.previous(pluginID: id)?.source, "// v1")
        let names = try FileManager.default.contentsOfDirectory(atPath: root.path)
        XCTAssertFalse(names.contains { $0.hasPrefix(".install-") })
    }

    func testTamperingAndRepairDoNotPromoteCorruptBytes() throws {
        let root = temporaryRoot()
        let store = PluginScriptStore(root: root)
        XCTAssertFalse(store.hasArtifact(pluginID: id))
        try install("1", into: store)
        try install("2", into: store)
        let directory = root.appendingPathComponent(id)
        try Data("// tampered".utf8).write(to: directory.appendingPathComponent("adapter.js"))
        XCTAssertTrue(store.hasArtifact(pluginID: id))
        XCTAssertNil(store.installed(pluginID: id))
        XCTAssertNil(store.installedManifest(pluginID: id))
        try install("2", into: store)
        XCTAssertEqual(store.previous(pluginID: id)?.manifest.version, "1")
        try Data("// tampered".utf8).write(to: directory.appendingPathComponent("previous/adapter.js"))
        XCTAssertNil(store.previous(pluginID: id))
        XCTAssertThrowsError(try store.rollback(pluginID: id))
        XCTAssertEqual(store.installed(pluginID: id)?.source, "// v2")
        XCTAssertTrue(store.uninstall(pluginID: id))
        XCTAssertFalse(store.hasArtifact(pluginID: id))
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
    }

    func testPackageRollbackRestoresListingAndLeavesScriptUntouched() throws {
        let root = temporaryRoot()
        let scripts = PluginScriptStore(root: root.appendingPathComponent("Plugins"))
        let packages = PluginScriptStore(root: root.appendingPathComponent("Packages"), kind: .package)
        try install("9", into: scripts)
        let oversized = Data(repeating: 65, count: CardPlugin.maximumBytes + 1)
        XCTAssertThrowsError(try packages.install(pluginID: id, data: oversized, manifest: manifest("1", oversized))) {
            XCTAssertEqual($0 as? PluginScriptError, .tooLarge)
        }

        let repository = "https://github.com/DeanWanghewei/NotchDeck-Plugins"
        func card(_ version: String) -> Data {
            Data("""
            {"schemaVersion":1,"id":"\(id)","version":"\(version)",
             "rows":[{"label":"UTC","kind":"time","timeZone":"UTC"}]}
            """.utf8)
        }
        for version in ["1", "2"] {
            let data = card(version)
            let url = "https://raw.githubusercontent.com/DeanWanghewei/NotchDeck-Plugins/main/packages/\(id)/\(version)/plugin.json"
            let listing = PluginListing(id: id, name: "卡片 \(version)", summary: "摘要", details: "说明",
                                        systemImage: "clock", author: "作者", version: version, minimumAppVersion: "1",
                                        capabilities: [], documentationURL: URL(string: repository + "/tree/main")!,
                                        sourceURL: URL(string: repository + "/tree/main/packages")!,
                                        package: .init(format: "card-v1", url: url, sha256: PluginScriptStore.sha256Hex(data)))
            var untrusted = listing
            untrusted.sourceURL = URL(string: "https://example.com")!
            XCTAssertThrowsError(try packages.install(pluginID: id, data: data,
                                                      manifest: manifest(version, data, listing: untrusted)))
            try packages.install(pluginID: id, data: data, manifest: manifest(version, data, listing: listing))
        }
        let directory = root.appendingPathComponent("Packages/\(id)")
        for name in ["", "previous"] {
            let folder = directory.appendingPathComponent(name)
            let attributes = try FileManager.default.attributesOfItem(atPath: folder.path)
            XCTAssertEqual(attributes[.posixPermissions] as? Int, 0o700)
            for file in ["package.json", "manifest.json"] {
                let options = try FileManager.default.attributesOfItem(atPath: folder.appendingPathComponent(file).path)
                XCTAssertEqual(options[.posixPermissions] as? Int, 0o600)
            }
        }
        XCTAssertEqual(packages.installedManifest(pluginID: id)?.listing?.name, "卡片 2")
        try packages.rollback(pluginID: id)
        XCTAssertEqual(packages.installedManifest(pluginID: id)?.listing?.name, "卡片 1")
        XCTAssertEqual(packages.installed(pluginID: id)?.source, String(decoding: card("1"), as: UTF8.self))
        XCTAssertTrue(packages.uninstall(pluginID: id))
        XCTAssertEqual(scripts.installed(pluginID: id)?.source, "// v9")
    }

    func testRejectsUnsafeIDsAndSymlinkedDirectoriesOrFiles() throws {
        let root = temporaryRoot()
        let store = PluginScriptStore(root: root)
        try install("1", into: store)
        let data = Data("new".utf8)
        for unsafe in ["", ".", "..", "../demo", "demo/previous", "DEMO", String(repeating: "a", count: 65)] {
            XCTAssertThrowsError(try store.install(pluginID: unsafe, data: data, manifest: manifest("2", data)))
            XCTAssertFalse(store.uninstall(pluginID: unsafe))
        }
        let directory = root.appendingPathComponent(id)
        let shortcut = root.appendingPathComponent("linked")
        try FileManager.default.createSymbolicLink(at: shortcut, withDestinationURL: directory)
        XCTAssertNil(store.installed(pluginID: "linked"))
        XCTAssertThrowsError(try store.install(pluginID: "linked", data: data, manifest: manifest("2", data)))
        XCTAssertFalse(store.uninstall(pluginID: "linked"))
        XCTAssertEqual(store.installed(pluginID: id)?.source, "// v1")
        let original = directory.appendingPathComponent("adapter.js")
        let moved = root.appendingPathComponent("moved.js")
        try FileManager.default.moveItem(at: original, to: moved)
        try FileManager.default.createSymbolicLink(at: original, withDestinationURL: moved)
        XCTAssertNil(store.installed(pluginID: id))
    }
}
