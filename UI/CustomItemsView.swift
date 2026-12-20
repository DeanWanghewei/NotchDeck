import SwiftUI

/// 自定义子项：执行用户定义的 shell 命令，按子项选择的展示方式渲染输出
struct CustomItemsView: View {
    @ObservedObject var module: CustomItemsModule
    @ObservedObject var settings = SettingsStore.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(settings.customItems) { item in
                itemCard(item)
            }
            HStack(spacing: 6) {
                if module.isRunning {
                    ProgressView()
                        .controlSize(.small)
                    Text("执行中…")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
                Spacer()
                Button {
                    module.refresh()
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 11))
                        .refreshTurn(module.isRunning)
                }
                .buttonStyle(ScalingButtonStyle())
                .foregroundStyle(.secondary)
                .help("重新执行")
                Text("在设置中添加 / 编辑子项")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
        }
    }

    private func itemCard(_ item: CustomItem) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Image(systemName: "chevron.right")
                    .font(.system(size: 8, weight: .bold))
                    .foregroundStyle(.tertiary)
                Text(item.name)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                Spacer()
                Text(item.command)
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: 160)
            }
            itemBody(item)
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(0.05)))
    }

    /// 文本子项原样显示输出；热力图子项解析出数值后渲染着色方格，
    /// 解析失败或命令出错时回退为文本，保证错误信息仍然可见。
    @ViewBuilder
    private func itemBody(_ item: CustomItem) -> some View {
        switch item.display {
        case .text:
            outputText(module.output(for: item) ?? "…")
        case .heatmap:
            if let values = module.samples[item.id], !values.isEmpty {
                CustomHeatmapView(values: values, rawText: module.output(for: item),
                                  pollInterval: module.pollInterval)
            } else {
                VStack(alignment: .leading, spacing: 3) {
                    outputText(module.output(for: item) ?? "…")
                    if module.unparsedHeatmapIDs.contains(item.id) {
                        Text("执行成功，但输出中没有解析到数字（需空格 / 逗号 / 换行分隔）")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                }
            }
        }
    }

    private func outputText(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 11, design: .monospaced))
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .lineLimit(6)
            .foregroundStyle(.primary.opacity(0.85))
    }
}

