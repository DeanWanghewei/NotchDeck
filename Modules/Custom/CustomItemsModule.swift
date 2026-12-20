import Combine
import Foundation
import SwiftUI

/// 自定义命令的结果只发布给对应配置；更新配置会取消旧批次并重新执行。
final class CustomItemsModule: ObservableObject, NotchModule {
    /// 热力图样本：value 为 nil 表示一次失败（命令非 0 退出或超时），渲染为红色方格；
    /// date 用于按保留时长（settings.heatmapRetentionHours）裁剪旧样本
    struct CustomHeatmapSample: Equatable {
        let value: Double?
        let date: Date

        static func failure(_ date: Date = Date()) -> CustomHeatmapSample {
            CustomHeatmapSample(value: nil, date: date)
        }
        static func value(_ value: Double, _ date: Date = Date()) -> CustomHeatmapSample {
            CustomHeatmapSample(value: value, date: date)
        }
    }

    static let descriptor = ModuleDescriptor(id: "custom", title: "自定义", systemImage: "curlybraces.square",
        summary: "运行命令小部件，以文本或热力图展示")

    @Published private(set) var outputs: [String: String] = [:]
    /// 热力图子项的数值序列：命令一次输出多个数值时整体替换；只输出单个数值时按刷新累积为趋势
    @Published private(set) var samples: [String: [CustomHeatmapSample]] = [:]
    /// 执行成功但输出中未解析到数值的热力图子项
    @Published private(set) var unparsedHeatmapIDs: Set<String> = []
    @Published private(set) var isRunning = false
    @Published private(set) var lastRefresh = Date.distantPast

    /// 一次命令输出最多解析的数值个数（多值模式的解析上限）
    static let parseLimit = 90
    /// 单值历史的安全上限（24 小时 × 每 30 秒一采约 2880 个，正常由保留时长裁剪，这里兜底）
    static let maxSampleCount = 3000
    /// 有热力图子项时的后台探测间隔默认值；实际间隔取自设置（settings.customPollInterval）
    static let defaultPollInterval: TimeInterval = CustomPollInterval.defaultValue

    private let settings: SettingsStore
    /// 测试注入的固定间隔；为 nil 时跟随设置里的探测间隔
    private let injectedPollInterval: TimeInterval?
    /// 当前生效的探测间隔（秒）
    private(set) var pollInterval: TimeInterval
    private let queue = DispatchQueue(label: "com.notchdeck.custom", qos: .utility)
    private var cancellables: Set<AnyCancellable> = []
    private var pollTimer: Timer?
    var isPolling: Bool { pollTimer?.isValid == true }
    private var needsTextAfterPoll = false
    private var cancellation: Shell.Cancellation?
    private var active = false
    /// id → 生成当前历史序列的命令；命令变更后历史重新累积，避免混入旧数据
    private var sampleCommands: [String: String] = [:]

    /// - Parameter pollInterval: 注入固定间隔（测试用）；不传时跟随设置里的探测间隔
    init(settings: SettingsStore = .shared,
         pollInterval: TimeInterval? = nil) {
        self.settings = settings
        self.injectedPollInterval = pollInterval
        self.pollInterval = pollInterval ?? CustomPollInterval.normalized(settings.customPollInterval)
    }

    var isAvailable: Bool { !settings.customItems.isEmpty }
    var unavailableReason: String? { isAvailable ? nil : "未添加子项" }

    deinit {
        cancellation?.cancel()
        pollTimer?.invalidate()
    }

