import AppKit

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
    private var hoverDeadline: Date?
    private var leaveDeadline: Date?
    private var hasEnteredPanel = false

    private let settings: SettingsStore
    private let panelState: () -> PanelState
    private let panelFrame: () -> NSRect
    private let mouseLocation: () -> NSPoint
    private let isInNotchHotZone: (NSPoint) -> Bool

    init(settings: SettingsStore = .shared,
         panelState: @escaping () -> PanelState = { NotchWindowController.shared.state },
         panelFrame: @escaping () -> NSRect = { NotchWindowController.shared.panelFrame },
         mouseLocation: @escaping () -> NSPoint = { NSEvent.mouseLocation },
         isInNotchHotZone: @escaping (NSPoint) -> Bool = MouseTracker.isMouseInNotchArea) {
        self.settings = settings
        self.panelState = panelState
        self.panelFrame = panelFrame
        self.mouseLocation = mouseLocation
        self.isInNotchHotZone = isInNotchHotZone
    }

    func start() {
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
        timer?.invalidate()
        timer = nil
    }

    func tick(now: Date = Date()) {
        let state = panelState()
        let mouse = mouseLocation()

        if state == .collapsed || state == .collapsing {
            if state == .collapsed {
                hasEnteredPanel = false
            }
            leaveDeadline = nil

            if settings.hoverEnabled, isInNotchHotZone(mouse) {
                if hoverDeadline == nil {
                    hoverDeadline = now.addingTimeInterval(settings.hoverDelay)
                } else if now >= hoverDeadline! {
                    hoverDeadline = nil
                    // 悬停呼出的面板即使未进入内容区，也应在离开后收起。
                    hasEnteredPanel = true
                    onShouldExpand?()
                }
            } else {
                hoverDeadline = nil
            }
            return
        }

        // 展开中 / 已展开：面板与刘海热区内保持，离开后倒计时收起
        hoverDeadline = nil
        let frame = panelFrame()
        if !frame.isEmpty, frame.contains(mouse) {
            hasEnteredPanel = true
            leaveDeadline = nil
        } else if isInNotchHotZone(mouse) {
            leaveDeadline = nil
        } else if hasEnteredPanel, settings.collapseEnabled {
            if leaveDeadline == nil {
                leaveDeadline = now.addingTimeInterval(settings.collapseDelay)
            } else if now >= leaveDeadline! {
                leaveDeadline = nil
                onShouldCollapse?()
            }
        } else {
            leaveDeadline = nil
        }
    }

    /// 热区与面板使用同一块刘海屏，且不延伸到其上方的其他显示器。
    static func isMouseInNotchArea(_ point: NSPoint) -> Bool {
        guard let screen = PanelMetrics.targetScreen else { return false }
        return PanelScreenGeometry(screen: screen).containsInHotZone(point)
    }
}