/// 热力图：数值序列渲染为**单行**着色方格（类 GitHub 贡献图的一行），颜色越深数值越高，
/// 右端为最新样本；失败样本（命令非 0 退出或超时）渲染为红色方格。
/// 样本多到一行放不下时按顺序合并相邻样本（每格取该段最后一个样本），仍保持单行。
struct CustomHeatmapView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let values: [CustomItemsModule.CustomHeatmapSample]
    /// 悬停提示展示的命令原始输出
    var rawText: String?
    /// 当前后台探测间隔（秒）；提示里告诉用户样本多久更新一次，间隔可在设置中调整
    var pollInterval: TimeInterval?

    private static let maxCellSize: CGFloat = 10
    private static let minCellSize: CGFloat = 3
    /// 格间距。不设私有：轨道与样本"恰好铺满一行"的回归测试要用它核对行宽。
    static let cellSpacing: CGFloat = 2
    /// 由浅到深的 5 档绿色：最低档保持可见（过浅在深浅两种面板上都近乎消失），
    /// 最高档为实色；数值全部相等时取最深档
    static let levelOpacities: [Double] = [0.22, 0.42, 0.62, 0.82, 1.0]
    /// 失败样本的实色红，与任何数值档位都区分开
    private static let failureColor = Color.red

    /// 单行可容纳的样本数：按最小格子尺寸估算
    static func capacity(width: CGFloat) -> Int {
        max(16, Int(width / (minCellSize + cellSpacing)))
    }

    /// 样本数超过容量时合并相邻样本：每格取该段最后一个样本（保留"最新状态"语义，失败同样可见）
    static func slots(from samples: [CustomItemsModule.CustomHeatmapSample],
                      capacity: Int) -> [CustomItemsModule.CustomHeatmapSample] {
        guard capacity > 0, samples.count > capacity else { return samples }
        let group = Int(ceil(Double(samples.count) / Double(capacity)))
        return stride(from: 0, to: samples.count, by: group).map { start in
            samples[min(start + group, samples.count) - 1]
        }
    }

    /// 格子尺寸：样本少时最大 10pt，样本多时按行宽均分（不小于 3pt）
    static func cellSize(count: Int, width: CGFloat) -> CGFloat {
        guard count > 1 else { return maxCellSize }
        return min(maxCellSize, max(minCellSize,
                                     (width - CGFloat(count - 1) * cellSpacing) / CGFloat(count)))
    }

    /// 样本右侧还放得下多少个同样大小的空轨道格。
    ///
    /// 刚添加的子项只有一个样本：孤零零一个方块看起来像功能坏了，而不是"时间线刚开始积累"。
    /// 样本右侧铺上中性轨道格，这一行从一开始就读作一条正在填充的时间线；样本越密格子越小、
    /// 轨道越短，采满后轨道为 0。轨道格与样本同尺寸，所以任何时候这一行都是一套整齐的网格。
    /// 独立成纯函数以便测试"恰好填满、不溢出"。
    static func trailingTrackCount(samples: Int, cellSize: CGFloat, width: CGFloat) -> Int {
        guard width > 0, cellSize > 0 else { return 0 }
        let pitch = cellSize + cellSpacing
        // 已占宽度 = 样本格 + 样本之间的间距；轨道与最后一个样本之间还有一格间距。
        let used = samples > 0 ? CGFloat(samples) * cellSize + CGFloat(samples) * cellSpacing : 0
        let room = width - used
        return room <= 0 ? 0 : max(0, Int(room / pitch))
    }

    /// 空轨道格的颜色：中性的轨道色，只占位、不表示任何数值——
    /// 与最低一档的绿色（0.22）和失败的红都区分得开，深浅两种面板上都看得见但抢不过样本。
    static let trackColor = Color.primary.opacity(0.07)

    /// 压缩方格只改变显示密度。色阶和摘要共享完整历史的统计，避免每格重新扫描数千个样本。
    struct Statistics {
        let range: ClosedRange<Double>?
        let failures: Int

        init(_ samples: [CustomItemsModule.CustomHeatmapSample]) {
            var low = Double.infinity
            var high = -Double.infinity
            var failures = 0
            for sample in samples {
                guard let value = sample.value else {
                    failures += 1
                    continue
                }
                low = min(low, value)
                high = max(high, value)
            }
            range = low <= high ? low...high : nil
            self.failures = failures
        }
    }

    var body: some View {
        let stats = Statistics(values)
        VStack(alignment: .leading, spacing: 5) {
            GeometryReader { proxy in
                let slots = Self.slots(from: values, capacity: Self.capacity(width: proxy.size.width))
                let size = Self.cellSize(count: slots.count, width: proxy.size.width)
                let track = Self.trailingTrackCount(samples: slots.count, cellSize: size, width: proxy.size.width)
                let corner = min(2, size * 0.4)
                HStack(alignment: .top, spacing: Self.cellSpacing) {
                    ForEach(Array(slots.enumerated()), id: \.offset) { _, sample in
                        RoundedRectangle(cornerRadius: corner, style: .continuous)
                            .fill(Self.color(for: sample, range: stats.range))
                            .frame(width: size, height: size)
                    }
                    ForEach(0..<track, id: \.self) { _ in
                        RoundedRectangle(cornerRadius: corner, style: .continuous)
                            .fill(Self.trackColor)
                            .frame(width: size, height: size)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
            .frame(height: Self.maxCellSize)
            .help(helpText)
            HStack(spacing: 8) {
                Text(summary(stats))
                    .font(.system(size: 9, design: .monospaced))
                Spacer()
                HStack(spacing: 2) {
                    Text("低")
                        .font(.system(size: 8))
                    ForEach(Self.levelOpacities, id: \.self) { opacity in
                        RoundedRectangle(cornerRadius: 1.5)
                            .fill(Color.green.opacity(opacity))
                            .frame(width: 7, height: 7)
                    }
                    Text("高")
                        .font(.system(size: 8))
                    RoundedRectangle(cornerRadius: 1.5)
                        .fill(Self.failureColor)
                        .frame(width: 7, height: 7)
                    Text("失败")
                        .font(.system(size: 8))
                }
            }
            .foregroundStyle(.secondary)
        }
        .animation(NotchMotion.unlessReducedMotion(NotchMotion.layout, reduceMotion), value: values)
    }

    private static func color(for sample: CustomItemsModule.CustomHeatmapSample, range: ClosedRange<Double>?) -> Color {
        guard let value = sample.value, let range else { return Self.failureColor }
        return Color.green.opacity(
            levelOpacities[levelIndex(for: value, minimum: range.lowerBound, maximum: range.upperBound)])
    }

    /// 数值 → 色档：区间内线性分档，最小值取 0 档（最浅），最大值取最末档（最深）；
    /// 全部相等时取最深档。独立成纯函数以便测试方向不颠倒。
    static func levelIndex(for value: Double, minimum: Double, maximum: Double) -> Int {
        let last = levelOpacities.count - 1
        guard value.isFinite, minimum.isFinite, maximum.isFinite else { return 0 }
        guard maximum > minimum, value < maximum else { return last }
        guard value > minimum else { return 0 }
        // 正负两端都可能是合法的有限数，但相减会溢出。只在溢出时等比缩小，保留极小数的精度。
        let span = maximum - minimum
        let fraction = span.isFinite ? (value - minimum) / span :
            (value / 2 - minimum / 2) / (maximum / 2 - minimum / 2)
        return Int(fraction * Double(last))
    }

    private func summary(_ stats: Statistics) -> String {
        var parts: [String] = []
        if let last = values.last {
            parts.append(last.value.map { "最新 \(Self.format($0))" } ?? "最新 失败")
        }
        if let range = stats.range {
            parts.append("高 \(Self.format(range.upperBound))")
            parts.append("低 \(Self.format(range.lowerBound))")
        }
        if stats.failures > 0 { parts.append("失败 \(stats.failures)") }
        return parts.joined(separator: " · ")
    }

    private var helpText: String {
        var lines = ["单行时间线，绿色由浅到深表示数值由低到高，右端为最新样本；红色为失败（命令非 0 退出或超时）",
                     "样本多到一行放不下时相邻样本自动合并为一格（取该段最新状态）"]
        if let pollInterval, pollInterval > 0 {
            lines.append("每 \(CustomPollInterval.label(pollInterval))探测一次（设置 → 自定义 → 热力图探测间隔可调）")
        }
        if let rawText, !rawText.isEmpty {
            lines.append("原始输出：\(rawText.prefix(400))")
        }
        return lines.joined(separator: "\n")
    }

    /// 按量级选择小数位，秒级时延（如 0.023）与百分比 / 计数都能读
    static func format(_ value: Double) -> String {
        let magnitude = abs(value)
        if magnitude >= 1e12 { return String(format: "%.4g", value) }
        if value == value.rounded(), magnitude < 1e9 { return String(Int(value)) }
        if magnitude >= 100 { return String(format: "%.0f", value) }
        if magnitude >= 10 { return String(format: "%.1f", value) }
        if magnitude >= 1 { return String(format: "%.2f", value) }
        return String(format: "%.3f", value)
    }
}
