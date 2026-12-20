import AppKit
import Combine
import CoreGraphics
import XCTest

final class PanelVisibilityTests: XCTestCase {
    func testOtherOnScreenWindowsDoNotMakePanelVisible() {
        let windows: [[String: Any]] = [
            [kCGWindowNumber as String: NSNumber(value: 42)],
            [kCGWindowNumber as String: NSNumber(value: 99)],
        ]
        XCTAssertEqual(PanelVisibility.isOnScreen(windowNumber: 7, windows: windows), false)
        XCTAssertEqual(PanelVisibility.isOnScreen(windowNumber: 42, windows: windows), true)
    }

    func testEmptyMalformedAndUnavailableWindowLists() {
        XCTAssertEqual(PanelVisibility.isOnScreen(windowNumber: 7, windows: []), false)
        XCTAssertEqual(PanelVisibility.isOnScreen(windowNumber: 7, windows: [[:]]), false)
        XCTAssertEqual(PanelVisibility.isOnScreen(windowNumber: -1, windows: [[:]]), false)
        XCTAssertNil(PanelVisibility.isOnScreen(windowNumber: 7, windows: nil))
    }

    func testVisiblePanelWaitsForWindowServerAndConfirmsAfterTransition() {
        let fixture = RecoveryFixture()
        fixture.visible = true
        fixture.recovery.present()
        XCTAssertEqual(fixture.orders, 1)
        XCTAssertEqual(fixture.checks, 0)
        XCTAssertEqual(fixture.nextDelay, 0.1)
        fixture.runNext()
        XCTAssertEqual(fixture.nextDelay, 0.8)
        fixture.runNext()
        XCTAssertEqual(fixture.checks, 2)
        XCTAssertEqual(fixture.reattachments, 0)
        XCTAssertEqual(fixture.failures, 0)
        XCTAssertTrue(fixture.pending.isEmpty)
    }

    func testStrandedPanelReattachesThenStopsRetryingOnceVisible() {
        let fixture = RecoveryFixture()
        fixture.recovery.present()
        fixture.runNext()
        XCTAssertEqual(fixture.orders, 2)
        XCTAssertEqual(fixture.reattachments, 1)
        fixture.visible = true
        fixture.runNext()
        fixture.runNext()
        XCTAssertEqual(fixture.orders, 2)
        XCTAssertEqual(fixture.failures, 0)
        XCTAssertTrue(fixture.pending.isEmpty)
    }

    func testPanelThatDisappearsDuringFullScreenTransitionIsRecovered() {
        let fixture = RecoveryFixture()
        fixture.visible = true
        fixture.recovery.present()
        fixture.runNext()
        fixture.visible = false
        fixture.runNext()
        XCTAssertEqual(fixture.reattachments, 1)
        fixture.visible = true
        fixture.runNext()
        fixture.runNext()
        XCTAssertEqual(fixture.failures, 0)
        XCTAssertTrue(fixture.pending.isEmpty)
    }

    func testPersistentFailureIsBoundedAndReportsFailureOnce() {
        let fixture = RecoveryFixture()
        fixture.recovery.present()
        for _ in 0..<10 where !fixture.pending.isEmpty { fixture.runNext() }
        XCTAssertEqual(fixture.orders, 5)
        XCTAssertEqual(fixture.reattachments, 4)
        XCTAssertEqual(fixture.failures, 1)
        XCTAssertEqual(fixture.delays, [0.1, 0.15, 0.3, 0.6, 1.0])
        XCTAssertTrue(fixture.pending.isEmpty)
    }

    func testCollapseCancelsPendingRecoveryWithoutReopeningPanel() {
        let fixture = RecoveryFixture()
        fixture.recovery.present()
        fixture.runNext()
        fixture.recovery.cancel()
        fixture.runNext()
        XCTAssertEqual(fixture.orders, 2)
        XCTAssertEqual(fixture.checks, 1)
        XCTAssertEqual(fixture.failures, 0)
        XCTAssertTrue(fixture.pending.isEmpty)
    }

    func testNewPresentationInvalidatesPreviousSpaceRecovery() {
        let fixture = RecoveryFixture()
        fixture.recovery.present()
        fixture.recovery.present()
        fixture.runNext()
        XCTAssertEqual(fixture.checks, 0)
        fixture.visible = true
        fixture.runNext()
        fixture.runNext()
        XCTAssertEqual(fixture.orders, 2)
        XCTAssertEqual(fixture.reattachments, 0)
        XCTAssertTrue(fixture.pending.isEmpty)
    }

