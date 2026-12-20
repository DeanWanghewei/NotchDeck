import SwiftUI

struct PluginMarketplaceView: View {
    @ObservedObject var marketplace: PluginMarketplace
    @ObservedObject var settings: SettingsStore
    let openSettings: (String) -> Void
    @State private var selectedID: String?
    @State private var filter: PluginInstallationState?
    @State private var query: String
    @State private var showingUpdates: Bool

    init(marketplace: PluginMarketplace, settings: SettingsStore, selectedID: String? = nil,
         initialFilter: PluginInstallationState? = nil, initialQuery: String = "", initialUpdates: Bool = false,
         openSettings: @escaping (String) -> Void) {
        self.marketplace = marketplace
        self.settings = settings
        self.openSettings = openSettings
        _selectedID = State(initialValue: selectedID)
        _filter = State(initialValue: initialFilter)
        _showingUpdates = State(initialValue: initialUpdates)
        _query = State(initialValue: initialQuery)
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            if selectedID == nil && !showingUpdates { controls }
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    if let error = marketplace.errorMessage {
                        Label(error, systemImage: "exclamationmark.triangle")
                            .font(.callout).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if let id = selectedID, let entry = marketplace.listings.first(where: { $0.id == id }) {
                        PluginMarketplaceDetail(entry: entry, marketplace: marketplace,
                                                settings: settings, openSettings: openSettings)
                    } else if showingUpdates {
                        PluginUpdateCenter(marketplace: marketplace) { selectedID = $0 }
                    } else {
                        listing
                    }
                }
                .padding(20).frame(maxWidth: 880, alignment: .leading).frame(maxWidth: .infinity)
            }
            .id("\(selectedID ?? "")-\(filter?.rawValue ?? "")-\(showingUpdates)")
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .onAppear { marketplace.refreshIfStale() }
        .onChange(of: marketplace.listings.map(\.id)) { ids in
            if let selectedID, !ids.contains(selectedID) { self.selectedID = nil }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                if selectedID != nil {
                    Button { selectedID = nil } label: {
                        Label(showingUpdates ? "更新" : "插件市场", systemImage: "chevron.left")
                    }.buttonStyle(.plain).foregroundStyle(Color.accentColor)
                    Text("/ 插件详情").foregroundStyle(.secondary)
                } else {
                    Text("插件市场").font(.title2.weight(.semibold))
                    Spacer()
                    Picker("市场视图", selection: $showingUpdates) {
                        Text("浏览").tag(false)
                        Text("更新  \(marketplace.updates.count)").tag(true)
                    }
                    .labelsHidden().pickerStyle(.segmented).frame(width: 184)
                }
                Spacer()
                if marketplace.refreshing { ProgressView().controlSize(.small) }
                Button(marketplace.refreshing ? "检查中…" : "检查更新") { marketplace.refresh() }
                    .disabled(marketplace.refreshing)
            }
            HStack {
                Text("NotchDeck \(marketplace.currentAppVersion)")
                Link("官方插件仓库 ↗", destination: PluginCatalog.repositoryURL)
                Spacer()
                if let date = marketplace.lastChecked {
                    Text("\(marketplace.checkedThisSession ? "已检查" : "目录缓存")  \(TimeFormat.string(date, style: .dateTime))")
                        .monospacedDigit()
                } else {
                    Text("随应用提供的目录 · 离线可用")
                }
            }.font(.caption).foregroundStyle(.secondary)
        }.padding(.horizontal, 20).padding(.vertical, 18)
    }

    private var controls: some View {
        VStack(spacing: 12) {
            HStack(spacing: 8) {
                filterButton(nil, title: "全部", count: marketplace.listings.count)
                ForEach(PluginInstallationState.allCases, id: \.self) { state in
                    filterButton(state, title: state.rawValue,
                                 count: marketplace.filteredListings(state: state, query: "").count)
                }
            }
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("搜索插件名称或用途", text: $query).textFieldStyle(.plain)
                    .accessibilityLabel("搜索插件")
                if !query.isEmpty {
                    Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain).foregroundStyle(.secondary).accessibilityLabel("清除搜索")
                }
                Divider().frame(height: 14)
                Text("\(marketplace.filteredListings(state: filter, query: query).count) 个插件")
                    .font(.caption).foregroundStyle(.secondary).fixedSize()
            }.padding(9).marketplaceCard()
        }.padding(.horizontal, 20).padding(.bottom, 14)
    }

    private func filterButton(_ state: PluginInstallationState?, title: String, count: Int) -> some View {
        Button { filter = state } label: {
            HStack(spacing: 6) {
                Text(title)
                Text("\(count)").monospacedDigit().fontWeight(.semibold)
            }
            .font(.callout).frame(maxWidth: .infinity).padding(.vertical, 9)
            .foregroundStyle(filter == state ? Color.accentColor : Color.primary)
            .background(RoundedRectangle(cornerRadius: 8)
                .fill(filter == state ? Color.accentColor.opacity(0.12) : Color.primary.opacity(0.04)))
            .overlay(RoundedRectangle(cornerRadius: 8)
                .strokeBorder(filter == state ? Color.accentColor : Color.clear))
        }.buttonStyle(.plain)
            .accessibilityLabel("\(title)，\(count) 个插件")
            .accessibilityAddTraits(filter == state ? .isSelected : [])
    }

    private var listing: some View {
        let entries = marketplace.filteredListings(state: filter, query: query)
        let ready = Dictionary(uniqueKeysWithValues: marketplace.updates.filter(\.inApp).map { ($0.entry.id, $0) })
        return VStack(alignment: .leading, spacing: 8) {
            ForEach(entries) { entry in
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 10) {
                        Button { selectedID = entry.id } label: {
                            HStack(spacing: 12) {
                                PluginMarketplaceIcon(symbol: entry.systemImage, size: 38)
                                VStack(alignment: .leading, spacing: 5) {
                                    HStack(spacing: 8) {
                                        Text(entry.name).font(.headline).lineLimit(1).layoutPriority(1)
                                        Text(entry.delivery).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                    }
                                    Text(entry.summary).font(.caption).foregroundStyle(.secondary)
                                        .lineLimit(1).help(entry.summary)
                                }.frame(maxWidth: .infinity, alignment: .leading)
                                VStack(alignment: .trailing, spacing: 4) {
                                    PluginStateBadge(state: marketplace.installationState(entry.id))
                                    if let note = updateNote(for: entry) {
                                        Text(note).font(.caption2).foregroundStyle(.secondary)
                                    }
                                }.fixedSize()
                            }.contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityHint("查看插件详情")
                        quickAction(entry, update: ready[entry.id]).frame(minWidth: 64)
                        Button { selectedID = entry.id } label: {
                            Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
                                .frame(width: 12, height: 28).contentShape(Rectangle())
                        }.buttonStyle(.plain).accessibilityLabel("查看\(entry.name)详情")
                    }
                    if case .failed(let message) = marketplace.transfers[entry.id] {
                        Label(message, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.secondary)
                    }
                }.padding(12).marketplaceCard()
            }
            if entries.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "magnifyingglass").font(.title2)
                    Text(query.isEmpty ? "此状态下暂无插件" : "没有匹配的插件").font(.headline)
                    Text("切换状态筛选或修改搜索内容。").font(.callout).foregroundStyle(.secondary)
                    Button("显示全部插件") { filter = nil; query = "" }
                }.frame(maxWidth: .infinity).padding(32)
            }
            if filter == nil && query.isEmpty && !marketplace.unavailableInstalledIDs.isEmpty {
                Text("需要处理").font(.headline).padding(.top, 12)
                ForEach(marketplace.unavailableInstalledIDs, id: \.self) { id in
                    HStack {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(id).font(.headline)
                            Text("已安装 · 当前应用未提供此插件").font(.caption).foregroundStyle(.secondary)
                            if let state = marketplace.transfers[id] { PluginTransferLabel(state: state) }
                        }
                        Spacer()
                        if let version = marketplace.previousVersion(id) {
                            Button("恢复 v\(version)") { marketplace.rollback(id) }
                        }
                        Button("移除") { marketplace.remove(id) }
                    }.padding(12).marketplaceCard()
                }
            }
        }
    }

    @ViewBuilder
    private func quickAction(_ entry: PluginListing, update: PluginUpdate?) -> some View {
        let id = entry.id
        if marketplace.transfers[id]?.busy == true {
            Button("取消") { marketplace.cancelUpdate(id) }
        } else if !marketplace.isInstalled(id) {
            if marketplace.installableListing(id) != nil {
                Button("安装") { marketplace.install(id) }.buttonStyle(.borderedProminent)
            } else {
                Button("详情") { selectedID = id }
            }
        } else if let update {
            Button(update.current == nil ? "修复" : "更新") { marketplace.update(update) }
                .buttonStyle(.borderedProminent)
        } else if marketplace.isEnabled(id) {
            Button("设置") { openSettings(id) }
        } else if marketplace.isRegistered(id) {
            Button("启用") { marketplace.setEnabled(id, enabled: true) }
        } else {
            Button("详情") { selectedID = id }
        }
    }

    private func updateNote(for entry: PluginListing) -> String? {
        if let state = marketplace.transfers[entry.id], state.busy { return state.message }
        if marketplace.needsPackageUpdate(entry) {
            if marketplace.requirement(for: entry) != nil { return "需升级应用" }
            return marketplace.localVersion(entry.id) == nil ? "需要修复" : "可更新至 v\(entry.version)"
        }
        if marketplace.isInstalled(entry.id),
           case .updatable = marketplace.scriptState(for: entry.id) { return "适配可更新" }
        if marketplace.hasNativeUpdate(for: entry) { return "随应用升级" }
        if !marketplace.isInstalled(entry.id), marketplace.installableListing(entry.id) == nil { return "需升级应用" }
        return nil
    }
}

