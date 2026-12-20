import AppKit
import Combine

/// 零权限鼠标悬停检测：NSEvent.mouseLocation + Timer 轮询（0.1s/次，挂入 .common RunLoop 模式）
///
/// - 悬停内置屏硬件刘海物理区域或顶沿引导带（240pt 宽、5pt 高）超过 hoverDelay 后回调展开
/// - 收起动画途中（`.collapsing`）鼠标重新进入刘海热区同样可折返展开，配合轮廓弹簧半途折返
/// - 鼠标离开面板超过 collapseDelay 后回调收起（仅当鼠标曾进入过面板，
///   避免快捷键呼出时鼠标不在面板内被立即收起）
final class MouseTracker {
    var onShouldExpand: (() -> Void)?
    var onShouldCollapse: (() -> Void)?

    private var timer: Timer?
    private var subscription: AnyCancellable?
    private var screen: PanelScreenGeometry?
    var isPolling: Bool { timer != nil }
    private var hoverDeadline: Date?
    private var leaveDeadline: Date?
    private var hasEnteredPanel = false

    private let settings: SettingsStore
    private let controller: NotchWindowController
    private let panelState: () -> PanelState
    private let panelFrame: () -> NSRect
    private let mouseLocation: () -> NSPoint
    private let hotZoneOverride: ((NSPoint) -> Bool)?

    init(settings: SettingsStore = .shared,
         controller: NotchWindowController = .shared,
         panelState: (() -> PanelState)? = nil,
         panelFrame: (() -> NSRect)? = nil,
         mouseLocation: @escaping () -> NSPoint = { NSEvent.mouseLocation },
         isInNotchHotZone: ((NSPoint) -> Bool)? = nil) {
        self.settings = settings
        self.controller = controller
        self.panelState = panelState ?? { controller.state }
        self.panelFrame = panelFrame ?? { controller.panelFrame }
        self.mouseLocation = mouseLocation
        self.hotZoneOverride = isInNotchHotZone
    }

    deinit { stop() }

    func start() {
        guard subscription == nil else { return }
        // 热区只依赖屏幕几何，不必每秒十次枚举屏幕、读取可见区域和菜单栏高度。
        let screens = NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
            .merge(with: NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification),
                   NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.activeSpaceDidChangeNotification))
            .receive(on: DispatchQueue.main)
            .map { _ in () }.prepend(())
            .map { PanelMetrics.targetScreen.map(PanelScreenGeometry.init(screen:)) }
        subscription = settings.$hoverEnabled.combineLatest(settings.$collapseEnabled, controller.$state, screens)
            .sink { [weak self] hover, collapse, state, screen in
                guard let self else { return }
                self.screen = screen
                let closed = state == .collapsed || state == .collapsing
                if closed { self.hasEnteredPanel = false }
                if !closed || !hover { self.hoverDeadline = nil }
                if closed || !collapse { self.leaveDeadline = nil }
                let canHover = hover && (self.hotZoneOverride != nil || screen?.notch != nil)
                self.setPolling(closed ? canHover : collapse)
            }
    }

    private func setPolling(_ enabled: Bool) {
        guard enabled else {
            timer?.invalidate()
            timer = nil
            return
        }
        guard timer == nil else { return }
        // 挂入 .common 模式：菜单展开、滑杆拖拽或 Sheet 模态追踪期间悬停/收起轮询不冻结。
        let scheduled = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
            self?.tick()
        }
        scheduled.tolerance = 0.02
        RunLoop.main.add(scheduled, forMode: .common)
        timer = scheduled
    }

    func stop() {
        subscription = nil
        setPolling(false)
        hasEnteredPanel = false
        hoverDeadline = nil
        leaveDeadline = nil
    }

    func tick(now: Date = Date()) {
        let state = panelState()
        if state == .collapsed || state == .collapsing {
            hasEnteredPanel = false
            leaveDeadline = nil
            guard settings.hoverEnabled, isInNotchHotZone(mouseLocation()) else {
                hoverDeadline = nil
                return
            }
            guard let deadline = hoverDeadline else {
                hoverDeadline = now.addingTimeInterval(settings.hoverDelay)
                return
            }
            guard now >= deadline else { return }
            hoverDeadline = nil
            // 悬停呼出的面板即使未进入内容区，也应在离开后收起。
            hasEnteredPanel = true
            onShouldExpand?()
            return
        }

        // 展开中 / 已展开：面板与刘海热区内保持，离开后倒计时收起
        hoverDeadline = nil
        guard settings.collapseEnabled else {
            leaveDeadline = nil
            return
        }
        let mouse = mouseLocation()
        let frame = panelFrame()
        if !frame.isEmpty, frame.contains(mouse) {
            hasEnteredPanel = true
            leaveDeadline = nil
        } else if !hasEnteredPanel || isInNotchHotZone(mouse) {
            leaveDeadline = nil
        } else if let deadline = leaveDeadline {
            guard now >= deadline else { return }
            leaveDeadline = nil
            onShouldCollapse?()
        } else {
            leaveDeadline = now.addingTimeInterval(settings.collapseDelay)
        }
    }

    /// 热区与面板使用同一块刘海屏，且不延伸到其上方的其他显示器。
    private func isInNotchHotZone(_ point: NSPoint) -> Bool {
        hotZoneOverride?(point) ?? screen?.containsInHotZone(point) ?? false
    }
}
