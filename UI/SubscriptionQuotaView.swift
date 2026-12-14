import SwiftUI

struct SubscriptionQuotaView: View {
    @ObservedObject var module: SubscriptionQuotaModule
    @ObservedObject var preferences: ModulePreferences<SubscriptionQuotaPreferences>
    @Environment(\.modulePresentation) private var presentation

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var appeared = false
    @State private var selectedProvider: SubscriptionProvider?

    private var compact: Bool { presentation.displayModeID == "compact" }
    private var rings: Bool { presentation.displayModeID == "rings" }

    var body: some View {
        let accounts = module.displayedAccounts
        let providers = Self.providers(in: accounts)
        let rows = Self.accountRows(accounts, selected: selectedProvider)
        let visible = rows.flatMap { $0 }
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("订阅额度", systemImage: "chart.bar.xaxis").font(.headline)
                if accounts.count > 1 {
                    Text("\(visible.count) 个账号").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button { module.refresh() } label: {
                    Image(systemName: "arrow.clockwise")
                        .refreshTurn(!module.refreshing.isEmpty)
                }
                .buttonStyle(.plain).help("刷新所有账号的订阅额度")
                .disabled(!module.refreshing.isEmpty)
                Button { openSettings() } label: { Image(systemName: "gearshape") }
                    .buttonStyle(.plain).help("管理订阅账号")
            }
            if providers.count > 1 {
                Picker("按服务筛选", selection: $selectedProvider) {
                    Text("全部").tag(SubscriptionProvider?.none)
                    ForEach(providers) { provider in
                        Text(provider.badge).tag(Optional(provider))
                    }
                }
                .pickerStyle(.segmented).labelsHidden().controlSize(.small)
            }
            if accounts.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Text("暂无启用的订阅账号").font(.caption).foregroundStyle(.secondary)
                    Button("添加 GLM / Codex / MiniMax 账号") { openSettings() }.controlSize(.small)
                }.padding(.vertical, 8)
            }
            if rings {
                ForEach(rows, id: \.first?.id) { row in
                    if row.count == 2 {
                        ViewThatFits(in: .horizontal) {
                            HStack(alignment: .top, spacing: 8) {
                                ForEach(row) { account in
                                    accountCard(account, tile: true).frame(minWidth: 210, idealWidth: 210, maxWidth: .infinity)
                                }
                            }
                            VStack(spacing: 6) {
                                ForEach(row) { account in accountCard(account) }
                            }
                        }
                    } else if let account = row.first {
                        accountCard(account)
                    }
                }
            } else {
                ForEach(visible) { account in accountCard(account) }
            }
        }
        .opacity(reduceMotion || appeared ? 1 : 0)
        .animation(NotchMotion.unlessReducedMotion(NotchMotion.appear, reduceMotion), value: appeared)
        .animation(NotchMotion.unlessReducedMotion(NotchMotion.crossfade, reduceMotion), value: visible.map(\.id))
        .onChange(of: providers) { services in
            if let selectedProvider, services.count < 2 || !services.contains(selectedProvider) {
                self.selectedProvider = nil
            }
        }
        .onAppear { appeared = true }
    }

    static func providers(in accounts: [SubscriptionAccount]) -> [SubscriptionProvider] {
        accounts.reduce(into: []) { result, account in
            if !result.contains(account.provider) { result.append(account.provider) }
        }
    }

    /// 筛选只影响面板。选中的服务被停用时立即回到全部，避免出现空列表。
    static func accountRows(_ accounts: [SubscriptionAccount], selected: SubscriptionProvider? = nil) -> [[SubscriptionAccount]] {
        let services = providers(in: accounts)
        let visible = selected.flatMap { services.contains($0) ? [$0] : nil } ?? services
        return visible.flatMap { provider in
            let group = accounts.filter { $0.provider == provider }
            return stride(from: 0, to: group.count, by: 2).map { Array(group[$0..<min($0 + 2, group.count)]) }
        }
    }

    private func accountHeader(_ account: SubscriptionAccount, snapshot: SubscriptionQuotaSnapshot?,
                               stale: Bool) -> some View {
        let name = account.displayName(in: preferences.value.accounts, showsProvider: false)
        let service = [account.provider.title, snapshot?.plan].compactMap { $0 }.joined(separator: " · ")
        return HStack(spacing: 6) {
            Text(account.provider.badge)
                .font(.system(size: 10, weight: .semibold))
                .padding(.horizontal, 5).padding(.vertical, 2)
                .background(Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 4))
                .fixedSize().help(service)
            Text(name)
                .font(.system(size: 13, weight: .semibold))
                .lineLimit(1).truncationMode(.middle).help(name)
            Spacer(minLength: 0)
            if module.refreshing.contains(account.id) {
                ProgressView().controlSize(.mini)
            } else if let snapshot {
                let time = TimeFormat.string(snapshot.fetchedAt, style: .time)
                Text(stale ? "上次成功 \(time)" : "\(time) 更新")
                    .font(.system(size: 10).monospacedDigit())
                    .foregroundStyle(.secondary).fixedSize()
                    .help(TimeFormat.string(snapshot.fetchedAt, style: .dateTime))
            }
        }
    }

    private func accountCard(_ account: SubscriptionAccount, tile: Bool = false) -> some View {
        let snapshot = module.snapshots[account.id]
        let error = module.errors[account.id]
        let index = module.displayedAccounts.firstIndex { $0.id == account.id } ?? 0
        return VStack(alignment: .leading, spacing: compact ? 6 : 9) {
            accountHeader(account, snapshot: snapshot, stale: error != nil)
            if let snapshot {
                let windows = account.provider == .glm ? Self.orderedGLMWindows(snapshot.windows) : snapshot.windows
                if !rings {
                    ForEach(windows) { window in quotaRow(window) }
                } else if account.provider == .glm {
                    glmConcentricRings(windows, tile: tile)
                } else {
                    independentRings(windows, tile: tile)
                }
            } else if error == nil {
                Text(module.refreshing.contains(account.id) ? "正在查询…" : "等待查询")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let error {
                Label(error.message(for: account.provider), systemImage: "exclamationmark.triangle")
                    .font(.caption).fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(compact ? 7 : 10)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(compact ? 0.025 : 0.05)))
        // 账号卡片依次入场：一张跟着一张铺开，而不是整列同时出现。
        .opacity(appeared ? 1 : 0)
        .offset(y: appeared || reduceMotion ? 0 : -NotchMotion.listRise)
        .animation(reduceMotion ? NotchMotion.still : NotchMotion.stagger(index), value: appeared)
    }

    // 固定语义顺序，避免接口调换数组顺序后同一额度跳到另一层。
    static func orderedGLMWindows(_ windows: [SubscriptionQuotaWindow]) -> [SubscriptionQuotaWindow] {
        func rank(_ window: SubscriptionQuotaWindow) -> Int {
            if window.title.hasPrefix("5 小时") { return 0 }
            if window.title.hasPrefix("每周") { return 1 }
            if window.title.hasPrefix("工具调用") { return 2 }
            return 3
        }
        return windows.sorted {
            if rank($0) != rank($1) { return rank($0) < rank($1) }
            if $0.title != $1.title { return $0.title < $1.title }
            return $0.id < $1.id
        }
    }

    private func glmConcentricRings(_ ordered: [SubscriptionQuotaWindow], tile: Bool) -> some View {
        // 每组最多三层；服务新增额度时继续分组展示，不挤压内环或丢弃读数。
        return VStack(spacing: 10) {
            ForEach(Array(stride(from: 0, to: ordered.count, by: 3)), id: \.self) { start in
                let group = Array(ordered[start..<min(start + 3, ordered.count)])
                let layout = tile ? AnyLayout(VStackLayout(spacing: 10)) : AnyLayout(HStackLayout(spacing: 14))
                layout {
                    ZStack {
                        ForEach(Array(group.enumerated()), id: \.element.id) { index, window in
                            let diameter = CGFloat(88 - index * 24)
                            ZStack {
                                Circle().stroke(Color.primary.opacity(0.08), lineWidth: 6)
                                if window.fraction > 0 {
                                    Circle().trim(from: 0, to: window.fraction)
                                        .stroke(HeatScale.color(window.fraction), style: StrokeStyle(lineWidth: 6, lineCap: .round))
                                        .rotationEffect(.degrees(-90))
                                }
                            }.frame(width: diameter, height: diameter)
                                .animation(NotchMotion.unlessReducedMotion(NotchMotion.reading, reduceMotion), value: window.fraction)
                        }
                    }
                    .frame(width: 96, height: 96)
                    .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(Array(group.enumerated()), id: \.element.id) { index, window in
                            HStack(alignment: .top, spacing: 5) {
                                Text(group.count == 1 ? "环" : index == 0 ? "外" : index == group.count - 1 ? "内" : "中")
                                    .font(.system(size: 10, weight: .medium))
                                    .foregroundStyle(.secondary)
                                    .frame(width: 16, height: 16)
                                    .accessibilityHidden(true)
                                quotaDetails(window, showsBar: false)
                            }
                        }
                    }
                }
            }
        }.padding(.vertical, 3)
    }

    @ViewBuilder
    private func quotaRow(_ window: SubscriptionQuotaWindow) -> some View {
        if compact {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 7) {
                    period(window).frame(width: 68, alignment: .leading)
                    usageBar(window).frame(minWidth: 48)
                    usedText(window)
                    remainingText(window).frame(width: 52, alignment: .trailing)
                    resetText(window).frame(width: 116, alignment: .trailing)
                }
                .accessibilityElement(children: .combine)
                quotaDetails(window, showsBar: true)
            }
        } else {
            quotaDetails(window, showsBar: true)
        }
    }

    /// 上行读已用，下行读重置与剩余。长条和同心圆共享相同的数字对齐方式。
    private func quotaDetails(_ window: SubscriptionQuotaWindow, showsBar: Bool) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 7) {
                if showsBar {
                    period(window).frame(width: 68, alignment: .leading)
                    usageBar(window)
                } else {
                    period(window)
                    Spacer(minLength: 0)
                }
                usedText(window)
            }
            HStack(spacing: 3) {
                resetText(window)
                Spacer(minLength: 0)
                remainingText(window)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private func period(_ window: SubscriptionQuotaWindow) -> some View {
        Text(window.periodLabel).font(.system(size: 11, weight: .medium))
            .accessibilityLabel(window.title)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func usageBar(_ window: SubscriptionQuotaWindow) -> some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.08))
                Capsule().fill(HeatScale.color(window.fraction))
                    .frame(width: proxy.size.width * window.fraction)
            }
        }.frame(height: 5)
            .animation(NotchMotion.unlessReducedMotion(NotchMotion.reading, reduceMotion), value: window.fraction)
            .accessibilityHidden(true)
    }

    private func usedText(_ window: SubscriptionQuotaWindow) -> some View {
        HStack(spacing: 4) {
            Text("已用").font(.system(size: 10)).foregroundStyle(.secondary)
            ReadingText(text: String(format: "%.0f%%", window.usedPercent))
                .font(.system(size: compact ? 11 : 13, weight: .bold, design: .rounded))
                .foregroundStyle(window.fraction >= 0.7 ? HeatScale.color(window.fraction) : .secondary)
        }
        .fixedSize()
        .frame(minWidth: 64, alignment: .trailing)
    }

    private func remainingText(_ window: SubscriptionQuotaWindow) -> some View {
        ReadingText(text: String(format: "剩余 %.0f%%", window.remainingPercent))
            .font(.system(size: 10)).foregroundStyle(.secondary).fixedSize()
    }

    @ViewBuilder
    private func independentRings(_ windows: [SubscriptionQuotaWindow], tile: Bool) -> some View {
        let items = ForEach(windows) { window in ring(window) }
        let column = VStack(alignment: .leading, spacing: 8) { items }
        if tile {
            column
        } else if windows.count > 2 {
            // 多模型窗口仍可横向浏览，避免一个账号占满整个面板。
            ScrollView(.horizontal) {
                HStack(spacing: 8) { items }.padding(.vertical, 3)
            }
        } else {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { items }
                column
            }
        }
    }

    private func ring(_ window: SubscriptionQuotaWindow) -> some View {
        let used = String(format: "%.0f%%", window.usedPercent)
        return HStack(spacing: 9) {
            ZStack {
                Circle().stroke(Color.primary.opacity(0.08), lineWidth: 4)
                if window.fraction > 0 {
                    Circle().trim(from: 0, to: window.fraction)
                        .stroke(HeatScale.color(window.fraction), style: StrokeStyle(lineWidth: 4, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                }
                VStack(spacing: 0) {
                    Text("已用").font(.system(size: 8)).foregroundStyle(.secondary)
                    ReadingText(text: used)
                        .font(.system(size: 11, weight: .bold, design: .rounded))
                        .minimumScaleFactor(0.6).lineLimit(1)
                }.padding(3)
            }.frame(width: 40, height: 40).padding(2)
                .animation(NotchMotion.unlessReducedMotion(NotchMotion.reading, reduceMotion), value: window.fraction)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    period(window)
                    remainingText(window)
                }
                resetText(window)
            }
        }
        .frame(minWidth: 175, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private func openSettings() {
        NotificationCenter.default.post(name: AppModel.openSettingsRequest, object: module.id)
    }

    private func resetText(_ window: SubscriptionQuotaWindow) -> some View {
        TimelineView(.periodic(from: .now, by: 60)) { context in
            let help = window.resetHelpDescription(now: context.date)
            HStack(spacing: 3) {
                Image(systemName: "clock").foregroundStyle(.secondary)
                ReadingText(text: window.resetDescription(now: context.date))
                    .foregroundStyle((window.resetsAt ?? .distantPast) > context.date ? Color.primary : .secondary)
            }
            .font(.system(size: 10, weight: .medium))
            .fixedSize(horizontal: false, vertical: true)
            .help(help)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(help)
        }
    }
}
