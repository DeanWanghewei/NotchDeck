import Carbon.HIToolbox
import Combine
import Darwin
import SwiftUI
import XCTest

final class ShellTests: XCTestCase {
    func testExitStatusStderrAndEmptySuccess() {
        let result = Shell.execute("/bin/sh", arguments: ["-c", "printf out; printf problem >&2; exit 7"])
        XCTAssertEqual(result.completion, .exited(7))
        XCTAssertEqual(result.output, "out")
        XCTAssertEqual(result.errorOutput, "problem")
        XCTAssertEqual(Shell.run("/usr/bin/true", arguments: []), "")
        XCTAssertNil(Shell.run("/usr/bin/false", arguments: []))
    }

    func testHardTimeoutKillsUncooperativeProcessGroup() throws {
        let start = ProcessInfo.processInfo.systemUptime
        let result = Shell.execute("/bin/sh", arguments: ["-c",
            "trap '' TERM; /bin/sleep 20 & child=$!; printf '%s' \"$child\"; wait"], timeout: 0.25)
        XCTAssertEqual(result.completion, .timedOut)
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - start, 2)
        let child = try XCTUnwrap(pid_t(result.output))
        let state = Shell.run("/bin/ps", arguments: ["-p", String(child), "-o", "stat="])
        // 已退出或等待 init 回收的僵尸均不再执行用户命令。
        XCTAssertTrue(state == nil || state?.contains("Z") == true)
    }

    func testExitedParentCannotLeavePipeReaderBlocked() {
        let start = ProcessInfo.processInfo.systemUptime
        let result = Shell.execute("/bin/sh", arguments: ["-c", "/bin/sleep 20 & exit 0"], timeout: 0.2)
        XCTAssertEqual(result.completion, .timedOut)
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - start, 2)
    }

    func testLargeOutputIsBoundedAndStillDrained() {
        let result = Shell.execute("/bin/sh", arguments: ["-c",
            "/usr/bin/yes x | /usr/bin/head -c 1048576; /usr/bin/yes y | /usr/bin/head -c 1048576 >&2"],
            outputLimit: 1024)
        XCTAssertEqual(result.completion, .exited(0))
        XCTAssertEqual(result.output.utf8.count, 1024)
        XCTAssertEqual(result.errorOutput.utf8.count, 1024)
        XCTAssertTrue(result.outputTruncated)
    }

    func testContinuousOutputStillTimesOut() {
        let result = Shell.execute("/usr/bin/yes", arguments: ["x"], timeout: 0.2, outputLimit: 512)
        XCTAssertEqual(result.completion, .timedOut)
        XCTAssertTrue(result.outputTruncated)
    }

    func testCancellationInterruptsRunningCommand() {
        let cancellation = Shell.Cancellation()
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.1) { cancellation.cancel() }
        let result = Shell.execute("/bin/sleep", arguments: ["20"], cancellation: cancellation)
        XCTAssertEqual(result.completion, .cancelled)
    }

    func testLaunchFailureAndLossyUTF8() {
        let missing = Shell.execute("/notchdeck-nonexistent-executable", arguments: [])
        XCTAssertEqual(missing.completion, .launchFailed(ENOENT))
        let result = Shell.execute("/bin/sh", arguments: ["-c", "printf '\\377ok'"])
        XCTAssertEqual(result.completion, .exited(0))
        XCTAssertTrue(result.output.hasSuffix("ok"))
    }
}

/// 样本带时间戳后，测试统一比较值投影（[Double?]，nil = 失败）
private func heatmapValues(_ samples: [CustomItemsModule.CustomHeatmapSample]?) -> [Double?] {
    (samples ?? []).map(\.value)
}

