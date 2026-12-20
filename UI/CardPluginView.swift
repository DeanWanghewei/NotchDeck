import SwiftUI

struct CardPluginView: View {
    @ObservedObject var module: CardPluginModule
    @ObservedObject var preferences: ModulePreferences<CardPluginPreferences>

    var body: some View {
        // 当前标签才会挂载时间线。读数在视图内刷新，避免每秒触发整个注册表的变更通知。
        if let interval = module.refreshInterval {
            TimelineView(.periodic(from: Self.anchor(at: Date(), interval: interval), by: interval)) { context in
                rows(at: context.date)
            }
            .id(interval)
        } else {
            // 收起动画期间仍需保持与展开时相同的布局。
            rows(at: Date())
        }
    }

    /// 对齐整分钟，避免在 xx:59 展开时到下一分钟的 xx:59 才刷新。
    static func anchor(at date: Date, interval: TimeInterval) -> Date {
        let epoch = date.timeIntervalSinceReferenceDate
        return Date(timeIntervalSinceReferenceDate: (epoch / interval).rounded(.down) * interval)
    }

    private func rows(at date: Date) -> some View {
        VStack(spacing: 8) {
            ForEach(module.card.rows.indices, id: \.self) { index in
                let row = module.card.rows[index]
                if index > 0 { Divider() }
                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: row.label).font(.headline).lineLimit(1)
                        if row.kind == .time {
                            // 跨日时仅比较时分容易误判当地日期。
                            Text("\(TimeFormat.string(date, style: .date, timeZone: row.timeZone)) \(TimeFormat.weekday(date, timeZone: row.timeZone))")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                    Spacer(minLength: 0)
                    Text(row.value(at: date, showSeconds: preferences.value.showSeconds))
                        .font(.system(size: row.kind == .time ? 22 : 15, weight: .medium, design: .rounded)
                            .monospacedDigit())
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                        .layoutPriority(1)
                }
                .accessibilityElement(children: .combine)
                .help(row.timeZone.localizedName(for: .generic, locale: Locale(identifier: "zh_CN")) ?? row.timeZone.identifier)
            }
        }
        .padding(12)
        .background(.quaternary, in: RoundedRectangle(cornerRadius: 12))
    }
}

struct CardPluginSettingsView: View {
    let card: CardPlugin
    @ObservedObject var preferences: ModulePreferences<CardPluginPreferences>

    var body: some View {
        Section("信息卡") {
            if card.hasTime {
                Toggle("显示秒数", isOn: preferences.binding(for: \.showSeconds))
            }
            ForEach(card.rows.indices, id: \.self) { index in
                let row = card.rows[index]
                LabeledContent(row.label,
                               value: row.timeZone.localizedName(for: .generic, locale: Locale(identifier: "zh_CN"))
                                   ?? row.timeZone.identifier)
            }
            if let error = preferences.saveError {
                Text(error).font(.caption).foregroundStyle(.red)
            }
        }
    }
}
