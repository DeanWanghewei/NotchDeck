/// 原生组件由应用发布。独立卡片由市场校验后交给 CardPlugin，不能覆盖这些 id。
enum MarketplacePlugins {
    /// 原固定组件首次登记为已添加，保持新安装与升级前的默认布局。
    static let standardImplementations: [PluginImplementation] = [
        PluginImplementation(descriptor: MediaModule.descriptor, version: "1.0.0",
                             makeModule: { ModuleBox(MediaModule(settings: $0)) }, installedByDefault: true),
        PluginImplementation(descriptor: VolumeModule.descriptor, version: "1.0.0",
                             makeModule: { _ in ModuleBox(VolumeModule()) }, installedByDefault: true),
        PluginImplementation(descriptor: AppLauncherModule.descriptor, version: "1.0.0",
                             makeModule: { ModuleBox(AppLauncherModule(settings: $0)) }, installedByDefault: true),
        PluginImplementation(descriptor: SystemMonitor.descriptor, version: "1.0.0",
                             makeModule: { ModuleBox(SystemMonitor(settings: $0)) }, installedByDefault: true),
        PluginImplementation(descriptor: NodeProcessScanner.descriptor, version: "1.0.0",
                             makeModule: { ModuleBox(NodeProcessScanner(settings: $0)) }, installedByDefault: true),
        PluginImplementation(descriptor: CustomItemsModule.descriptor, version: "1.0.1",
                             makeModule: { ModuleBox(CustomItemsModule(settings: $0)) }, installedByDefault: true),
        PluginImplementation(descriptor: ClockModule.descriptor, version: "1.0.0",
                             makeModule: { ModuleBox(ClockModule(settings: $0)) }, installedByDefault: true),
    ]

    static let implementations: [PluginImplementation] = standardImplementations + [
        PluginImplementation(descriptor: SubscriptionQuotaModule.descriptor, version: "1.3.2",
                             makeModule: { ModuleBox(SubscriptionQuotaModule(settings: $0)) }),
    ]
}
