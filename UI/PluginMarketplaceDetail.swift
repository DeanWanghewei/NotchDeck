import SwiftUI

struct PluginMarketplaceDetail: View {
    let entry: PluginListing
    @ObservedObject var marketplace: PluginMarketplace
    @ObservedObject var settings: SettingsStore
    let openSettings: (String) -> Void
    @State private var confirmRollback = false
    @State private var confirmRemoval = false

    private var id: String { entry.id }
    private var installed: Bool { marketplace.isInstalled(id) }
    private var local: String? { marketplace.localVersion(id) }
    private var state: PluginTransferState? { marketplace.transfers[id] }
    private var isCard: Bool { entry.package != nil }
    private var rollbackVersion: String? { marketplace.previousVersion(id) }

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack(alignment: .top, spacing: 14) {
                PluginMarketplaceIcon(symbol: entry.systemImage)
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 12) {
                        Text(entry.name).font(.title2.bold())
                        PluginStateBadge(state: marketplace.installationState(id))
                    }
                    Text(entry.summary).font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Text("\(entry.author)  ·  \(entry.delivery)  ·  \(id)").font(.caption).foregroundStyle(.secondary)
                }
            }
            actions
            if isCard || marketplace.hasNativeUpdate(for: entry) { versionSection }
            VStack(alignment: .leading, spacing: 10) {
                Text("功能介绍").font(.headline)
                Text(entry.details).font(.callout).fixedSize(horizontal: false, vertical: true)
                ForEach(Array(entry.capabilities.enumerated()), id: \.offset) { _, capability in
                    Label(capability, systemImage: "checkmark")
                        .font(.callout).fixedSize(horizontal: false, vertical: true)
                }
                HStack(spacing: 20) {
                    Link("使用说明 ↗", destination: entry.documentationURL)
                    Link("查看源码 ↗", destination: entry.sourceURL)
                }.font(.callout).padding(.top, 4)
            }
            if !isCard && !marketplace.hasNativeUpdate(for: entry) { versionSection }
            if installed, let script = entry.script { scriptSection(script) }
            if installed {
                Divider()
                HStack {
                    Text(isCard ? "移除会删除本机插件包和回退版本，保留布局与偏好。" : "移除会停止运行，保留布局与配置。")
                        .font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("移除插件", role: .destructive) {
                        if isCard { confirmRemoval = true } else { marketplace.remove(id) }
                    }
                }
                .confirmationDialog("移除“\(entry.name)”及其本机版本？", isPresented: $confirmRemoval,
                                    titleVisibility: .visible) {
                    Button("移除插件", role: .destructive) { marketplace.remove(id) }
                    Button("取消", role: .cancel) {}
                }
            }
        }
        .confirmationDialog("回退\(isCard ? "插件" : "解析适配")到 v\(rollbackVersion ?? "")？",
                            isPresented: $confirmRollback, titleVisibility: .visible) {
            Button("确认回退") { marketplace.rollback(id) }
            Button("取消", role: .cancel) {}
        } message: {
            Text("切换后立即生效，已有设置和启停状态会保留。本机只保留一个回退版本。")
        }
    }

    @ViewBuilder
    private var actions: some View {
        if installed {
            if marketplace.isRegistered(id) {
                let enabled = marketplace.isEnabled(id)
                HStack(spacing: 12) {
                    Button(marketplace.hasSettings(id) ? "打开设置" : "布局设置") { openSettings(id) }
                        .buttonStyle(.borderedProminent)
                    Button(enabled ? "停用插件" : "启用插件") { marketplace.setEnabled(id, enabled: !enabled) }
                    if !enabled { Text("配置已保留").font(.caption).foregroundStyle(.secondary) }
                }
            } else {
                Label("本机插件未加载，已保留配置。", systemImage: "exclamationmark.triangle")
                    .font(.callout).foregroundStyle(.secondary)
            }
        } else if let candidate = marketplace.installableListing(id) {
            let bundled = marketplace.bundledPackage(id)
            let offline = isCard && candidate.package == bundled?.package
            HStack(spacing: 10) {
                Button(offline ? "离线安装 v\(candidate.version)" : "安装 v\(candidate.version)") {
                    marketplace.install(id)
                }.buttonStyle(.borderedProminent).disabled(state?.busy == true)
                if let bundled, !offline {
                    Button("安装随附版 v\(bundled.version)") { marketplace.installBundledPackage(id) }
                        .disabled(state?.busy == true)
                } else {
                    Text("安装后启用，可随时停用").font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    private var versionSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(isCard ? "独立卡片" : "原生组件").font(.headline)
                Spacer()
                if let local { Text("本机 v\(local)").monospacedDigit() }
                Text("目录 v\(entry.version)").monospacedDigit()
            }
            if let notes = entry.releaseNotes { Text(notes) }
            if let requirement = marketplace.requirement(for: entry) {
                Label(requirement, systemImage: "arrow.up.circle")
                Text("安装新版 NotchDeck 并重新启动，已有配置会保留。")
                    .foregroundStyle(.secondary)
                Link("打开 NotchDeck 下载页 ↗", destination: PluginCatalog.releasesURL)
            }
            if isCard {
                Label("只读取本机日期与时区，无需额外权限。安装和更新时校验 SHA-256。", systemImage: "checkmark.shield")
                    .foregroundStyle(.secondary)
                if marketplace.needsPackageUpdate(entry), marketplace.requirement(for: entry) == nil {
                    Button(local == nil ? "修复插件" : "更新到 v\(entry.version)") { marketplace.updatePackage(for: id) }
                        .buttonStyle(.borderedProminent).disabled(state?.busy == true)
                }
                if installed, local == nil, let fallback = marketplace.bundledPackage(id), fallback.package != entry.package {
                    Button("使用随附版 v\(fallback.version) 修复") { marketplace.installBundledPackage(id) }
                        .disabled(state?.busy == true)
                }
                transferControls
                if let package = entry.package {
                    DisclosureGroup("查看目录包信息") {
                        VStack(alignment: .leading, spacing: 5) {
                            Text("\(package.format)  ·  最低 NotchDeck \(entry.minimumAppVersion)")
                            Text(package.url)
                            Text("SHA-256  \(package.sha256)").monospaced()
                        }.font(.caption).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            } else {
                Text(entry.script == nil ? "组件随 NotchDeck 发布。" : "组件随 NotchDeck 发布，解析适配可在下方独立更新。")
                    .foregroundStyle(.secondary)
            }
        }.font(.callout).fixedSize(horizontal: false, vertical: true)
            .padding(16).frame(maxWidth: .infinity, alignment: .leading).marketplaceCard()
    }

    private func scriptSection(_ script: PluginScriptSource) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("GLM 解析适配").font(.headline)
                Spacer()
                Text("目录 v\(script.version)").monospacedDigit()
            }
            Text(script.releaseNotes ?? "用于兼容 GLM 额度接口，安装后立即生效。")
            Text("适配脚本仅在受限环境中解析数据。更新适配不会改变组件版本。").foregroundStyle(.secondary)
            switch marketplace.scriptState(for: id) {
            case .none: EmptyView()
            case .notInstalled:
                let repair = marketplace.needsScriptRepair(id)
                Text(repair ? "本机适配已损坏，已回退到内置解析。" : "当前使用内置解析。").monospacedDigit()
                scriptButton(repair ? "修复解析适配" : "安装解析适配")
            case .installed(let version):
                Label("本机 v\(version)", systemImage: "checkmark.circle")
            case .updatable(let current, let available):
                Text("本机 v\(current) → v\(available)").monospacedDigit()
                scriptButton("更新解析适配")
            }
            transferControls
        }.font(.callout).fixedSize(horizontal: false, vertical: true)
            .padding(16).frame(maxWidth: .infinity, alignment: .leading).marketplaceCard()
    }

    private func scriptButton(_ title: String) -> some View {
        Button(title) { marketplace.updateScript(for: id) }
            .buttonStyle(.borderedProminent).disabled(state?.busy == true)
    }

    @ViewBuilder private var transferControls: some View {
        if let state {
            HStack {
                PluginTransferLabel(state: state)
                if state.busy { Button("取消") { marketplace.cancelUpdate(id) } }
            }
        }
        if let version = rollbackVersion {
            Button("回退到 v\(version)…") { confirmRollback = true }.disabled(state?.busy == true)
        }
    }
}