final class SettingsAndLifecycleTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suite: String!

    override func setUp() {
        suite = "com.notchdeck.tests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)!
    }

    override func tearDown() { defaults.removePersistentDomain(forName: suite) }

    func testAKeySurvivesRestartAndInvalidStoredValuesDoNotCrash() {
        let settings = SettingsStore(defaults: defaults)
        settings.hotKeyCode = UInt32(kVK_ANSI_A)
        XCTAssertEqual(SettingsStore(defaults: defaults).hotKeyCode, UInt32(kVK_ANSI_A))
        defaults.set(-1, forKey: "settings.hotKeyCode")
        defaults.set(-1, forKey: "settings.hotKeyModifiers")
        let restored = SettingsStore(defaults: defaults)
        XCTAssertEqual(restored.hotKeyCode, UInt32(kVK_ANSI_I))
        XCTAssertEqual(restored.hotKeyModifiers, UInt32(cmdKey | shiftKey))
    }

    func testModuleOrderPersistsNormalizesAndIgnoresBoundaryMoves() {
        let settings = SettingsStore(defaults: defaults)
        let registryIDs = ["media", "volume", "apps", "system", "node", "custom"]
        // 未设置排序时按注册顺序原样输出
        XCTAssertEqual(settings.effectiveModuleOrder(registryIDs: registryIDs), registryIDs)
        // 上移一位，与重启后读取一致
        settings.moveModule("system", offset: -1, registryIDs: registryIDs)
        XCTAssertEqual(settings.effectiveModuleOrder(registryIDs: registryIDs),
                       ["media", "volume", "system", "apps", "node", "custom"])
        XCTAssertEqual(SettingsStore(defaults: defaults).moduleOrder,
                       ["media", "volume", "system", "apps", "node", "custom"])
        // 边界移动不写入任何变更
        settings.moveModule("media", offset: -1, registryIDs: registryIDs)
        settings.moveModule("custom", offset: 1, registryIDs: registryIDs)
        XCTAssertEqual(settings.moduleOrder,
                       ["media", "volume", "system", "apps", "node", "custom"])
        // 历史遗留未知 id 被剔除，新增模块按注册顺序附加在后
        defaults.set(["custom", "gone", "media"], forKey: "settings.moduleOrder")
        let restored = SettingsStore(defaults: defaults)
        XCTAssertEqual(restored.effectiveModuleOrder(registryIDs: registryIDs),
                       ["custom", "media", "volume", "apps", "system", "node"])
    }

    func testRegistryStartsOnceAndStopsDisabledOrUnavailableModules() {
        let settings = SettingsStore(defaults: defaults)
        let registry = ModuleRegistry()
        let module = LifecycleModule()
        registry.register(module)
        registry.register(module)
        registry.updateActivity(settings: settings)
        registry.updateActivity(settings: settings)
        XCTAssertEqual(registry.boxes.count, 1)
        XCTAssertEqual(module.starts, 1)
        settings.updateConfig(for: module.id) { $0.enabled = false }
        registry.updateActivity(settings: settings)
        XCTAssertEqual(module.stops, 1)
        settings.updateConfig(for: module.id) { $0.enabled = true }
        registry.updateActivity(settings: settings)
        module.isAvailable = false
        registry.updateActivity(settings: settings)
        XCTAssertEqual(module.starts, 2)
        XCTAssertEqual(module.stops, 2)
    }

    @MainActor
    func testChangedCustomCommandDiscardsOldResultsAndRunsNewCommand() {
        let settings = SettingsStore(defaults: defaults)
        let old = CustomItem(name: "test", command: "/bin/sleep 2; printf stale")
        settings.customItems = [old]
        let module = CustomItemsModule(settings: settings)
        module.start()
        defer { module.stop() }
        let updated = expectation(description: "New configuration finishes")
        var observed: [String] = []
        let subscription = module.$outputs.sink { output in
            if let value = output[old.id] {
                observed.append(value)
                if value == "fresh" { updated.fulfill() }
            }
        }
        module.refresh()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
            var replacement = old
            replacement.command = "printf fresh"
            settings.customItems = [replacement]
        }
        wait(for: [updated], timeout: 3)
        XCTAssertFalse(observed.contains("stale"))
        withExtendedLifetime(subscription) {}
    }

    @MainActor
    func testDisabledCustomModuleDoesNotExecuteAndStopDiscardsResults() {
        let settings = SettingsStore(defaults: defaults)
        settings.customItems = [CustomItem(name: "test", command: "/bin/sleep 1; printf stale")]
        settings.updateConfig(for: "custom") { $0.enabled = false }
        let module = CustomItemsModule(settings: settings)
        module.start()
        module.refresh()
        XCTAssertFalse(module.isRunning)
        settings.updateConfig(for: "custom") { $0.enabled = true }
        module.refresh()
        XCTAssertTrue(module.isRunning)
        module.stop()
        let settled = expectation(description: "Cancelled completion delivered")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { settled.fulfill() }
        wait(for: [settled], timeout: 2)
        XCTAssertFalse(module.isRunning)
        XCTAssertTrue(module.outputs.isEmpty)
    }

    func testCustomItemLegacyDecodingFallsBackToText() throws {
        // 旧版本持久化数据没有 display 字段，缺失时回退为文本展示而不是解码失败
        let legacy = #"{"id":"abc","name":"IP","command":"echo 1"}"#
        let item = try JSONDecoder().decode(CustomItem.self, from: Data(legacy.utf8))
        XCTAssertEqual(item.display, .text)
        XCTAssertEqual(item.name, "IP")
        let restored = try JSONDecoder().decode(CustomItem.self, from: JSONEncoder().encode(item))
        XCTAssertEqual(restored, item)
        let heatmap = try JSONDecoder().decode(
            CustomItem.self,
            from: Data(#"{"id":"def","name":"热力","command":"seq 5","display":"heatmap"}"#.utf8))
        XCTAssertEqual(heatmap.display, .heatmap)
    }

    func testNumbersParsesSeparatedTokensAndIgnoresOthers() {
        XCTAssertEqual(CustomItemsModule.numbers(in: "12 0.5,7%\nabc -3;x", limit: 10), [12, 0.5, 7, -3])
        XCTAssertEqual(CustomItemsModule.numbers(in: "no digits here", limit: 10), [])
        XCTAssertEqual(CustomItemsModule.numbers(in: "", limit: 10), [])
        let many = (1...20).map(String.init).joined(separator: "\n")
        XCTAssertEqual(CustomItemsModule.numbers(in: many, limit: 5), [1, 2, 3, 4, 5])
        XCTAssertEqual(CustomItemsModule.numbers(in: many, limit: 0), [])
    }

    func testHeatmapLevelDarkerForLargerValue() {
        let levels = (0...100).map { CustomHeatmapView.levelIndex(for: Double($0), minimum: 0, maximum: 100) }
        // 数值越大色档不降低；最小值最浅、最大值最深、中间单调不减
        XCTAssertEqual(levels.first, 0)
        XCTAssertEqual(levels.last, CustomHeatmapView.levelOpacities.count - 1)
        XCTAssertEqual(levels, levels.sorted())
        // 全部相等时取最深档；越界值被钳制
        XCTAssertEqual(CustomHeatmapView.levelIndex(for: 5, minimum: 5, maximum: 5),
                       CustomHeatmapView.levelOpacities.count - 1)
        XCTAssertEqual(CustomHeatmapView.levelIndex(for: -3, minimum: 0, maximum: 100), 0)
        XCTAssertEqual(CustomHeatmapView.levelIndex(for: 130, minimum: 0, maximum: 100),
                       CustomHeatmapView.levelOpacities.count - 1)
    }

    @MainActor
    func testHeatmapSingleValueAccumulatesAndResetsOnCommandChange() {
        let settings = SettingsStore(defaults: defaults)
        let item = CustomItem(name: "heat", command: "printf 5", display: .heatmap)
        settings.customItems = [item]
        let module = CustomItemsModule(settings: settings, pollInterval: 60)
        module.start()
        defer { module.stop() }

        let first = expectation(description: "首次执行产生一个样本")
        let second = expectation(description: "再次执行累积第二个样本")
        let reset = expectation(description: "命令变更后历史重新累积")
        var cancellables = Set<AnyCancellable>()
        module.$samples.sink { samples in
            let values = heatmapValues(samples[item.id])
            // 用序列内容而非元素个数判定，使命令重置后的单元素序列不会重复满足 first
            if values == [5] { first.fulfill() }
            if values == [5, 5] { second.fulfill() }
            if values == [6] { reset.fulfill() }
        }.store(in: &cancellables)

        module.refresh()
        wait(for: [first], timeout: 5)
        module.refresh()
        wait(for: [second], timeout: 5)
        XCTAssertEqual(heatmapValues(module.samples[item.id]), [5, 5])

        var replaced = item
        replaced.command = "printf 6"
        settings.customItems = [replaced]
        wait(for: [reset], timeout: 5)
        XCTAssertEqual(heatmapValues(module.samples[item.id]), [6])
    }

    @MainActor
    func testHeatmapFailureRecordsRedSampleThenRecovers() {
        let settings = SettingsStore(defaults: defaults)
        let marker = NSTemporaryDirectory() + "notchdeck-recovery-" + UUID().uuidString
        defer { try? FileManager.default.removeItem(atPath: marker) }
        // 同一条命令首次失败（建标记文件）、再次执行成功：失败样本与成功样本在同一序列累积
        let command = "if [ -f \"\(marker)\" ]; then printf 3; else touch \"\(marker)\"; exit 7; fi"
        let item = CustomItem(name: "probe", command: command, display: .heatmap)
        settings.customItems = [item]
        let module = CustomItemsModule(settings: settings, pollInterval: 60)
        module.start()
        defer { module.stop() }
        let failed = expectation(description: "非 0 退出记为失败样本")
        let recovered = expectation(description: "恢复成功后继续累积")
        var cancellables = Set<AnyCancellable>()
        module.$samples.sink { samples in
            let values = heatmapValues(samples[item.id])
            if values == [nil] { failed.fulfill() }
            if values == [nil, 3] { recovered.fulfill() }
        }.store(in: &cancellables)
        module.refresh()
        wait(for: [failed], timeout: 5)
        module.refresh()
        wait(for: [recovered], timeout: 5)
    }

    @MainActor
    func testHeatmapItemsArePolledInBackgroundWithoutManualRefresh() {
        let settings = SettingsStore(defaults: defaults)
        let item = CustomItem(name: "probe", command: "printf 9", display: .heatmap)
        settings.customItems = [item]
        // 缩短轮询间隔验证后台采样；不手动 refresh，只靠定时器驱动
        let module = CustomItemsModule(settings: settings, pollInterval: 0.3)
        module.start()
        defer { module.stop() }
        let polled = expectation(description: "定时器完成首次采样")
        var cancellables = Set<AnyCancellable>()
        module.$samples.sink { samples in
            if heatmapValues(samples[item.id]).isEmpty == false { polled.fulfill() }
        }.store(in: &cancellables)
        wait(for: [polled], timeout: 5)
        XCTAssertEqual(heatmapValues(module.samples[item.id]), [9])
    }

    @MainActor
    func testHeatmapRunsMultiLineScript() {
        let settings = SettingsStore(defaults: defaults)
        // 多行脚本：编辑器支持粘贴多行命令，整串交给 zsh -lc 执行
        let script = """
        for i in 1 2 3; do
          echo $i
        done
        """
        let item = CustomItem(name: "lines", command: script, display: .heatmap)
        settings.customItems = [item]
        let module = CustomItemsModule(settings: settings, pollInterval: 60)
        module.start()
        defer { module.stop() }
        let done = expectation(description: "多行脚本执行完成并按行解析为多值")
        var cancellables = Set<AnyCancellable>()
        module.$samples.sink { samples in
            if heatmapValues(samples[item.id]) == [1, 2, 3] { done.fulfill() }
        }.store(in: &cancellables)
        module.refresh()
        wait(for: [done], timeout: 5)
    }

    func testHeatmapSlotsCompressLongHistoryIntoSingleRow() {
        // 240 个样本超过单行容量时按相邻合并，仍保持一行且包含最新样本
        let base = Date()
        let history = (0..<240).map { CustomItemsModule.CustomHeatmapSample.value(Double($0), base) }
        let slots = CustomHeatmapView.slots(from: history, capacity: 89)
        XCTAssertLessThanOrEqual(slots.count, 89)
        // 分组大小 ceil(240/89) = 3：第一格取第 3 个样本（下标 2），最后一格包含最新样本
        XCTAssertEqual(slots.first?.value, 2)
        XCTAssertEqual(slots.last?.value, 239)
        // 失败样本在合并段末尾时保留红色语义
        var withFailure = history
        withFailure[239] = .failure(base)
        let failureSlots = CustomHeatmapView.slots(from: withFailure, capacity: 89)
        XCTAssertNil(failureSlots.last?.value)
        // 未超容量时原样返回
        XCTAssertEqual(CustomHeatmapView.slots(from: Array(history.prefix(80)), capacity: 89).count, 80)
    }

    /// 空轨道与样本同处一行：无论样本多少，"样本 + 轨道"都恰好铺满行宽——不溢出、不挤到第二行，
    /// 留白也不够再放下一个格子；样本采满后轨道为 0，刚添加时是一个样本带一长串轨道。
    func testHeatmapTrackFillsTheRowWithoutOverflowing() {
        let spacing = CustomHeatmapView.cellSpacing
        for width in [CGFloat(200), 360, 488] {
            let capacity = CustomHeatmapView.capacity(width: width)
            for count in [1, 2, 3, 8, 20, 40, 60, capacity, capacity * 2] {
                // 与视图一致：超过单行容量的样本先按相邻合并，再算格子尺寸与轨道。
                let samples = (0..<count).map { CustomItemsModule.CustomHeatmapSample.value(Double($0), Date()) }
                let merged = CustomHeatmapView.slots(from: samples, capacity: capacity)
                if count <= capacity { XCTAssertEqual(merged.count, count, "未超容量的样本不应被合并") }
                let size = CustomHeatmapView.cellSize(count: merged.count, width: width)
                let track = CustomHeatmapView.trailingTrackCount(samples: merged.count, cellSize: size, width: width)
                let cells = CGFloat(merged.count + track)
                // 实际行宽 = 全部格子 + 格间间距（样本与轨道之间也隔一格）。
                let row = cells * size + (cells - 1) * spacing
                XCTAssertLessThanOrEqual(row, width + 0.001, "\(count) 个样本 @\(width)pt：溢出到第二行")
                XCTAssertGreaterThan(row + size + spacing, width, "\(count) 个样本 @\(width)pt：留白还够放一个格子")
            }
        }
        // 刚添加子项：一个样本后面跟着一长串轨道。
        XCTAssertGreaterThan(CustomHeatmapView.trailingTrackCount(samples: 1, cellSize: 10, width: 488), 30)
        // 采满后轨道消失。
        let full = CustomHeatmapView.capacity(width: 488)
        XCTAssertEqual(CustomHeatmapView.trailingTrackCount(samples: full,
                                                           cellSize: CustomHeatmapView.cellSize(count: full, width: 488),
                                                           width: 488), 0)
        // 没有样本时整行都是轨道——一条空的时间线。
        XCTAssertEqual(CustomHeatmapView.trailingTrackCount(samples: 0, cellSize: 10, width: 488),
                       Int(488 / (10 + CustomHeatmapView.cellSpacing)))
        // 非法输入不产生轨道。
        XCTAssertEqual(CustomHeatmapView.trailingTrackCount(samples: 3, cellSize: 0, width: 488), 0)
        XCTAssertEqual(CustomHeatmapView.trailingTrackCount(samples: 3, cellSize: 10, width: 0), 0)
    }

    func testHeatmapSamplesOlderThanRetentionWindowAreTrimmed() {
        let now = Date()
        let history = [
            CustomItemsModule.CustomHeatmapSample.value(1, now.addingTimeInterval(-3 * 3600)),
            CustomItemsModule.CustomHeatmapSample.value(2, now.addingTimeInterval(-1 * 3600)),
            CustomItemsModule.CustomHeatmapSample.failure(now),
        ]
        let kept = CustomItemsModule.trimmed(history, before: now.addingTimeInterval(-2 * 3600))
        XCTAssertEqual(kept.count, 2)
        XCTAssertEqual(kept.first?.value, 2)
        XCTAssertNil(kept.last?.value)
    }

    func testHeatmapValueFormattingMatchesMagnitude() {
        XCTAssertEqual(CustomHeatmapView.format(62), "62")
        XCTAssertEqual(CustomHeatmapView.format(0.023), "0.023")
        XCTAssertEqual(CustomHeatmapView.format(45.3), "45.3")
        XCTAssertEqual(CustomHeatmapView.format(1234.4), "1234")
        XCTAssertEqual(CustomHeatmapView.format(1234.6), "1235")
        XCTAssertEqual(CustomHeatmapView.format(-0.5), "-0.500")
    }

    @MainActor
    func testHeatmapSuccessWithoutNumbersIsMarkedUnparsed() {
        let settings = SettingsStore(defaults: defaults)
        let item = CustomItem(name: "heat", command: "printf ok", display: .heatmap)
        settings.customItems = [item]
        let module = CustomItemsModule(settings: settings)
        module.start()
        defer { module.stop() }
        let done = expectation(description: "执行完成")
        var cancellables = Set<AnyCancellable>()
        module.$outputs.sink { outputs in
            if outputs[item.id] != nil { done.fulfill() }
        }.store(in: &cancellables)
        module.refresh()
        wait(for: [done], timeout: 5)
        XCTAssertEqual(module.outputs[item.id], "ok")
        XCTAssertTrue(module.unparsedHeatmapIDs.contains(item.id))
        XCTAssertNil(module.samples[item.id])
    }
}

private final class LifecycleModule: ObservableObject, NotchModule {
    static let descriptor = ModuleDescriptor(id: "fixture", title: "fixture", systemImage: "circle", summary: "测试组件")
    var isAvailable = true
    var starts = 0
    var stops = 0
    func start() { starts += 1 }
    func stop() { stops += 1 }
    func content() -> some View { EmptyView() }
}

final class MediaAndMonitoringTests: XCTestCase {
    @MainActor
    func testUnconfiguredMediaDoesNotPoll() throws {
        let suite = "NotchDeckTests.Media.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let module = MediaModule(settings: SettingsStore(defaults: defaults))
        module.start()
        defer { module.stop() }
        XCTAssertTrue(module.noSourceConfigured)
        XCTAssertFalse(module.isPolling)
    }

    func testStreamDecoderHandlesSplitUTF8AndSkipsDamagedOrOversizedFrames() throws {
        let decoder = MediaStreamDecoder(lineLimit: 96)
        var tracks: [MediaTrack?] = []
        func consume(_ chunk: Data) { decoder.consume(chunk) { tracks.append($0) } }
        let first = Data("{\"payload\":{\"title\":\"现场\",\"duration\":20,\"elapsedTime\":25}}\n".utf8)
        let split = try XCTUnwrap(first.firstIndex(of: 0xE7)) + 1
        consume(first[..<split])
        XCTAssertTrue(tracks.isEmpty)
        consume(first[split...])
        consume(Data(repeating: 32, count: 97))
        consume(Data("{\"payload\":{\"title\":\"超限行的后半段\"}}\n坏数据\n{\"payload\":{}}\n".utf8))
        XCTAssertEqual(tracks.count, 2)
        let live = try XCTUnwrap(tracks.first ?? nil)
        XCTAssertEqual(live.title, "现场")
        XCTAssertTrue(live.viaAdapter)
        XCTAssertEqual(live.elapsed, 20)
        XCTAssertNil(tracks.last ?? nil)
    }

    func testInvalidAdapterNumbersDoNotOverflowPIDOrProgress() throws {
        let track = try XCTUnwrap(MediaModule.track(fromAdapterJSON: [
            "title": "直播", "duration": Double.greatestFiniteMagnitude,
            "elapsedTime": Double.infinity, "processIdentifier": Int.max
        ]))
        XCTAssertEqual(track.duration, 0)
        XCTAssertEqual(track.elapsed, 0)
        XCTAssertTrue(track.appName.isEmpty)
    }

    @MainActor
    func testVolumePublishesOnlyChangedSnapshots() {
        let module = VolumeModule()
        var changes = 0
        let subscription = module.objectWillChange.sink { changes += 1 }
        defer { subscription.cancel() }
        let snapshot = VolumeSnapshot(volume: 40, muted: true, canSetVolume: true, canMute: true)
        module.apply(snapshot)
        module.apply(snapshot)
        XCTAssertEqual(changes, 1)
        XCTAssertEqual(module.volume, 40)
        XCTAssertTrue(module.muted && module.canSetVolume && module.canMute)
        module.apply(VolumeSnapshot())
        XCTAssertEqual(changes, 2)
        XCTAssertFalse(module.canSetVolume)
    }

    func testGeneratedMediaScriptWithFixtureApplication() throws {
        // 执行实际 JXA 脚本，但用普通 JS 对象替代应用，避免自动化授权与播放器副作用。
        let fixture = """
        const fixtureApplication = function() { return {
            running: function() { return true; },
            playerState: function() { return 'playing'; },
            playerPosition: function() { return 12.5; },
            currentTrack: function() { return {
                name: function() { return 'Song | live'; }, artist: function() { return 'Artist'; },
                album: function() { return 'Album'; }, duration: function() { return 120000; },
                artworkUrl: function() { return 'https://example.com/art.jpg'; }
            }; }
        }; };
        """
        let result = Shell.execute("/usr/bin/osascript", arguments: ["-l", "JavaScript", "-e",
            fixture + "\n" + Scripting.infoScript(for: "com.spotify.client")
                .replacingOccurrences(of: "Application(", with: "fixtureApplication(")])
        XCTAssertEqual(result.completion, .exited(0), result.errorOutput)
        let track = try XCTUnwrap(Scripting.parse(result.output, bundleID: "com.spotify.client"))
        XCTAssertEqual(track.title, "Song | live")
        XCTAssertEqual(track.duration, 120)
        XCTAssertTrue(track.isPlaying)
    }

    @MainActor
    func testNativeSystemSamplingPublishesUsableData() {
        let monitor = SystemMonitor()
        let sampled = expectation(description: "Native sample")
        let subscription = monitor.$stats.dropFirst().first().sink { stats in
            XCTAssertGreaterThan(stats.memoryTotal, 0)
            XCTAssertGreaterThan(stats.memoryUsed, 0)
            XCTAssertGreaterThan(stats.diskTotal, 0)
            XCTAssertTrue((0...1).contains(stats.cpuUsage))
            XCTAssertTrue(stats.cpuHistory.isEmpty)
            sampled.fulfill()
        }
        monitor.start()
        defer { monitor.stop() }
        wait(for: [sampled], timeout: 3)
        withExtendedLifetime(subscription) {}
    }

    @MainActor
    func testScannerFindsOwnedListeningSocket() throws {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(descriptor, 0)
        defer { close(descriptor) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        XCTAssertEqual(bound, 0)
        XCTAssertEqual(listen(descriptor, 1), 0)
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let named = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(descriptor, $0, &length) }
        }
        XCTAssertEqual(named, 0)
        let port = Int(UInt16(bigEndian: address.sin_port))
        let scanner = NodeProcessScanner()
        let found = expectation(description: "Owned TCP listener found")
        let subscription = scanner.$processes.dropFirst().first().sink { processes in
            XCTAssertTrue(processes.contains { $0.pid == getpid() && $0.port == port })
            XCTAssertTrue(processes.allSatisfy { $0.identity.uid == getuid() })
            found.fulfill()
        }
        scanner.start()
        defer { scanner.stop() }
        wait(for: [found], timeout: 10)
        withExtendedLifetime(subscription) {}
    }

    func testMediaMetadataPreservesSeparatorsAndSpotifyDurationUsesSeconds() throws {
        let title = "Song | Part \"2\"\n现场"
        let raw = try JSONSerialization.data(withJSONObject: [
            "title": title, "artist": "A|B", "album": "Live", "isPlaying": true,
            "elapsed": 75.5, "duration": 180000, "artworkURL": "https://example.com/cover.jpg"
        ])
        let spotify = try XCTUnwrap(Scripting.parse(String(decoding: raw, as: UTF8.self), bundleID: "com.spotify.client"))
        XCTAssertEqual(spotify.title, title)
        XCTAssertEqual(spotify.artist, "A|B")
        XCTAssertEqual(spotify.duration, 180)
        XCTAssertFalse(spotify.viaAdapter)
        XCTAssertEqual(spotify.elapsed, 75.5)
        let music = try XCTUnwrap(Scripting.parse(String(decoding: raw, as: UTF8.self), bundleID: "com.apple.Music"))
        XCTAssertEqual(music.duration, 180000)
    }

    func testMalformedMediaAndRawArtwork() {
        XCTAssertNil(Scripting.parse("not JSON", bundleID: "com.apple.Music"))
        XCTAssertEqual(Scripting.artworkData("«data JPEGFFD8FF»\n"), Data([0xff, 0xd8, 0xff]))
        XCTAssertNil(Scripting.artworkData("«data JPEGXYZ»"))
        XCTAssertNil(Scripting.artworkData(""))
    }

    func testRatesUseElapsedTimeAnd64BitCounters() {
        var sample = NetworkRateSample()
        let initial: UInt64 = 9_000_000_000
        XCTAssertNil(sample.update([1: NetworkCounter(inBytes: initial, outBytes: initial)], at: 10))
        let rate = sample.update([1: NetworkCounter(inBytes: initial + 2000, outBytes: initial + 1000)], at: 12)
        XCTAssertEqual(rate?.down, 1000)
        XCTAssertEqual(rate?.up, 500)
        let idle = sample.update([1: NetworkCounter(inBytes: initial + 2000, outBytes: initial + 1000)], at: 13)
        XCTAssertEqual(idle?.down, 0)
        XCTAssertEqual(idle?.up, 0)
    }

    func testCounterResetNewInterfaceAndWakeDoNotSpike() {
        var sample = NetworkRateSample()
        _ = sample.update([1: NetworkCounter(inBytes: 1000, outBytes: 1000)], at: 1)
        let reset = sample.update([1: NetworkCounter(inBytes: 0, outBytes: 0),
                                   2: NetworkCounter(inBytes: 99999, outBytes: 99999)], at: 2)
        XCTAssertNil(reset)
        XCTAssertNil(sample.update([1: NetworkCounter(inBytes: 9000, outBytes: 9000)], at: 100))
    }

    func testMachTicksKeepUnsignedBitPatternAndRejectIncompleteCores() {
        let raw: [integer_t] = [.min, -1, 0, 1]
        raw.withUnsafeBufferPointer { ticks in
            XCTAssertEqual(CPUSample.ticks(ticks, coreCount: 1), [[1 << 31, UInt32.max, 0, 1]])
            XCTAssertNil(CPUSample.ticks(ticks, coreCount: 2))
        }
        XCTAssertNil(CPUSample.coreUsage(previous: [[0, 1, 2]], current: [[1, 2, 3, 4]]))
        XCTAssertNil(CPUSample.coreUsage(previous: [[1, 2, 3, 4]], current: [[]]))
    }

    @MainActor
    func testCPUTrendNeedsTwoReadingsAndClampsThePathToItsBounds() {
        let size = CGSize(width: 420, height: 40)
        for samples in [[], [0.75]] {
            XCTAssertTrue(UsageAreaChart(label: "CPU", samples: samples).linePath(in: size).isEmpty)
        }
        let chart = UsageAreaChart(label: "CPU", samples: [-0.1, 1.2, 0.25])
        let line = chart.linePath(in: size)
        XCTAssertEqual(line.boundingRect, CGRect(origin: .zero, size: size))
        XCTAssertEqual(line.currentPoint, CGPoint(x: 420, y: 30))
    }

    func testCPUTickWrapDoesNotUnderflow() {
        XCTAssertEqual(CPUSample.usage(previous: [UInt32.max - 4, 0, 20, 0], current: [5, 0, 30, 0]), 0.5)
        XCTAssertEqual(CPUSample.usage(previous: [1, 2, 3, 4], current: [1, 2, 3, 4]), 0)
    }

    // MARK: 悬停明细（iStat 对齐）：每核占用 / 内存构成 / 挂载卷

    func testCPUCoreUsageWeightsTicksAndRejectsCountMismatch() {
        // 两个核各差分 100 ticks：核 0 忙 20%（user10/sys10/idle80），核 1 满载（user50/sys50/idle0）
        let previous: [[UInt32]] = [[10, 10, 80, 0], [0, 0, 0, 0]]
        let current: [[UInt32]] = [[20, 20, 160, 0], [50, 50, 0, 0]]
        let result = CPUSample.coreUsage(previous: previous, current: current)
        XCTAssertEqual(result?.cores.first ?? 0, 0.2, accuracy: 1e-9)
        XCTAssertEqual(result?.cores.last ?? 0, 1.0, accuracy: 1e-9)
        XCTAssertEqual(result?.cores.count ?? 0, 2)
        XCTAssertEqual(result?.usage ?? 0, 0.6, accuracy: 1e-9)   // 1 - 80/200
        XCTAssertEqual(result?.user ?? 0, 0.3, accuracy: 1e-9)    // (10+50)/200，nice 计入用户态
        XCTAssertEqual(result?.system ?? 0, 0.3, accuracy: 1e-9)  // (10+50)/200
        // 单核 tick 回绕仍正确；核数不一致 / 零差分周期返回 nil 由调用方丢弃
        let wrapped = CPUSample.coreUsage(previous: [[UInt32.max - 4, 0, 20, 0]],
                                          current: [[5, 0, 30, 0]])
        XCTAssertEqual(wrapped?.cores.first ?? 0, 0.5, accuracy: 1e-9)
        XCTAssertNil(CPUSample.coreUsage(previous: [[0, 0, 0, 0]], current: [[0, 0, 0, 0], [0, 0, 0, 0]]))
        XCTAssertNil(CPUSample.coreUsage(previous: [[1, 1, 1, 1]], current: [[1, 1, 1, 1]]))
    }

    func testVolumeUsageSortedRootFirstThenName() {
        let volumes = [
            VolumeUsage(name: "Backup", usedBytes: 1, totalBytes: 10),
            VolumeUsage(name: "Macintosh HD", usedBytes: 2, totalBytes: 10, isRoot: true),
            VolumeUsage(name: "ADATA", usedBytes: 3, totalBytes: 10),
        ]
        XCTAssertEqual(VolumeUsage.sorted(volumes).map(\.name), ["Macintosh HD", "ADATA", "Backup"])
    }

    func testHeatScaleRunsCoolToWarmWithExactStopsAndMidpoints() {
        // 端点：低负载冷（蓝分量主导）、高负载暖（红分量主导）
        let cold = HeatScale.components(0)
        let hot = HeatScale.components(1)
        XCTAssertGreaterThan(cold.2, cold.0)
        XCTAssertGreaterThan(hot.0, hot.2)
        // 0...0.3 段中点（0.15）按 stop 端点线性插值：r=0.2, g=0.68, b=0.95
        let mid = HeatScale.components(0.15)
        XCTAssertEqual(mid.0, 0.2, accuracy: 1e-9)
        XCTAssertEqual(mid.1, 0.68, accuracy: 1e-9)
        XCTAssertEqual(mid.2, 0.95, accuracy: 1e-9)
        // 越界钳制到端点色
        XCTAssertEqual(HeatScale.components(-1).0, cold.0, accuracy: 1e-9)
        XCTAssertEqual(HeatScale.components(2).0, hot.0, accuracy: 1e-9)
    }

    @MainActor
    func testNativeDetailSamplingFillsCoreBreakdownAndVolumes() {
        let monitor = SystemMonitor()
        // 首个采样周期没有差分（每核为空），等到第二次发布再断言明细字段
        let detailed = expectation(description: "Second sample fills detail fields")
        let subscription = monitor.$stats.dropFirst(2).first().sink { stats in
            XCTAssertFalse(stats.cpuCores.isEmpty, "每核占用应从第二次采样开始可用")
            XCTAssertEqual(stats.cpuHistory, [stats.cpuUsage])
            XCTAssertTrue(stats.cpuCores.allSatisfy { (0...1).contains($0) })
            XCTAssertEqual(stats.memoryUsed, stats.memoryApp + stats.memoryWired + stats.memoryCompressed)
            XCTAssertLessThanOrEqual(stats.memoryUsed + stats.memoryCached, stats.memoryTotal)
            XCTAssertGreaterThanOrEqual(stats.loadAverage, 0)
            XCTAssertFalse(stats.volumes.isEmpty)
            XCTAssertEqual(stats.volumes.first?.isRoot, true, "根卷应排在首位")
            XCTAssertTrue(stats.volumes.allSatisfy { $0.totalBytes > 0 && $0.usedBytes <= $0.totalBytes })
            detailed.fulfill()
        }
        monitor.start()
        defer { monitor.stop() }
        wait(for: [detailed], timeout: 6)
        withExtendedLifetime(subscription) {}
    }

    // MARK: 电池增强（iStats 对齐）：时间估算 / 设计循环上限 / 电压电流

    func testBatteryTimeFormattingMatchesIStatsStyle() {
        XCTAssertEqual(BatteryAndSwap.formatTime(minutes: 204), "3:24")
        XCTAssertEqual(BatteryAndSwap.formatTime(minutes: 65), "1:05")
        XCTAssertEqual(BatteryAndSwap.formatTime(minutes: 1), "0:01")
        XCTAssertEqual(BatteryAndSwap.formatTime(minutes: 0), nil)
        XCTAssertEqual(BatteryAndSwap.formatTime(minutes: -5), nil)
        XCTAssertEqual(BatteryAndSwap.formatTime(minutes: 99 * 60 + 59), "99:59")
        XCTAssertEqual(BatteryAndSwap.formatTime(minutes: 99 * 60 + 60), "99+ 小时")
    }

    func testBatteryTimeDescriptionCoversDischargeChargeAndPluggedStates() {
        // 放电且有估算
        XCTAssertEqual(BatteryAndSwap.timeDescription(isCharging: false, isPlugged: false,
                                                     timeToEmptyMinutes: 204, timeToFullMinutes: 0),
                       "剩余 3:24")
        // 充电且有充满估算
        XCTAssertEqual(BatteryAndSwap.timeDescription(isCharging: true, isPlugged: true,
                                                     timeToEmptyMinutes: 0, timeToFullMinutes: 72),
                       "1:12 充满")
        // 用电池但尚未估出 / 接电源未充电 / 充电早期未估出 → 无描述（由"估算中"兜底）
        XCTAssertNil(BatteryAndSwap.timeDescription(isCharging: false, isPlugged: false,
                                                    timeToEmptyMinutes: 0, timeToFullMinutes: 0))
        XCTAssertNil(BatteryAndSwap.timeDescription(isCharging: false, isPlugged: true,
                                                    timeToEmptyMinutes: 0, timeToFullMinutes: 0))
        XCTAssertNil(BatteryAndSwap.timeDescription(isCharging: true, isPlugged: true,
                                                    timeToEmptyMinutes: 0, timeToFullMinutes: 0))
    }

    func testCycleFractionUsesDesignLimitAndClamps() {
        XCTAssertEqual(BatteryAndSwap.cycleFraction(count: 85, design: 1000) ?? -1, 0.085, accuracy: 1e-9)
        XCTAssertNil(BatteryAndSwap.cycleFraction(count: 85, design: 0))
        XCTAssertEqual(BatteryAndSwap.cycleFraction(count: 1200, design: 1000) ?? 0, 1)
        XCTAssertEqual(BatteryAndSwap.cycleFraction(count: -3, design: 1000) ?? 1, 0)
    }

    func testBatteryWattsFromMillivoltsAndMilliamps() {
        // 12460 mV × 1234 mA ≈ 15.38 W（取绝对值，放电为负电流）
        XCTAssertEqual(BatteryAndSwap.watts(voltageMV: 12460, amperageMA: 1234) ?? 0, 15.38, accuracy: 0.01)
        XCTAssertEqual(BatteryAndSwap.watts(voltageMV: 12460, amperageMA: -987) ?? 0, 12.30, accuracy: 0.01)
        XCTAssertNil(BatteryAndSwap.watts(voltageMV: 0, amperageMA: 1234))
        XCTAssertNil(BatteryAndSwap.watts(voltageMV: 12460, amperageMA: 0))
    }

    func testThermalPressureLabelsAndWarningGate() {
        XCTAssertEqual(ThermalPressure.label(.nominal), "正常")
        XCTAssertEqual(ThermalPressure.label(.fair), "适度")
        XCTAssertEqual(ThermalPressure.label(.serious), "重度")
        XCTAssertEqual(ThermalPressure.label(.critical), "严重")
        XCTAssertFalse(ThermalPressure.needsWarning(.nominal))
        XCTAssertTrue(ThermalPressure.needsWarning(.fair))
        XCTAssertTrue(ThermalPressure.needsWarning(.critical))
    }

    @MainActor
    func testNativeBatterySamplingFillsEnhancedFields() throws {
        // 台式机 / 无电池设备跳过（battery 为 nil 不视为失败）
        guard BatteryAndSwap.readBattery() != nil else { throw XCTSkip("本机无电池") }
        let monitor = SystemMonitor()
        let sampled = expectation(description: "Battery enhanced fields")
        let subscription = monitor.$stats.dropFirst().first().sink { stats in
            guard let battery = stats.battery else { return }
            XCTAssertGreaterThan(battery.designCycleCount, 0, "设计循环上限应可读（注册表或 IOPS）")
            sampled.fulfill()
        }
        monitor.start()
        defer { monitor.stop() }
        wait(for: [sampled], timeout: 3)
        withExtendedLifetime(subscription) {}
    }

    func testListenerFieldParserSupportsIPv6AndDeduplicatesSockets() {
        let result = NodeProcessScanner.parseListeners("p42\nn*:3000\nn[::1]:3000\nn127.0.0.1:8080\np43\nn*:3000\npbad\nn*:9000\np44\nn*:65536\n")
        XCTAssertEqual(result[42], [3000, 8080])
        XCTAssertEqual(result[43], [3000])
        XCTAssertNil(result[44])
        XCTAssertEqual(result.count, 2)
    }

    func testKillerRejectsProcessGroupsSelfAndStaleIdentity() throws {
        let current = try XCTUnwrap(ProcessIdentity.read(getpid()))
        XCTAssertNotNil(NodeProcessKiller.terminate(current))
        XCTAssertNotNil(NodeProcessKiller.terminate(ProcessIdentity(pid: 0, uid: getuid(), startSeconds: 0, startMicroseconds: 0)))
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/sleep")
        child.arguments = ["10"]
        try child.run()
        defer { if child.isRunning { child.terminate() }; child.waitUntilExit() }
        let identity = try XCTUnwrap(ProcessIdentity.read(child.processIdentifier))
        let stale = ProcessIdentity(pid: identity.pid, uid: identity.uid,
                                    startSeconds: identity.startSeconds + 1, startMicroseconds: identity.startMicroseconds)
        XCTAssertNotNil(NodeProcessKiller.terminate(stale))
        XCTAssertTrue(child.isRunning)
        XCTAssertNil(NodeProcessKiller.terminate(identity))
    }
}