    func testUnavailableWindowServerDoesNotDismissOrReattachPanel() {
        let fixture = RecoveryFixture()
        fixture.visible = nil
        fixture.recovery.present()
        fixture.runNext()
        XCTAssertEqual(fixture.orders, 1)
        XCTAssertEqual(fixture.reattachments, 0)
        XCTAssertEqual(fixture.failures, 0)
        XCTAssertTrue(fixture.pending.isEmpty)
    }

    func testRecoveryEscalatesFromReattachToRebuildWhenStillStranded() {
        var visible = false
        var orders = 0
        var reattachments = 0
        var rebuilds = 0
        var failures = 0
        var pending: [(TimeInterval, () -> Void)] = []

        let recovery = PanelVisibilityRecovery(
            isOnScreen: { visible },
            orderFront: { orders += 1 },
            reattach: { reattachments += 1 },
            rebuild: { rebuilds += 1; visible = true },
            didFail: { failures += 1 },
            schedule: { delay, action in pending.append((delay, action)) })

        recovery.present()
        XCTAssertEqual(orders, 1)
        // 首次核验（+0.1s）未上屏：先走轻量重挂
        pending.removeFirst().1()
        XCTAssertEqual(reattachments, 1)
        XCTAssertEqual(rebuilds, 0)
        XCTAssertEqual(orders, 2)
        // 重挂后（+0.15s）仍未上屏：升级为重建窗口
        pending.removeFirst().1()
        XCTAssertEqual(reattachments, 1)
        XCTAssertEqual(rebuilds, 1)
        XCTAssertEqual(orders, 3)
        // 重建后窗口可见，经 +0.3s 与 +0.8s 确认后结束，不报错
        pending.removeFirst().1()
        pending.removeFirst().1()
        XCTAssertEqual(failures, 0)
        XCTAssertTrue(pending.isEmpty)
    }

    func testPanelCollectionBehaviorRetainsFullScreenAuxiliaryEligibility() {
        let behavior = NotchWindowController.panelCollectionBehavior
        XCTAssertTrue(behavior.contains(.canJoinAllSpaces))
        XCTAssertTrue(behavior.contains(.canJoinAllApplications))
        XCTAssertTrue(behavior.contains(.fullScreenAuxiliary),
                      "缺少 fullScreenAuxiliary 时非激活面板在原生全屏 Space 下会被窗口服务器拒绝合成")
        XCTAssertFalse(behavior.contains(.moveToActiveSpace))
    }

    @MainActor
    func testDelayedMountPastHoldDurationStillUnfoldsInsteadOfFreezingFolded() {
        let harness = WindowControllerHarness(reduceMotion: true)
        defer { harness.release() }

        harness.controller.expand()
        XCTAssertEqual(harness.controller.state, .expanding)
        XCTAssertFalse(harness.app.isExpanded)

        // 推进超过 holdDuration（减弱动态效果 0.12s / 常规 0.45s），但未超过 mountTimeout（0.8s）
        harness.advance(by: 0.5)
        XCTAssertEqual(harness.controller.state, .expanding,
                       "视图尚未挂载完成前不得提前切到 .expanded，否则挂载回调与超时保护都会失效")
        XCTAssertFalse(harness.app.isExpanded)

        // 延迟到达的首帧挂载回调仍能正常翻转展开状态，不会停在 0 高度折叠态隐形死锁
        harness.controller.presentationForTesting.didMount?()
        harness.flushNextTurn()
        XCTAssertTrue(harness.app.isExpanded)
        harness.advance(by: 0.15)
        XCTAssertEqual(harness.controller.state, .expanded)
    }

    @MainActor
    func testMountTimeoutResetsStrandedExpansionToCollapsed() {
        let harness = WindowControllerHarness(reduceMotion: false)
        defer { harness.release() }

        harness.controller.expand()
        XCTAssertEqual(harness.controller.state, .expanding)
        XCTAssertTrue(harness.controller.presentationForTesting.isPresented)

        // 推进超过 mountTimeout（0.8s）且未调用 didMount：超时保护必须可靠回滚回 .collapsed
        harness.advance(by: NotchWindowController.mountTimeout + 0.05)
        XCTAssertEqual(harness.controller.state, .collapsed)
        XCTAssertFalse(harness.controller.presentationForTesting.isPresented)
        XCTAssertFalse(harness.app.isExpanded)

        // 回滚后可再次正常唤起
        harness.controller.expand()
        XCTAssertEqual(harness.controller.state, .expanding)
        harness.controller.presentationForTesting.didMount?()
        harness.flushNextTurn()
        XCTAssertTrue(harness.app.isExpanded)
    }

