import AppKit
import Darwin
import SwiftUI
import XCTest

/// 由 scripts/preview-card.sh 显式传入本地工作区；常规回归不依赖另一份仓库。
@MainActor
final class CardPreviewTests: XCTestCase {
    func testPreviewLocalCardWhenRequested() throws {
        let env = ProcessInfo.processInfo.environment
        let root = env["NOTCHDECK_CARD_ROOT"]
        let id = env["NOTCHDECK_CARD_ID"]
        let output = env["NOTCHDECK_CARD_OUTPUT"]
        guard root != nil || id != nil || output != nil else { return }
        guard let root, let id, let output, PluginCatalog.isValidID(id) else {
            return XCTFail("请通过 scripts/preview-card.sh 传入本地市场路径、有效插件 id 和输出路径。")
        }
        do {
            let (entry, card) = try load(root: directory(root), id: id)
            try preview(entry, card: card, output: directory(output))
        } catch {
            XCTFail("无法预览 \(id)。\(error)")
        }
    }

    private struct PreviewError: Error, CustomStringConvertible {
        let description: String
        init(_ message: String) { description = message }
    }

    private func directory(_ path: String) throws -> URL {
        guard path.hasPrefix("/"), !path.hasPrefix("//") else {
            throw PreviewError("需要本地绝对路径。")
        }
        let url = URL(fileURLWithPath: path, isDirectory: true).resolvingSymlinksInPath()
        let values = try url.resourceValues(forKeys: [.isDirectoryKey, .volumeIsLocalKey])
        guard values.isDirectory == true, values.volumeIsLocal == true else {
            throw PreviewError("目录不存在或不在本地卷上。\(path)")
        }
        return url
    }

    /// 工作区可能来自待审查的分支。只打开固定层级的普通文件，不跟随目录或文件链接。
    private func read(_ components: [String], root: URL, limit: Int) throws -> Data {
        let path = components.joined(separator: "/")
        let directoryFlags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW
        var folder = open(root.path, directoryFlags)
        guard folder >= 0, let filename = components.last else { throw PreviewError("无法访问市场目录。") }
        defer { close(folder) }
        for name in components.dropLast() {
            let next = openat(folder, name, directoryFlags)
            guard next >= 0 else { throw PreviewError("目录缺失或包含符号链接。\(path)") }
            close(folder)
            folder = next
        }
        let fd = openat(folder, filename, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw PreviewError("文件缺失、不可读或为符号链接。\(path)") }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
              info.st_size <= limit,
              let data = try FileHandle(fileDescriptor: fd, closeOnDealloc: false).read(upToCount: limit + 1),
              data.count == info.st_size else {
            throw PreviewError("\(path) 必须是非空、无链接且不超过 \(limit) 字节的普通文件。")
        }
        return data
    }

    private func load(root: URL, id: String) throws -> (PluginListing, CardPlugin) {
        let manifest = try read(["plugins", id, "manifest.json"], root: root, limit: PluginCatalog.maximumBytes)
        let entry = try JSONDecoder().decode(PluginListing.self, from: manifest)
        guard entry.id == id else { throw PreviewError("manifest.json 中的 id 必须与目录名一致。") }
        guard let package = entry.package, entry.validPackageURL != nil,
              (try? PluginCatalog(schemaVersion: 2, plugins: [entry]).validated()) != nil else {
            throw PreviewError("manifest.json 未通过宿主校验，请检查 card-v1 格式、版本、来源地址及必填字段。")
        }
        // 路径只由已验证的 id 与数字版本构造。清单提供的远端地址仅用于格式校验。
        let data = try read(["packages", id, entry.version, "plugin.json"], root: root, limit: CardPlugin.maximumBytes)
        guard PluginScriptStore.sha256Hex(data) == package.sha256 else {
            throw PreviewError("plugin.json 的 SHA-256 与清单不符。请在市场仓库执行 python3 tools/plugin.py build \(id) 后重试。")
        }
        guard let card = try? CardPlugin.decode(data, id: id, version: entry.version) else {
            throw PreviewError("plugin.json 未通过 card-v1 校验，请检查 id、版本、字段、行数和时区。")
        }
        return (entry, card)
    }

    private func preview(_ entry: PluginListing, card: CardPlugin, output: URL) throws {
        let suite = "com.notchdeck.card-preview.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsStore(defaults: defaults)
        let box = card.makeBox(listing: entry, settings: settings)
        let makeSettings = try XCTUnwrap(box.makeSettings)
        box.setActive(true)
        box.setPanelExpanded(true)
        defer { box.setActive(false) }

        let presentation = box.descriptor.presentationContext(for: box.descriptor.defaultConfig)
        let content = box.content(in: presentation).padding(16)
        let form = Form {
            ModulePresentationSettingsView(box: box, settings: settings)
            makeSettings()
        }.formStyle(.grouped)
        let cardHeight = card.rows.reduce(CGFloat(60)) { $0 + ($1.kind == .time ? 50 : 38) }
        let settingsHeight = CGFloat(220 + 44 * card.rows.count)
        for dark in [false, true] {
            let suffix = dark ? "dark" : "light"
            try render(content, size: NSSize(width: 420, height: cardHeight), dark: dark,
                       to: output.appendingPathComponent("card-\(suffix).png"))
            try render(form, size: NSSize(width: 640, height: settingsHeight), dark: dark,
                       to: output.appendingPathComponent("settings-\(suffix).png"))
        }
        print("已校验并渲染 \(entry.name) v\(entry.version)")
    }

    private func render<V: View>(_ view: V, size: NSSize, dark: Bool, to url: URL) throws {
        let host = NSHostingView(rootView: view
            .frame(width: size.width, height: size.height, alignment: .topLeading)
            .background(dark ? Color.black : Color.white)
            .environment(\.colorScheme, dark ? .dark : .light))
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.setFrameOrigin(NSPoint(x: -10000, y: -10000))
        window.orderFront(nil)
        defer { window.orderOut(nil) }
        let ready = expectation(description: "等待预览首帧绘制")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { ready.fulfill() }
        wait(for: [ready], timeout: 2)
        host.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        try png.write(to: url, options: .atomic)
    }
}