    func start() {
        guard !active else { return }
        active = true
        settings.$customItems
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self else { return }
                self.removeObsoleteResults()
                self.updatePolling()
                self.refresh()
            }
            .store(in: &cancellables)
        // 保留时长调整后立即裁剪已有样本，不必等下一轮命令执行
        settings.$heatmapRetentionHours
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.trimSamples() }
            .store(in: &cancellables)
        // 探测间隔调整后立即重建定时器，不必等旧定时器自然结束
        settings.$customPollInterval
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] value in
                guard let self, self.active, self.injectedPollInterval == nil else { return }
                self.pollInterval = CustomPollInterval.normalized(value)
                self.updatePolling()
            }
            .store(in: &cancellables)
        if injectedPollInterval == nil {
            pollInterval = CustomPollInterval.normalized(settings.customPollInterval)
        }
        updatePolling()
    }

    private func updatePolling() {
        let shouldPoll = active && pollInterval > 0 && settings.customItems.contains { $0.display == .heatmap }
        if shouldPoll, isPolling, pollTimer?.timeInterval == pollInterval { return }
        pollTimer?.invalidate()
        pollTimer = nil
        guard shouldPoll else { return }
        // 监控类热力图子项（如网络探测）在后台持续采样，面板关闭时趋势也能累积；
        // 文本子项不参与轮询，避免按间隔反复执行用户命令。
        pollTimer = Timer.scheduledTimer(withTimeInterval: pollInterval, repeats: true) { [weak self] _ in
            guard let self, self.active, !self.isRunning else { return }
            self.run(only: .heatmap)
        }
        pollTimer?.tolerance = pollInterval / 6
    }

    func stop() {
        active = false
        cancellation?.cancel()
        cancellation = nil
        needsTextAfterPoll = false
        isRunning = false
        cancellables.removeAll()
        pollTimer?.invalidate()
        pollTimer = nil
        outputs = [:]
        samples = [:]
        sampleCommands = [:]
        unparsedHeatmapIDs = []
    }

    func content() -> some View { CustomItemsView(module: self, settings: settings) }
    func settingsContent() -> some View { CustomModuleSettingsView(settings: settings) }

    func panelDidExpand() {
        // 展开与后台探测重叠时，只补跑本轮没采到的文本项，避免重复请求与热力图重复记点。
        if isRunning {
            needsTextAfterPoll = true
        } else {
            refresh()
        }
    }

    func panelDidCollapse() {
        needsTextAfterPoll = false
    }

    /// 面板展开 / 手动刷新 / 配置变更：执行全部子项（文本子项只有这时才跑）
    func refresh() {
        run()
    }

    /// 只在设置变动后清理已删除的子项，避免每轮探测都过滤整份历史。
    private func removeObsoleteResults() {
        let ids = Set(settings.customItems.map(\.id))
        // @Published 内容不变也会重新发布；过滤后无变化就不赋值，避免向订阅方重复推送同一序列
        let keptOutputs = outputs.filter { ids.contains($0.key) }
        if keptOutputs.count != outputs.count { outputs = keptOutputs }
        let keptSamples = samples.filter { ids.contains($0.key) }
        if keptSamples.count != samples.count { samples = keptSamples }
        let keptUnparsed = unparsedHeatmapIDs.intersection(ids)
        if keptUnparsed != unparsedHeatmapIDs { unparsedHeatmapIDs = keptUnparsed }
        sampleCommands = sampleCommands.filter { ids.contains($0.key) }
    }

    private func run(only display: CustomItem.Display? = nil) {
        guard active, settings.config(for: id).enabled else { return }
        needsTextAfterPoll = false
        cancellation?.cancel()
        let allItems = settings.customItems
        let items = display.map { mode in allItems.filter { $0.display == mode } } ?? allItems
        guard !items.isEmpty else {
            cancellation = nil
            isRunning = false
            return
        }
        let token = Shell.Cancellation()
        cancellation = token
        if !isRunning { isRunning = true }
        queue.async { [weak self] in
            var results: [String: String] = [:]
            var parsed: [String: [Double]] = [:]
            var failed: Set<String> = []
            for item in items {
                guard !token.isCancelled else { break }
                let result = Shell.execute("/bin/zsh", arguments: ["-lc", item.command],
                                           timeout: 6, cancellation: token)
                results[item.id] = Self.display(result)
                guard item.display == .heatmap else { continue }
                switch result.completion {
                case .exited(0):
                    parsed[item.id] = Self.numbers(in: result.output, limit: Self.parseLimit)
                case .cancelled:
                    break
                default:
                    // 监控类子项：非 0 退出 / 超时记为一次失败样本（红色方格），错误详情在悬停提示里
                    failed.insert(item.id)
                }
            }
            DispatchQueue.main.async {
                guard let self, self.cancellation === token,
                      self.settings.customItems == allItems else { return }
                let outputs = display == nil ? results : self.outputs.merging(results) { _, new in new }
                if outputs != self.outputs { self.outputs = outputs }
                if display != .text {
                    self.updateHeatmaps(items: items, parsed: parsed, failed: failed)
                }
                if display == .heatmap, self.needsTextAfterPoll, allItems.contains(where: { $0.display == .text }) {
                    self.run(only: .text)
                    return
                }
                self.isRunning = false
                self.cancellation = nil
                self.lastRefresh = Date()
            }
        }
    }

    private func updateHeatmaps(items: [CustomItem], parsed: [String: [Double]], failed: Set<String>) {
        let now = Date()
        let unparsed = Set(parsed.filter { $0.value.isEmpty }.keys)
        if unparsed != unparsedHeatmapIDs { unparsedHeatmapIDs = unparsed }
        var merged: [String: [CustomHeatmapSample]] = [:]
        for item in items where item.display == .heatmap {
            if failed.contains(item.id) {
                merged[item.id] = accumulated(id: item.id, command: item.command, sample: .failure(now))
            } else if let values = parsed[item.id], !values.isEmpty {
                if values.count == 1 {
                    merged[item.id] = accumulated(id: item.id, command: item.command, sample: .value(values[0], now))
                } else {
                    merged[item.id] = values.map { CustomHeatmapSample.value($0, now) }
                    // 整体替换的序列不带历史语义，清掉累积锚点
                    sampleCommands[item.id] = nil
                }
            }
        }
        let cutoff = now.addingTimeInterval(-settings.heatmapRetentionHours * 3600)
        samples = merged.mapValues { Self.trimmed($0, before: cutoff) }
    }

    /// 丢弃早于 cutoff 的样本（保留时长窗口裁剪）
    static func trimmed(_ history: [CustomHeatmapSample], before cutoff: Date) -> [CustomHeatmapSample] {
        history.filter { $0.date >= cutoff }
    }

    private func trimSamples() {
        let cutoff = Date().addingTimeInterval(-settings.heatmapRetentionHours * 3600)
        let trimmed = samples.mapValues { Self.trimmed($0, before: cutoff) }
        if trimmed != samples { samples = trimmed }
    }

    /// 追加一个样本并滚动截断；命令变更后从新序列重新开始
    private func accumulated(id: String, command: String,
                             sample: CustomHeatmapSample) -> [CustomHeatmapSample] {
        var history = sampleCommands[id] == command ? (samples[id] ?? []) : []
        history.append(sample)
        if history.count > Self.maxSampleCount {
            history.removeFirst(history.count - Self.maxSampleCount)
        }
        sampleCommands[id] = command
        return history
    }

    /// 从命令输出提取数值：token 以空白 / 逗号 / 分号分隔，支持 "42"、"3.14"、"45%" 等写法，
    /// 无法解析的 token 忽略；适配 `curl … | jq '.[]'` 之类脚本的纯数字输出。
    /// Swift 将 Windows 换行 CRLF 视为一个字符，按空白属性判断能同时兼容 CR、LF 与 CRLF。
    static func numbers(in output: String, limit: Int) -> [Double] {
        guard limit > 0 else { return [] }
        var values: [Double] = []
        for token in output.split(whereSeparator: { $0.isWhitespace || $0 == "," || $0 == ";" }) {
            var text = Substring(token)
            if text.hasSuffix("%") { text = text.dropLast() }
            guard let value = Double(text), value.isFinite else { continue }
            values.append(value)
            if values.count >= limit { break }
        }
        return values
    }

    static func display(_ result: Shell.Result) -> String {
        let output = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
        let error = result.errorOutput.trimmingCharacters(in: .whitespacesAndNewlines)
        let message: String
        switch result.completion {
        case .exited(0): message = output.isEmpty ? "（执行成功，无输出）" : output
        case .exited(let code): message = "（退出码 \(code)）\n" + (error.isEmpty ? output : error)
        case .timedOut: message = "（执行超时，已停止）"
        case .cancelled: message = "（已取消）"
        case .launchFailed: message = "（启动失败）\n" + error
        }
        return message + (result.outputTruncated ? "\n（输出过长，已截断）" : "")
    }

    func output(for item: CustomItem) -> String? { outputs[item.id] }
}
