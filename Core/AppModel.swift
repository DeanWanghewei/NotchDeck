import Combine
import Foundation

/// 全局可观察状态与模块注册表
final class AppModel: ObservableObject {
    static let shared = AppModel(settings: .shared, modules: [],
                                 plugins: MarketplacePlugins.implementations)

    static let openSettingsRequest = Notification.Name("NotchDeckOpenSettings")
    static let quitRequest = Notification.Name("NotchDeckQuit")
    @Published var isExpanded = false {
        didSet {
            if isExpanded != oldValue { registry.setPanelExpanded(isExpanded) }
        }
    }
    /// 当前选中的标签页模块
    @Published var activeTabID: String?

    let registry: ModuleRegistry
    let settings: SettingsStore
    let marketplace: PluginMarketplace

    private var cancellables: Set<AnyCancellable> = []
    private var isRunning = true
    private var lastAvailability: [Bool] = []
    private var updateScheduled = false
    private var needsModuleUpdate = false

    /// 可注入组件与偏好域，测试和预览不必启动内置采集器或读取用户媒体配置。
    init(settings: SettingsStore, modules: [ModuleBox], plugins: [PluginImplementation] = [],
         catalog: PluginCatalog? = nil, appVersion: String = PluginMarketplace.applicationVersion,
         scriptStore: PluginScriptStore = .shared,
         catalogFetch: @escaping PluginCatalogFetch = { PluginCatalogClient.fetch(completion: $0) }) {
        self.settings = settings
        let registry = ModuleRegistry()
        self.registry = registry
        modules.forEach { registry.register($0) }
        marketplace = PluginMarketplace(settings: settings, registry: registry, implementations: plugins,
                                        bundledCatalog: catalog, appVersion: appVersion, fetch: catalogFetch,
                                        scriptStore: scriptStore)

        // 一轮内移除再注册同 id 的组件时，可用性可能相同，但新实例仍须启动。
        registry.$boxes
            .dropFirst()
            .sink { [weak self] _ in self?.configurationWillChange() }
            .store(in: &cancellables)
        registry.objectWillChange
            .sink { [weak self] _ in self?.scheduleModuleUpdate() }
            .store(in: &cancellables)
        settings.objectWillChange
            .sink { [weak self] _ in self?.configurationWillChange() }
            .store(in: &cancellables)
        updateModules()
    }

    private func configurationWillChange() {
        needsModuleUpdate = true
        objectWillChange.send()
        scheduleModuleUpdate()
    }

    /// 模块在主队列发布，@Published 先通知后赋值。一批采样可能连写多个字段，
    /// 下一轮只检查一次可用性，普通读数变化无需重排宿主或重启采集器。
    private func scheduleModuleUpdate() {
        guard !updateScheduled else { return }
        updateScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isRunning else { return }
            self.updateScheduled = false
            if !self.needsModuleUpdate {
                guard !self.registry.boxes.elementsEqual(self.lastAvailability, by: { $0.isAvailable() == $1 }) else { return }
                self.objectWillChange.send()
            }
            self.needsModuleUpdate = false
            self.updateModules()
        }
    }

    private func updateModules() {
        guard isRunning else { return }
        // start / stop 本身也可能改变可用性。保留派发前的值，下一轮才能发现同步变化。
        lastAvailability = registry.boxes.map { $0.isAvailable() }
        registry.updateActivity(settings: settings)
        let tabs = tabModules
        if !tabs.contains(where: { $0.id == activeTabID }) {
            let next = tabs.first?.id
            if activeTabID != next { activeTabID = next }
        }
    }

    func shutdown() {
        isRunning = false
        marketplace.shutdown()
        cancellables.removeAll()
        registry.stopAll()
    }

    // MARK: - 布局计算

    /// 全部模块，按设置中的显示顺序（未排序的按注册顺序附加在后）
    var orderedBoxes: [ModuleBox] {
        let boxes = registry.boxes
        let byID = Dictionary(uniqueKeysWithValues: boxes.map { ($0.id, $0) })
        return settings.effectiveModuleOrder(registryIDs: boxes.map(\.id)).compactMap { byID[$0] }
    }

    /// 面板三个区域共享一份有序列表，避免在每个标签按钮求值时重复过滤和排序。
    var visibleModules: [ModulePlacement: [ModuleBox]] {
        var groups: [ModulePlacement: [ModuleBox]] = [:]
        for box in orderedBoxes {
            let config = settings.config(for: box.id, default: box.descriptor.defaultConfig)
            guard config.enabled, box.isAvailable() else { continue }
            let placement = box.descriptor.presentationContext(for: config).placement
            groups[placement, default: []].append(box)
        }
        return groups
    }

    var pinnedModules: [ModuleBox] { visibleModules[.top] ?? [] }
    var tabModules: [ModuleBox] { visibleModules[.tab] ?? [] }
    var bottomModules: [ModuleBox] { visibleModules[.bottom] ?? [] }

    func presentationContext(for box: ModuleBox) -> ModulePresentationContext {
        box.descriptor.presentationContext(for: settings.config(for: box.id, default: box.descriptor.defaultConfig))
    }
}
