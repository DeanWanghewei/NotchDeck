import Combine
import Foundation

/// 脚本更新完成后的热加载信号；object 为插件 id，模块据此重载并立即刷新。
extension Notification.Name {
    static let pluginScriptDidUpdate = Notification.Name("NotchDeck.pluginScriptDidUpdate")
}

struct PluginImplementation {
    let descriptor: ModuleDescriptor
    let version: String
    let makeModule: (SettingsStore) -> ModuleBox
    var installedByDefault = false
}

/// 安装/启停是主状态；版本和适配更新只能作为独立的次级提示。
enum PluginInstallationState: String, CaseIterable {
    case installed = "已安装"
    case disabled = "已停用"
    case notInstalled = "未安装"
}

/// 已安装脚本相对目录声明的状态；版本比较复用 PluginVersion 的数值语义。
enum PluginScriptState: Equatable {
    case none, notInstalled, installed(version: String), updatable(installed: String, available: String)
}

/// 目录更新不改变运行代码或安装状态；工厂、用户配置与模块生命周期分别管理。
/// 卡片和适配脚本共用显式更新队列，目录检查、内容下载和安装互相独立。
final class PluginMarketplace: ObservableObject {
    static var applicationVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
    }
    /// 打开市场页时距上次成功检查超过该间隔才自动刷新；后台从不联网。
    static let automaticCheckInterval: TimeInterval = 3600

    @Published private(set) var catalog: PluginCatalog
    @Published private(set) var lastChecked: Date?
    @Published private(set) var refreshing = false
    @Published private(set) var errorMessage: String?
    @Published private(set) var listings: [PluginListing] = []
    @Published private(set) var transfers: [String: PluginTransferState] = [:]
    @Published private(set) var checkedThisSession = false
    var updatingScript: Bool { transfers["subscriptions"]?.busy == true }
    var scriptMessage: String? { transfers["subscriptions"]?.message }
    let currentAppVersion: String

    private let bundledCatalog: PluginCatalog
    private let implementations: [PluginImplementation]
    private let settings: SettingsStore
    private let registry: ModuleRegistry
    private let fetch: PluginCatalogFetch
    private let scriptStore: PluginScriptStore
    private let scriptFetch: PluginScriptFetch
    private var lastAutomaticAttempt: Date?
    private var request: AnyCancellable?
    private let packages: PluginPackages
    private let packageFetch: PluginPackageFetch
    private var pending: [PluginListing] = []
    private var active: (id: String, token: UUID, request: AnyCancellable)?
    private struct ScriptSnapshot {
        let version: String?
        let previous: String?
        let damaged: Bool
    }
    private var scriptSnapshot: ScriptSnapshot?
    private var stopped = false

    private struct Cache: Codable {
        let catalog: PluginCatalog
        let fetchedAt: Date
    }

    init(settings: SettingsStore, registry: ModuleRegistry, implementations: [PluginImplementation],
         bundledCatalog: PluginCatalog? = nil,
         appVersion: String = PluginMarketplace.applicationVersion,
         fetch: @escaping PluginCatalogFetch = { PluginCatalogClient.fetch(completion: $0) },
         scriptStore: PluginScriptStore = .shared,
         packageStore: PluginScriptStore = .packages,
         packageFetch: @escaping PluginPackageFetch = {
             PluginDownload.fetch(url: $0, accept: "application/json", maximumBytes: CardPlugin.maximumBytes,
                                  configuration: .ephemeral, completion: $1)
         },
         scriptFetch: @escaping PluginScriptFetch = { PluginScriptClient.fetch(url: $0, completion: $1) }) {
        self.settings = settings
        self.registry = registry
        self.implementations = implementations
        self.packageFetch = packageFetch
        self.currentAppVersion = appVersion
        self.fetch = fetch
        self.scriptStore = scriptStore
        self.scriptFetch = scriptFetch
        let bundle: PluginCatalog
        do { bundle = try (bundledCatalog ?? PluginCatalog.bundled()).validated() }
        catch {
            bundle = PluginCatalog(schemaVersion: 1, plugins: [])
            errorMessage = (error as? PluginCatalogError ?? .invalidCatalog).message
        }
        self.bundledCatalog = bundle
        catalog = bundle
        settings.migratePluginInstallations(legacyIDs: implementations.map { $0.descriptor.id })
        settings.migrateStandardPlugins(ids: implementations.filter(\.installedByDefault).map { $0.descriptor.id })
        let nativeIDs = Set(implementations.map { $0.descriptor.id }).union(bundle.plugins.filter { $0.package == nil }.map(\.id))
        packages = PluginPackages(store: packageStore, settings: settings, registry: registry,
                                  host: PluginVersion(appVersion), nativeIDs: nativeIDs)
        // 按安装顺序恢复，卡片和原生组件混排时，重启不能改变未手动排序的标签页。
        for id in settings.installedPluginIDs {
            if let implementation = implementations.first(where: { $0.descriptor.id == id }) {
                let box = implementation.makeModule(settings)
                if box.id == id { registry.register(box) }
            } else {
                packages.restore(id)
            }
        }
        if let data = settings.cachedPluginCatalog,
           let cache = try? JSONDecoder().decode(Cache.self, from: data),
           let valid = try? cache.catalog.validated(), packages.accepts(valid, known: bundle.plugins) {
            catalog = valid
            lastChecked = cache.fetchedAt
        }
        rebuildListings()
    }

    deinit {
        request?.cancel()
        active?.request.cancel()
    }

    private func rebuildListings() {
        // 独立发布的脚本与原生版本分别取新。离线、暂时下架或旧目录都不能隐藏本机安装的包。
        var result = catalog.plugins
        let fallback = bundledCatalog.plugins + settings.installedPluginIDs.compactMap { packages.installed[$0] }
        for local in fallback {
            guard let index = result.firstIndex(where: { $0.id == local.id }) else {
                result.append(local)
                continue
            }
            let remote = result[index]
            guard let shipped = PluginVersion(local.version), let published = PluginVersion(remote.version) else { continue }
            var choice = shipped > published ? local : remote
            if let script = local.script, let current = PluginVersion(script.version),
               remote.script.flatMap({ PluginVersion($0.version) }).map({ current > $0 }) ?? true {
                choice.script = script
            } else if let script = remote.script {
                choice.script = script
            }
            result[index] = choice
        }
        listings = result
    }

    var unavailableInstalledIDs: [String] {
        let listed = Set(listings.map(\.id))
        return settings.installedPluginIDs.filter { !listed.contains($0) }
    }

    func hasSettings(_ id: String) -> Bool { registry.boxes.first { $0.id == id }?.makeSettings != nil }

    func isRegistered(_ id: String) -> Bool { registry.boxes.contains { $0.id == id } }

    func isEnabled(_ id: String) -> Bool {
        guard let box = registry.boxes.first(where: { $0.id == id }) else { return false }
        return isInstalled(id) && settings.config(for: id, default: box.descriptor.defaultConfig).enabled
    }

    func isInstalled(_ id: String) -> Bool { settings.installedPluginIDs.contains(id) }

    func installationState(_ id: String) -> PluginInstallationState {
        guard isInstalled(id) else { return .notInstalled }
        return isEnabled(id) ? .installed : .disabled
    }

    func filteredListings(state: PluginInstallationState?, query: String) -> [PluginListing] {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return listings.filter { entry in
            (state == nil || installationState(entry.id) == state) &&
            (query.isEmpty || [entry.name, entry.summary, entry.id].contains {
                $0.localizedCaseInsensitiveContains(query)
            })
        }
    }

    @discardableResult
    func setEnabled(_ id: String, enabled: Bool) -> Bool {
        guard !stopped, isInstalled(id),
              let box = registry.boxes.first(where: { $0.id == id }) else { return false }
        settings.updateConfig(for: id, default: box.descriptor.defaultConfig) { $0.enabled = enabled }
        registry.updateActivity(settings: settings)
        return true
    }

    func installedVersion(_ id: String) -> String? {
        guard isInstalled(id) else { return nil }
        return localVersion(id)
    }

    func localVersion(_ id: String) -> String? {
        packages.installed[id]?.version ?? implementations.first { $0.descriptor.id == id }?.version
    }

    /// 远端新版本不能阻止用户添加或重新添加随应用交付的旧版。
    func installableListing(_ id: String) -> PluginListing? {
        if let entry = listings.first(where: { $0.id == id }), entry.package != nil,
           requirement(for: entry) == nil { return entry }
        guard let entry = bundledCatalog.plugins.first(where: { $0.id == id }),
              requirement(for: entry) == nil else { return nil }
        return entry
    }

    func hasNativeUpdate(for entry: PluginListing) -> Bool {
        guard entry.package == nil, let local = localVersion(entry.id).flatMap(PluginVersion.init),
              let remote = PluginVersion(entry.version) else { return false }
        return remote > local
    }

    func requirement(for entry: PluginListing) -> String? {
        guard packages.supports(entry) else {
            return "需要 NotchDeck \(entry.minimumAppVersion) 或更新版本"
        }
        if entry.package != nil { return nil }
        guard let implementation = implementations.first(where: { $0.descriptor.id == entry.id }),
              let available = PluginVersion(implementation.version), let advertised = PluginVersion(entry.version),
              available >= advertised else { return "更新 NotchDeck 后可用" }
        return nil
    }

    /// 添加即明确启用；重新添加沿用原有位置和组件配置，不覆盖凭据。
    @discardableResult
    func install(_ id: String) -> Bool {
        guard !stopped, !isInstalled(id), let entry = installableListing(id) else { return false }
        if entry.package != nil { return enqueue(entry) }
        guard let implementation = implementations.first(where: { $0.descriptor.id == id }) else { return false }
        let box = implementation.makeModule(settings)
        guard box.id == id, registry.register(box) else { return false }
        settings.updateConfig(for: id, default: implementation.descriptor.defaultConfig) { $0.enabled = true }
        settings.setPluginInstalled(id, installed: true)
        registry.updateActivity(settings: settings)
        return true
    }

    @discardableResult
    func remove(_ id: String) -> Bool {
        guard !stopped, isInstalled(id) else { return false }
        cancelUpdate(id)
        guard packages.remove(id) else {
            transfers[id] = .failed("无法移除插件文件，请检查目录权限。")
            return false
        }
        registry.unregister(id)
        settings.setPluginInstalled(id, installed: false)
        rebuildListings()
        return true
    }

    func refresh(automatic: Bool = false) {
        guard !stopped, !refreshing else { return }
        // 文件可能在市场打开期间被清理。手动检查时重新识别需要修复的适配。
        if !automatic { scriptSnapshot = nil }
        refreshing = true
        // 自动检查是静默的：失败不弹错误横幅、不覆盖此前的提示；手动刷新保持原有反馈。
        if !automatic { errorMessage = nil }
        request = fetch { [weak self] result in
            DispatchQueue.main.async {
                guard let self, !self.stopped else { return }
                self.refreshing = false
                self.request = nil
                do {
                    let catalog = try PluginCatalog.decode(result.get())
                    guard self.packages.accepts(catalog, known: self.bundledCatalog.plugins),
                          self.packages.accepts(catalog, known: self.listings) else {
                        throw PluginCatalogError.invalidCatalog
                    }
                    let now = Date()
                    self.settings.cachedPluginCatalog = try JSONEncoder().encode(Cache(catalog: catalog, fetchedAt: now))
                    self.catalog = catalog
                    self.rebuildListings()
                    self.checkedThisSession = true
                    self.lastChecked = now
                    self.errorMessage = nil
                } catch {
                    if !automatic {
                        self.errorMessage = (error as? PluginCatalogError ?? .invalidCatalog).message
                    }
                }
            }
        }
    }

    /// 打开市场页时调用：距上次成功检查或上次自动尝试超过阈值才静默刷新，
    /// 避免 GitHub 不可用时每次翻页都重试，也避免每次打开都联网。
    func refreshIfStale() {
        let now = Date()
        let checked = lastChecked.map { now.timeIntervalSince($0) } ?? .infinity
        let attempted = lastAutomaticAttempt.map { now.timeIntervalSince($0) } ?? .infinity
        guard checked >= Self.automaticCheckInterval, attempted >= Self.automaticCheckInterval else { return }
        lastAutomaticAttempt = now
        refresh(automatic: true)
    }

    // 列表搜索和 SwiftUI 重绘只读取快照。首次访问、落盘和回退后才复验脚本文件。
    private func scriptInfo() -> ScriptSnapshot {
        if let scriptSnapshot { return scriptSnapshot }
        let id = "subscriptions"
        let version = scriptStore.installed(pluginID: id)?.manifest.version
        let info = ScriptSnapshot(version: version, previous: scriptStore.previous(pluginID: id)?.manifest.version,
                                  damaged: version == nil && scriptStore.hasArtifact(pluginID: id))
        scriptSnapshot = info
        return info
    }

    func needsScriptRepair(_ id: String) -> Bool { id == "subscriptions" && scriptInfo().damaged }

    func scriptState(for id: String) -> PluginScriptState {
        guard id == "subscriptions", let script = listings.first(where: { $0.id == id })?.script else { return .none }
        guard let version = scriptInfo().version else { return .notInstalled }
        guard let current = PluginVersion(version), let available = PluginVersion(script.version),
              current < available else { return .installed(version: version) }
        return .updatable(installed: version, available: script.version)
    }

    func bundledPackage(_ id: String) -> PluginListing? {
        bundledCatalog.plugins.first { $0.id == id && $0.package != nil && packages.supports($0) }
    }

    @discardableResult
    func installBundledPackage(_ id: String) -> Bool {
        guard !stopped, localVersion(id) == nil, let entry = bundledPackage(id) else { return false }
        return enqueue(entry)
    }

    @discardableResult
    func updatePackage(for id: String) -> Bool {
        guard !stopped, let entry = listings.first(where: { $0.id == id }),
              needsPackageUpdate(entry), requirement(for: entry) == nil else { return false }
        return enqueue(entry)
    }

    @discardableResult
    func updateScript(for id: String) -> Bool {
        guard !stopped, isInstalled(id), let entry = listings.first(where: { $0.id == id }) else { return false }
        switch scriptState(for: id) {
        case .notInstalled, .updatable: return enqueue(entry)
        default: return false
        }
    }

    private func enqueue(_ entry: PluginListing) -> Bool {
        let id = entry.id
        guard transfers[id]?.busy != true else { return false }
        if let package = entry.package, bundledPackage(id)?.package == package {
            guard let data = PluginPackages.bundledData(for: entry) else {
                transfers[id] = .failed("找不到随附插件包，请重新下载 NotchDeck。")
                return false
            }
            return apply(entry, result: .success(data))
        }
        pending.append(entry)
        transfers[id] = .queued
        startNext()
        return true
    }

    /// 串行下载避免一次发起整个目录的请求。取消、移除再安装后，旧回调不能清掉新任务。
    private func startNext() {
        guard !stopped, active == nil, !pending.isEmpty else { return }
        let entry = pending.removeFirst()
        let token = UUID()
        let completion: (Result<Data, Error>) -> Void = { [weak self] result in
            DispatchQueue.main.async {
                guard let self, self.active?.token == token else { return }
                self.active = nil
                let latest = self.listings.first { $0.id == entry.id }
                if entry.package != nil ? latest == entry : latest?.script == entry.script {
                    self.apply(entry, result: result)
                } else {
                    self.transfers[entry.id] = .failed(PluginPackageError.stale.message)
                }
                self.startNext()
            }
        }
        transfers[entry.id] = .downloading
        if let url = entry.validPackageURL {
            active = (entry.id, token, packageFetch(url) { completion($0.mapError { $0 as Error }) })
        } else if let script = entry.script, let url = URL(string: script.url) {
            active = (entry.id, token, scriptFetch(url) { completion($0.mapError { $0 as Error }) })
        } else {
            transfers[entry.id] = .failed(PluginPackageError.invalid.message)
            startNext()
        }
    }

    @discardableResult
    private func apply(_ entry: PluginListing, result: Result<Data, Error>) -> Bool {
        let id = entry.id
        do {
            let data = try result.get()
            if let script = entry.script {
                guard isInstalled(id) else { throw PluginScriptError.unavailable }
                try scriptStore.install(pluginID: id, data: data,
                                        manifest: .init(version: script.version, sha256: script.sha256, downloadedAt: Date()))
                scriptSnapshot = nil
                transfers[id] = .completed("解析适配已更新到 v\(script.version)")
                NotificationCenter.default.post(name: .pluginScriptDidUpdate, object: id)
            } else {
                let verb = isInstalled(id) ? "更新" : "安装"
                try packages.install(entry, data: data)
                rebuildListings()
                transfers[id] = .completed("已\(verb) v\(entry.version)")
            }
            return true
        } catch let error as PluginScriptError {
            transfers[id] = .failed(error.message)
        } catch let error as PluginDownload.Failure {
            switch error {
            case .network: transfers[id] = .failed("无法连接 GitHub，请检查网络后重试。")
            case .http(let status): transfers[id] = .failed("插件包暂不可用（HTTP \(status)）。")
            case .tooLarge: transfers[id] = .failed("插件包超过 64 KiB 上限。")
            }
        } catch let error as PluginPackageError {
            transfers[id] = .failed(error.message)
        } catch { transfers[id] = .failed(PluginPackageError.storage.message) }
        return false
    }

    func previousVersion(_ id: String) -> String? {
        guard isInstalled(id) else { return nil }
        return id == "subscriptions" ? scriptInfo().previous : packages.previous[id]
    }

    @discardableResult
    func rollback(_ id: String) -> Bool {
        guard !stopped, transfers[id]?.busy != true, let version = previousVersion(id) else { return false }
        do {
            if id == "subscriptions" {
                try scriptStore.rollback(pluginID: id)
                scriptSnapshot = nil
                NotificationCenter.default.post(name: .pluginScriptDidUpdate, object: id)
            } else {
                try packages.rollback(id)
                rebuildListings()
            }
            transfers[id] = .completed("已回退到 v\(version)")
            return true
        } catch {
            transfers[id] = .failed("回退失败，请检查上一版文件和目录权限。")
            return false
        }
    }

    func cancelUpdate(_ id: String) {
        pending.removeAll { $0.id == id }
        if active?.id == id {
            active?.request.cancel()
            active = nil
        }
        transfers[id] = nil
        startNext()
    }

    func shutdown() {
        stopped = true
        request?.cancel()
        request = nil
        refreshing = false
        pending.removeAll()
        active?.request.cancel()
        active = nil
        transfers = [:]
    }
}
