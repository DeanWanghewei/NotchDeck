import CryptoKit
import Darwin
import Foundation

/// 脚本沿用 Plugins/<id>/adapter.js，声明式包使用独立的 Packages/<id>/package.json。
/// 内容与 manifest 整目录原子切换；previous 只保存一份经过复验的旧版本。
final class PluginScriptStore {
    enum Kind {
        case script, package
    }

    struct Manifest: Codable, Equatable {
        let version: String
        let sha256: String
        let downloadedAt: Date
        /// 独立包回退后仍要显示该版本发布时的描述、兼容性和能力声明。
        var listing: PluginListing? = nil
    }

    struct Installed {
        let source: String
        let manifest: Manifest
    }

    static let shared = PluginScriptStore()
    static let packages = PluginScriptStore(kind: .package)
    private let root: URL
    private let kind: Kind
    private var filename: String { kind == .script ? "adapter.js" : "package.json" }
    private var maximumBytes: Int { kind == .script ? PluginScriptClient.maximumBytes : CardPlugin.maximumBytes }

    init(root: URL? = nil, kind: Kind = .script) {
        self.kind = kind
        self.root = root ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(kind == .script ? "NotchDeck/Plugins" : "NotchDeck/Packages")
    }

    static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    func hasArtifact(pluginID: String) -> Bool {
        (try? access(pluginID) { directory in directory != nil }) ?? false
    }

    func installedManifest(pluginID: String) -> Manifest? {
        installed(pluginID: pluginID)?.manifest
    }

    func installed(pluginID: String) -> Installed? {
        try? access(pluginID) { directory in
            directory.flatMap { load(pluginID, at: $0) }
        }
    }

    func previous(pluginID: String) -> Installed? {
        try? access(pluginID) { directory in
            directory.flatMap { load(pluginID, at: $0.appendingPathComponent("previous")) }
        }
    }

    func install(pluginID: String, data: Data, manifest: Manifest) throws {
        let next = try verified(pluginID, data: data, manifest: manifest)
        try access(pluginID, create: true) { directory in
            // 修复损坏版本或重装同版时，不用坏文件或同一版本覆盖已有的回退点。
            let backup = directory.flatMap { directory in
                [directory, directory.appendingPathComponent("previous")].lazy
                    .compactMap { self.load(pluginID, at: $0) }
                    .first { PluginVersion($0.manifest.version) != PluginVersion(manifest.version) }
            }
            try replace(pluginID, current: next, previous: backup, existing: directory != nil)
        }
    }

    func rollback(pluginID: String) throws {
        try access(pluginID) { directory in
            guard let directory,
                  let saved = load(pluginID, at: directory.appendingPathComponent("previous")) else {
                throw PluginScriptError.unavailable
            }
            // 回退消费旧版本；不把被撤销版本重新放入 previous。
            try replace(pluginID, current: saved, previous: nil, existing: true)
        }
    }

    @discardableResult
    func uninstall(pluginID: String) -> Bool {
        (try? access(pluginID) { directory in
            if let directory { try FileManager.default.removeItem(at: directory) }
            return true
        }) ?? false
    }

    private func verified(_ pluginID: String, data: Data, manifest: Manifest) throws -> Installed {
        guard data.count <= maximumBytes else { throw PluginScriptError.tooLarge }
        guard Self.sha256Hex(data) == manifest.sha256 else { throw PluginScriptError.checksumMismatch }
        guard PluginVersion(manifest.version) != nil, manifest.listing.map({ $0.id == pluginID }) ?? true,
              let source = String(data: data, encoding: .utf8), !source.isEmpty else {
            throw PluginScriptError.unavailable
        }
        if kind == .package {
            // 目录刷新不能替换本地包的元数据。回退前也按同一约束复验，拒绝串包或不可信的来源。
            guard let listing = manifest.listing, listing.version == manifest.version,
                  listing.package?.sha256 == manifest.sha256,
                  (try? PluginCatalog(schemaVersion: 2, plugins: [listing]).validated()) != nil,
                  (try? CardPlugin.decode(data, id: pluginID, version: manifest.version)) != nil else {
                throw PluginScriptError.unavailable
            }
        }
        return Installed(source: source, manifest: manifest)
    }