    @MainActor
    func testEscalatedRecoveryRebuildsPanelWithNewWindowNumberPreservingContentView() throws {
        let harness = WindowControllerHarness(reduceMotion: false)
        defer { harness.release() }

        let originalNumber = try XCTUnwrap(harness.controller.panelWindowNumber)
        let originalContentView = try XCTUnwrap(harness.controller.panelContentView)
        // 模拟陈旧 windowID 始终无法进入当前全屏 Space，只有换新 windowNumber 后才可见
        harness.onScreenPredicate = { windowNumber in windowNumber != originalNumber }

        harness.controller.expand()
        harness.controller.presentationForTesting.didMount?()
        harness.flushNextTurn()

        // +0.1s 首次检查失败 -> 轻量 reattach（仍为旧 windowNumber）
        harness.advance(by: 0.1)
        XCTAssertEqual(harness.controller.panelWindowNumber, originalNumber)

        // +0.15s 第二次检查仍失败 -> 升级重建 NSPanel，获得新 windowNumber 且保留同一 hostingView
        harness.advance(by: 0.15)
        let rebuiltNumber = try XCTUnwrap(harness.controller.panelWindowNumber)
        XCTAssertNotEqual(rebuiltNumber, originalNumber)
        XCTAssertTrue(harness.controller.panelContentView === originalContentView)

        harness.advance(by: 1.2)
        XCTAssertEqual(harness.controller.state, .expanded)
        XCTAssertTrue(harness.app.isExpanded)
    }

    @MainActor
    func testDeferredPanelCreationSucceedsOnceScreenBecomesAvailable() {
        let harness = WindowControllerHarness(reduceMotion: false, initiallyHasScreen: false)
        defer { harness.release() }

        XCTAssertNil(harness.controller.panelWindowNumber)
        harness.controller.expand()
        XCTAssertEqual(harness.controller.state, .collapsed)

        // 屏幕随后就绪，再次唤起时自动补建面板并正常展开
        harness.hasScreen = true
        harness.controller.expand()
        XCTAssertNotNil(harness.controller.panelWindowNumber)
        XCTAssertEqual(harness.controller.state, .expanding)
        harness.controller.presentationForTesting.didMount?()
        harness.flushNextTurn()
        XCTAssertTrue(harness.app.isExpanded)
    }

    @MainActor
    func testMousePollingFollowsEnabledActionAndPanelState() {
        let harness = WindowControllerHarness(reduceMotion: true)
        defer { harness.release() }
        let settings = harness.settings
        let tracker = MouseTracker(settings: settings, controller: harness.controller, isInNotchHotZone: { _ in false })
        settings.hoverEnabled = false
        tracker.start()
        XCTAssertFalse(tracker.isPolling)
        harness.controller.expand()
        XCTAssertTrue(tracker.isPolling)
        settings.collapseEnabled = false
        XCTAssertFalse(tracker.isPolling)
        settings.hoverEnabled = true
        XCTAssertFalse(tracker.isPolling)
        harness.controller.collapse()
        XCTAssertTrue(tracker.isPolling)
        tracker.stop()
        settings.hoverEnabled = false
        settings.hoverEnabled = true
        XCTAssertFalse(tracker.isPolling)
    }

    func testMouseTrackerReexpandsDuringCollapsingAndRespectsKeyboardOpen() {
        let suite = "com.notchdeck.mousetracker.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsStore(defaults: defaults)
        settings.hoverDelay = 0.2
        settings.collapseDelay = 0.5

        var state: PanelState = .collapsing
        let frame = NSRect(x: 496, y: 358, width: 520, height: 580)
        var mouse = NSPoint(x: 756, y: 965) // 位于物理刘海内部
        var inNotch = true
        var expands = 0
        var collapses = 0

        let tracker = MouseTracker(
            settings: settings,
            panelState: { state },
            panelFrame: { frame },
            mouseLocation: { mouse },
            isInNotchHotZone: { _ in inNotch })
        tracker.onShouldExpand = { expands += 1; state = .expanding }
        tracker.onShouldCollapse = { collapses += 1; state = .collapsing }

        let t0 = Date()
        // 收起动画途中（.collapsing）鼠标重新进入刘海，满 hoverDelay 立即折返展开
        tracker.tick(now: t0)
        XCTAssertEqual(expands, 0)
        tracker.tick(now: t0.addingTimeInterval(0.21))
        XCTAssertEqual(expands, 1)
        XCTAssertEqual(state, .expanding)

        // 悬停呼出后直接移出刘海（即使未进入下方内容区），满 collapseDelay 也应自动收起
        state = .expanded
        inNotch = false
        mouse = NSPoint(x: 100, y: 100)
        tracker.tick(now: t0.addingTimeInterval(0.3))
        tracker.tick(now: t0.addingTimeInterval(0.81))
        XCTAssertEqual(collapses, 1)

        // 不等完全收起就通过快捷键折返，上一轮进入面板的记录不能导致再度误收起。
        XCTAssertEqual(state, .collapsing)
        tracker.tick(now: t0.addingTimeInterval(1.0))
        state = .expanded
        tracker.tick(now: t0.addingTimeInterval(1.1))
        tracker.tick(now: t0.addingTimeInterval(2.0))
        XCTAssertEqual(collapses, 1)
    }
}