extension PluginListing {
    var delivery: String {
        if package != nil { return "独立卡片" }
        return script != nil ? "原生组件 + 适配" : "原生组件"
    }
}

struct PluginStateBadge: View {
    let state: PluginInstallationState

    private var symbol: String {
        switch state {
        case .installed: return "checkmark.circle.fill"
        case .disabled: return "pause.circle.fill"
        case .notInstalled: return "arrow.down.circle"
        }
    }

    private var tint: Color {
        switch state {
        case .installed: return .accentColor
        case .disabled: return .orange
        case .notInstalled: return .secondary
        }
    }

    var body: some View {
        Label(state.rawValue, systemImage: symbol)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(state == .disabled ? Color.primary : tint)
            .padding(.horizontal, 9).padding(.vertical, 5)
            .background(Capsule().fill(tint.opacity(0.12)))
            .overlay(Capsule().strokeBorder(tint.opacity(0.35)))
    }
}

struct PluginMarketplaceIcon: View {
    let symbol: String
    var size: CGFloat = 48
    var body: some View {
        Image(systemName: symbol).font(.system(size: size * 0.48, weight: .medium))
            .foregroundStyle(Color.accentColor).frame(width: size, height: size)
            .background(RoundedRectangle(cornerRadius: 12).fill(Color.accentColor.opacity(0.10)))
    }
}

extension View {
    func marketplaceCard() -> some View {
        background(RoundedRectangle(cornerRadius: 12).fill(Color(nsColor: .controlBackgroundColor)))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.primary.opacity(0.08)))
    }
}