    private func load(_ pluginID: String, at directory: URL) -> Installed? {
        guard (try? directoryExists(directory)) == true,
              let encoded = read(directory.appendingPathComponent("manifest.json"), limit: PluginCatalog.maximumBytes),
              let manifest = try? JSONDecoder().decode(Manifest.self, from: encoded),
              let data = read(directory.appendingPathComponent(filename), limit: maximumBytes) else { return nil }
        return try? verified(pluginID, data: data, manifest: manifest)
    }

    /// lstat 不跟随链接，避免通过插件目录或 previous 越界读写。
    private func directoryExists(_ directory: URL) throws -> Bool {
        var info = stat()
        if lstat(directory.path, &info) != 0 {
            if errno == ENOENT { return false }
            throw PluginScriptError.storage
        }
        guard info.st_mode & S_IFMT == S_IFDIR, info.st_uid == getuid() else { throw PluginScriptError.storage }
        return true
    }

    /// 同一根目录可被多个实例访问。把读取旧版本、选择回退点、切换目录放在同一把锁内。
    private func access<T>(_ pluginID: String, create: Bool = false, _ body: (URL?) throws -> T) throws -> T {
        guard PluginCatalog.isValidID(pluginID) else { throw PluginScriptError.storage }
        if try !directoryExists(root) {
            guard create else { return try body(nil) }
            do {
                try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true,
                                                        attributes: [.posixPermissions: 0o700])
            } catch { throw PluginScriptError.storage }
            guard try directoryExists(root) else { throw PluginScriptError.storage }
        }
        let lock = open(root.appendingPathComponent(".lock").path, O_CREAT | O_RDWR | O_NOFOLLOW, 0o600)
        guard lock >= 0 else { throw PluginScriptError.storage }
        defer { close(lock) }
        var info = stat()
        guard fstat(lock, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == getuid(), info.st_nlink == 1, flock(lock, LOCK_EX) == 0 else {
            throw PluginScriptError.storage
        }
        defer { flock(lock, LOCK_UN) }
        let directory = root.appendingPathComponent(pluginID)
        return try body(directoryExists(directory) ? directory : nil)
    }

    /// 在打开的文件描述符上检查类型和大小，拒绝软硬链接、管道以及读取期间增长的文件。
    private func read(_ url: URL, limit: Int) -> Data? {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(),
              info.st_nlink == 1, info.st_size <= limit,
              let data = try? FileHandle(fileDescriptor: fd, closeOnDealloc: false).read(upToCount: limit + 1),
              data.count == info.st_size else { return nil }
        return data
    }

    /// 先在同卷私有目录写完两版，最后一次 rename 提交。任一步失败都只清理暂存目录。
    private func replace(_ pluginID: String, current: Installed, previous: Installed?, existing: Bool) throws {
        let staging = root.appendingPathComponent(".install-\(UUID().uuidString)")
        guard mkdir(staging.path, 0o700) == 0 else { throw PluginScriptError.storage }
        defer { try? FileManager.default.removeItem(at: staging) }
        do {
            try write(current, to: staging)
            if let previous {
                let backup = staging.appendingPathComponent("previous")
                guard mkdir(backup.path, 0o700) == 0 else { throw PluginScriptError.storage }
                try write(previous, to: backup)
            }
            let flags = UInt32(existing ? RENAME_SWAP : RENAME_EXCL)
            guard renamex_np(staging.path, root.appendingPathComponent(pluginID).path, flags) == 0 else {
                throw PluginScriptError.storage
            }
        } catch let error as PluginScriptError {
            throw error
        } catch { throw PluginScriptError.storage }
    }

    private func write(_ version: Installed, to directory: URL) throws {
        let manifest = try JSONEncoder().encode(version.manifest)
        guard manifest.count <= PluginCatalog.maximumBytes else { throw PluginScriptError.tooLarge }
        for (name, data) in [(filename, Data(version.source.utf8)), ("manifest.json", manifest)] {
            let fd = open(directory.appendingPathComponent(name).path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
            guard fd >= 0 else { throw PluginScriptError.storage }
            defer { close(fd) }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
            try handle.write(contentsOf: data)
            try handle.synchronize()
        }
    }
}