@MainActor
private final class WindowControllerHarness {
    let suite: String
    let defaults: UserDefaults
    let settings: SettingsStore
    let app: AppModel
    var hasScreen: Bool
    var onScreenPredicate: (Int) -> Bool? = { _ in true }
    private var now: TimeInterval = 0
    private var scheduled: [(at: TimeInterval, action: () -> Void)] = []
    private var nextTurns: [() -> Void] = []
    private(set) var controller: NotchWindowController!

    private static let notchedGeometry = PanelScreenGeometry(
        frame: CGRect(x: 0, y: 0, width: 1512, height: 982),
        visibleFrame: CGRect(x: 0, y: 70, width: 1512, height: 874),
        safeAreaTop: 38, menuBarThickness: 24,
        auxiliaryTopLeftArea: CGRect(x: 0, y: 944, width: 656, height: 38),
        auxiliaryTopRightArea: CGRect(x: 856, y: 944, width: 656, height: 38))

    init(reduceMotion: Bool, initiallyHasScreen: Bool = true) {
        suite = "com.notchdeck.window.tests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)!
        settings = SettingsStore(defaults: defaults)
        settings.liquidGlass = false
        hasScreen = initiallyHasScreen
        app = AppModel(settings: settings, modules: [], plugins: [],
                       catalogFetch: { _ in AnyCancellable {} })
        controller = NotchWindowController(
            screenGeometry: { [unowned self] in self.hasScreen ? Self.notchedGeometry : nil },
            isWindowOnScreen: { [unowned self] windowNumber in self.onScreenPredicate(windowNumber) },
            schedule: { [unowned self] delay, action in
                self.scheduled.append((at: self.now + delay, action: action))
            },
            nextTurn: { [unowned self] action in
                self.nextTurns.append(action)
            },
            reduceMotion: { reduceMotion },
            offscreenOrigin: NSPoint(x: -10000, y: -10000),
            makeHostingView: { _, _ in NSView() })
        controller.configure(with: app)
    }

    func flushNextTurn() {
        while !nextTurns.isEmpty {
            let batch = nextTurns
            nextTurns.removeAll()
            batch.forEach { $0() }
        }
    }

    func advance(by delta: TimeInterval) {
        let target = now + delta
        while true {
            flushNextTurn()
            let dueIndex = scheduled.enumerated()
                .filter { $0.element.at <= target + 1e-9 }
                .min { $0.element.at < $1.element.at }?
                .offset
            guard let index = dueIndex else { break }
            let item = scheduled.remove(at: index)
            now = max(now, item.at)
            item.action()
        }
        now = target
        flushNextTurn()
    }

    func release() {
        scheduled.removeAll()
        nextTurns.removeAll()
        controller.releaseForTesting()
        app.shutdown()
        defaults.removePersistentDomain(forName: suite)
    }
}

private final class RecoveryFixture {
    var visible: Bool? = false
    var checks = 0
    var orders = 0
    var reattachments = 0
    var failures = 0
    var delays: [TimeInterval] = []
    var pending: [(TimeInterval, () -> Void)] = []
    var nextDelay: TimeInterval? { pending.first?.0 }

    lazy var recovery = PanelVisibilityRecovery(
        isOnScreen: { [unowned self] in checks += 1; return visible },
        orderFront: { [unowned self] in orders += 1 },
        reattach: { [unowned self] in reattachments += 1 },
        didFail: { [unowned self] in failures += 1 },
        schedule: { [unowned self] delay, action in
            delays.append(delay)
            pending.append((delay, action))
        })

    func runNext() {
        guard !pending.isEmpty else {
            XCTFail("缺少预期的窗口核验回调")
            return
        }
        pending.removeFirst().1()
    }
}
