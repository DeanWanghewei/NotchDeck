import SwiftUI

struct PluginUpdateCenter: View {
    @ObservedObject var marketplace: PluginMarketplace
    let showDetail: (String) -> Void

    var body: some View {
        let updates = marketplace.updates
        let ready = updates.filter(\.inApp)
        let blocked = updates.filter { !$0.inApp }
        let recent = marketplace.listings.filter {
            if case .completed = marketplace.transfers[$0.id] { return true }
            return false
        }
        VStack(alignment: .leading, spacing: 20) {
            if !ready.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("应用内更新 · \(ready.count)").font(.headline)
                        Spacer()
                        Button("全部更新") { marketplace.updateAll() }
                            .buttonStyle(.borderedProminent)
                            .disabled(ready.allSatisfy { marketplace.transfers[$0.entry.id]?.busy == true })
                    }
                    Text("更新后立即生效，保留原有设置与启停状态。可在详情中回退到上一版。")
                        .font(.callout).foregroundStyle(.secondary)
                    ForEach(ready) { item in row(item) }
                }
            }
            if !blocked.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("需升级 NotchDeck · \(blocked.count)").font(.headline)
                        Spacer()
                        Link("前往下载页 ↗", destination: PluginCatalog.releasesURL)
                    }
                    ForEach(blocked) { item in row(item) }
                }
            }
            if updates.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: marketplace.refreshing ? "arrow.clockwise" : "checkmark.circle")
                        .font(.largeTitle).foregroundStyle(.secondary)
                    Text(marketplace.refreshing ? "正在检查更新…" : "当前目录没有待更新项目").font(.headline)
                    Text("仅检查已安装的插件和解析适配。可选适配可在插件详情中安装。")
                        .font(.callout).foregroundStyle(.secondary)
                }.frame(maxWidth: .infinity).padding(.vertical, 36)
            }
            if !recent.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    Text("本次运行已完成").font(.headline)
                    ForEach(recent) { entry in
                        Button { showDetail(entry.id) } label: {
                            HStack {
                                PluginMarketplaceIcon(symbol: entry.systemImage, size: 30)
                                Text(entry.name)
                                Spacer()
                                Text(marketplace.transfers[entry.id]?.message ?? "").foregroundStyle(.secondary)
                                Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
                            }.contentShape(Rectangle()).padding(12).marketplaceCard()
                        }.buttonStyle(.plain)
                    }
                }
            }
        }
    }

    private func row(_ item: PluginUpdate) -> some View {
        let id = item.entry.id
        let transfer = item.inApp ? marketplace.transfers[id] : nil
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                Button { showDetail(id) } label: {
                    HStack(spacing: 12) {
                        PluginMarketplaceIcon(symbol: item.entry.systemImage, size: 40)
                        VStack(alignment: .leading, spacing: 5) {
                            Text(item.entry.name).font(.headline)
                            Text("\(item.kind.rawValue)   \(item.versions)").font(.callout).monospacedDigit()
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        PluginStateBadge(state: marketplace.installationState(id))
                    }.contentShape(Rectangle())
                }.buttonStyle(.plain).accessibilityHint("查看插件详情")
                if !item.inApp {
                    Button("详情") { showDetail(id) }
                } else if transfer?.busy == true {
                    Button("取消") { marketplace.cancelUpdate(id) }
                } else {
                    Button(item.current == nil ? "修复" : "更新") { marketplace.update(item) }
                }
            }
            if let note = item.notes {
                Text(note).font(.callout).fixedSize(horizontal: false, vertical: true)
            }
            if let requirement = item.requirement {
                Label(requirement, systemImage: "arrow.up.circle").font(.caption).foregroundStyle(.secondary)
            }
            if let transfer, item.inApp {
                PluginTransferLabel(state: transfer)
            }
        }.padding(16).marketplaceCard()
    }
}

struct PluginTransferLabel: View {
    let state: PluginTransferState

    var body: some View {
        HStack(spacing: 6) {
            switch state {
            case .downloading: ProgressView().controlSize(.small)
            case .queued: Image(systemName: "clock")
            case .failed: Image(systemName: "exclamationmark.triangle")
            case .completed: Image(systemName: "checkmark.circle")
            }
            Text(state.message).fixedSize(horizontal: false, vertical: true)
        }.font(.callout).foregroundStyle(.secondary)
    }
}
