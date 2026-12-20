import Combine
import Foundation

typealias PluginPackageFetch = (URL, @escaping (Result<Data, PluginDownload.Failure>) -> Void) -> AnyCancellable

enum PluginPackageError: Error {
    case invalid, storage, incompatible, conflict, stale

    var message: String {
        switch self {
        case .invalid: return "插件包校验失败，请重新检查更新。"
        case .storage: return "无法写入插件目录，请检查磁盘空间和权限。"
        case .incompatible: return "当前版本的 NotchDeck 不支持这个插件包。"
        case .conflict: return "插件标识或版本与本机记录冲突，已保留原版本。"
        case .stale: return "目录已变更，请确认新版本后重试。"
        }
    }
}

/// 只从已复验的本地清单恢复实例。启动不依赖远端目录，目录刷新也不会改变运行中的模块。
final class PluginPackages {
    private let store: PluginScriptStore
    private let settings: SettingsStore
    private let registry: ModuleRegistry
    private let host: PluginVersion?
    private let reserved: Set<String>
    private var boxes: [String: ModuleBox] = [:]
    private(set) var installed: [String: PluginListing] = [:]
    private(set) var previous: [String: String] = [:]

    init(store: PluginScriptStore, settings: SettingsStore, registry: ModuleRegistry,
         host: PluginVersion?, nativeIDs: Set<String>) {
        self.store = store
        self.settings = settings
        self.registry = registry
        self.host = host
        reserved = nativeIDs.union(registry.boxes.map(\.id)).union(["subscriptions"])
    }

    func restore(_ id: String) {
        guard !reserved.contains(id) else { return }
        loadPrevious(id)
        guard let artifact = store.installed(pluginID: id), let entry = artifact.manifest.listing,
              let card = try? CardPlugin.decode(Data(artifact.source.utf8), id: id, version: entry.version)
        else { return }
        installed[id] = entry
        guard supports(entry) else { return }
        let box = card.makeBox(listing: entry, settings: settings)
        if registry.register(box) { boxes[id] = box }
    }

    func accepts(_ catalog: PluginCatalog, known: [PluginListing]) -> Bool {
        for item in catalog.plugins {
            if item.package != nil && reserved.contains(item.id) { return false }
            for prior in [known.first(where: { $0.id == item.id }), installed[item.id]].compactMap({ $0 }) {
                // 旧客户端重新编码缓存会丢弃未知的 package 字段。只有宿主登记过的原生 id 可信。
                guard prior.package != nil else { continue }
                guard item.package != nil else { return false }
                if PluginVersion(prior.version) == PluginVersion(item.version), prior.package != item.package {
                    return false
                }
            }
        }
        return true
    }

    func supports(_ entry: PluginListing) -> Bool {
        guard let host, let minimum = PluginVersion(entry.minimumAppVersion) else { return false }
        return host >= minimum
    }

    private func loadPrevious(_ id: String) {
        previous[id] = nil
        guard let backup = store.previous(pluginID: id), let entry = backup.manifest.listing,
              supports(entry)
        else { return }
        previous[id] = entry.version
    }

    static func bundledData(for entry: PluginListing) -> Data? {
        guard entry.validPackageURL != nil,
              let url = Bundle(for: PluginMarketplace.self).url(forResource: "plugin", withExtension: "json",
                          subdirectory: "packages/\(entry.id)/\(entry.version)") else { return nil }
        return try? Data(contentsOf: url)
    }

    func install(_ entry: PluginListing, data: Data) throws {
        guard let source = entry.package else { throw PluginPackageError.invalid }
        if let current = installed[entry.id], let version = PluginVersion(current.version),
           let next = PluginVersion(entry.version), next <= version { throw PluginPackageError.conflict }
        try activate(entry, data: data) {
            let manifest = PluginScriptStore.Manifest(version: entry.version, sha256: source.sha256,
                                                      downloadedAt: Date(), listing: entry)
            try store.install(pluginID: entry.id, data: data, manifest: manifest)
        }
    }

    func rollback(_ id: String) throws {
        guard let artifact = store.previous(pluginID: id), let entry = artifact.manifest.listing,
              previous[id] == entry.version else { throw PluginPackageError.invalid }
        try activate(entry, data: Data(artifact.source.utf8)) { try store.rollback(pluginID: id) }
    }

    /// 先验证并构建新实例，再提交磁盘事务。以下步骤均在主线程同步完成，旧实例在提交成功前一直可用。
    private func activate(_ entry: PluginListing, data: Data, commit: () throws -> Void) throws {
        let id = entry.id
        guard !reserved.contains(id), registry.boxes.first(where: { $0.id == id }) === boxes[id]
        else { throw PluginPackageError.conflict }
        guard supports(entry) else { throw PluginPackageError.incompatible }
        guard data.count <= CardPlugin.maximumBytes, PluginScriptStore.sha256Hex(data) == entry.package?.sha256,
              let card = try? CardPlugin.decode(data, id: id, version: entry.version) else { throw PluginPackageError.invalid }
        let box = card.makeBox(listing: entry, settings: settings)
        guard box.id == id, box.descriptor.presentation.isValid else { throw PluginPackageError.invalid }
        do { try commit() } catch { throw PluginPackageError.storage }
        guard registry.register(box, replacing: boxes[id]) else { throw PluginPackageError.conflict }
        installed[id] = entry
        boxes[id] = box
        loadPrevious(id)
        // 只有全新安装和明确重装才启用，更新、修复和回退保留用户停用状态。
        if !settings.installedPluginIDs.contains(id) {
            settings.updateConfig(for: id, default: box.descriptor.defaultConfig) { $0.enabled = true }
            settings.setPluginInstalled(id, installed: true)
        }
        registry.updateActivity(settings: settings)
    }

    func remove(_ id: String) -> Bool {
        // 包损坏且已下架时缺少两份目录记录，仍要清理本机目录和可能存在的回退点。
        guard !reserved.contains(id) else { return true }
        guard store.uninstall(pluginID: id) else { return false }
        boxes[id] = nil
        installed[id] = nil
        previous[id] = nil
        return true
    }
}
