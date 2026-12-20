import AppKit
import Combine
import SwiftUI

/// 面板状态机（见需求文档 6.3）：
/// Collapsed → Expanding → Expanded → Collapsing → Collapsed
enum PanelState {
    case collapsed
    case expanding
    case expanded
    case collapsing
}

/// 刘海面板管理：无边框、非激活、statusBar 层级，可加入其他应用的全屏空间；
/// 顶部固定在菜单栏下方，固定尺寸并限制在当前屏幕可见区域内。
final class NotchWindowController: NSObject {
    typealias Schedule = (TimeInterval, @escaping () -> Void) -> Void
    typealias NextTurn = (@escaping () -> Void) -> Void

    static let shared = NotchWindowController()

    /// 全屏覆盖层归属标志：
    /// - `canJoinAllSpaces`：跨桌面 Space 跟随；
    /// - `canJoinAllApplications`：允许加入其他应用集合与全屏 Space（SDK 规定前提为窗口本身具备全屏资格）；
    /// - `fullScreenAuxiliary`：赋予与全屏主窗口同屏显示的资格（缺失此项时非激活面板在原生全屏 Space 下会被窗口服务器拒之门外）。
    static let panelCollectionBehavior: NSWindow.CollectionBehavior = [
        .canJoinAllSpaces, .canJoinAllApplications, .fullScreenAuxiliary,
        .stationary, .ignoresCycle,
    ]
    private static let transientMembershipFlags: NSWindow.CollectionBehavior = [
        .canJoinAllSpaces, .canJoinAllApplications, .fullScreenAuxiliary,
    ]

    private var panel: NSPanel?
    private var hostingView: NSView?
    private var appModel: AppModel?
    private var isConfigured = false
    private let presentation = PanelPresentation()
    private var subscriptions: Set<AnyCancellable> = []
    @Published private(set) var state: PanelState = .collapsed

    /// 收起期间发生过 Space 切换 / 唤醒 / 换屏时置 true，下次展开置前前预先重提归属，
    /// 避免首次 orderFrontRegardless 落在旧 Space、白等 0.1s 异步恢复。
    private var needsSpaceRefresh = false
    /// 上一轮唤起最终搁浅失败时置 true，下一轮直接换新 NSPanel，不复用陈旧 windowID。
    private var needsRebuildOnNextExpand = false

    /// 动画代数：快速连续切换时使旧的完成回调失效
    private var animationGeneration = 0

    private let screenGeometry: () -> PanelScreenGeometry?
    private let isWindowOnScreen: ((Int) -> Bool?)?
    private let schedule: Schedule
    private let nextTurn: NextTurn
    private let reduceMotion: () -> Bool
    private let offscreenOrigin: NSPoint?
    private let makeHostingView: ((AppModel, PanelPresentation) -> NSView)?

    private lazy var visibilityRecovery = PanelVisibilityRecovery(
        isOnScreen: { [weak self] in
            guard let self, let panel = self.panel else { return nil }
            if let customCheck = self.isWindowOnScreen {
                return customCheck(panel.windowNumber)
            }
            let windows = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID)
                as? [[String: Any]]
            return PanelVisibility.isOnScreen(windowNumber: panel.windowNumber, windows: windows)
        },
        orderFront: { [weak self] in self?.panel?.orderFrontRegardless() },
        reattach: { [weak self] in
            guard let self, let panel = self.panel else { return }
            self.reattachSpaceMembership(of: panel)
            DebugLog.write("present reattach window=\(panel.windowNumber)")
        },
        rebuild: { [weak self] in
            self?.rebuildPanel(logReason: "present rebuild")
        },
        didFail: { [weak self] in self?.presentationDidFail() },
        schedule: { [weak self] delay, action in
            self?.schedule(delay, action)
        })

    init(screenGeometry: @escaping () -> PanelScreenGeometry? = {
             PanelMetrics.targetScreen.map(PanelScreenGeometry.init(screen:))
         },
         isWindowOnScreen: ((Int) -> Bool?)? = nil,
         schedule: @escaping Schedule = { delay, action in
             DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: action)
         },
         nextTurn: @escaping NextTurn = { action in
             DispatchQueue.main.async(execute: action)
         },
         reduceMotion: @escaping () -> Bool = {
             NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
         },
         offscreenOrigin: NSPoint? = nil,
         makeHostingView: ((AppModel, PanelPresentation) -> NSView)? = nil) {
        self.screenGeometry = screenGeometry
        self.isWindowOnScreen = isWindowOnScreen
        self.schedule = schedule
        self.nextTurn = nextTurn
        self.reduceMotion = reduceMotion
        self.offscreenOrigin = offscreenOrigin
        self.makeHostingView = makeHostingView
        super.init()
    }

    func configure(with appModel: AppModel) {
        guard !isConfigured else { return }
        isConfigured = true
        self.appModel = appModel

        if let makeHostingView {
            hostingView = makeHostingView(appModel, presentation)
        } else {
            let hosting = NSHostingView(rootView: NotchDeckView()
                .environmentObject(appModel)
                .environmentObject(presentation))
            // 窗口尺寸由屏幕布局统一控制，避免 SwiftUI 最小尺寸约束反向撑大面板。
            hosting.sizingOptions = []
            if #available(macOS 13.3, *) {
                // 接壤区域已包含屏幕安全区，禁止 HostingView 再次插入刘海 inset。
                hosting.safeAreaRegions = []
            }
            hostingView = hosting
        }
        ensurePanel()

        // 空间/屏幕/唤醒扰动：若面板已展开则恢复置前；若处于收起态则打标，下次展开前预刷归属。
        NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
            .merge(with: NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.activeSpaceDidChangeNotification),
                   NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification))
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.handleSpaceOrScreenDisturbance() }
            .store(in: &subscriptions)

        NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didActivateApplicationNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.restorePresentation() }
            .store(in: &subscriptions)

        // 接壤开关切换时立即重排窗口。读注入的设置而不是全局单例：应用里它就是
        // `SettingsStore.shared`，测试则可以传入自己的设置——此前直接读单例，传入的设置不生效。
        appModel.settings.$notchAttached
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.refreshFrame() }
            .store(in: &subscriptions)
    }

    /// 按需建好 NSPanel：启动瞬间若屏幕尚未就绪，待后续换屏通知或首次唤起时自动补建。
    @discardableResult
    private func ensurePanel() -> NSPanel? {
        if let panel { return panel }
        guard let appModel, let hostingView, let geometry = screenGeometry() else { return nil }
        let layout = PanelLayout(screen: geometry, attached: appModel.settings.notchAttached)
        presentation.layout = layout
        let created = makePanel(frame: effectiveFrame(for: layout.frame))
        created.contentView = hostingView
        panel = created
        applyAppearance()
        return created
    }

    private func makePanel(frame: CGRect) -> NSPanel {
        let panel = NSPanel(contentRect: frame,
                            styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered,
                            defer: false)
        panel.isFloatingPanel = true
        panel.level = .statusBar
        panel.collectionBehavior = Self.panelCollectionBehavior
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        panel.isMovable = false
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.acceptsMouseMovedEvents = true
        panel.animationBehavior = .utilityWindow
        return panel
    }

    /// 先摘下再重挂归属标志，强制窗口服务器重算 Space、应用集合与全屏辅助归属。
    /// 禁止 union(.moveToActiveSpace)——与 canJoinAllSpaces 并存会触发 AppKit 断言崩溃。
    private func reattachSpaceMembership(of panel: NSPanel) {
        panel.orderOut(nil)
        let behavior = Self.panelCollectionBehavior
        panel.collectionBehavior = behavior.subtracting(Self.transientMembershipFlags)
        panel.collectionBehavior = behavior
    }

    /// 轻量重挂仍无法救回搁浅窗口时，迁移同一个 NSHostingView 到全新 NSPanel，
    /// 用新分配的 windowNumber 彻底摆脱窗口服务器侧陈旧的 Space 绑定，同时保留全部 SwiftUI 状态。
    private func rebuildPanel(logReason: String? = nil) {
        guard let hostingView else { return }
        let oldNumber = panel?.windowNumber ?? -1
        let fallbackFrame = panel?.frame ?? presentation.layout.map { effectiveFrame(for: $0.frame) } ?? .zero
        if let oldPanel = panel {
            oldPanel.contentView = nil
            oldPanel.orderOut(nil)
            oldPanel.close()
        }
        let targetFrame = presentation.layout.map { effectiveFrame(for: $0.frame) } ?? fallbackFrame
        let replacement = makePanel(frame: targetFrame)
        replacement.contentView = hostingView
        panel = replacement
        applyAppearance()
        if let logReason {
            DebugLog.write("\(logReason) old=\(oldNumber) new=\(replacement.windowNumber)")
        }
    }

    private func effectiveFrame(for layoutFrame: CGRect) -> CGRect {
        guard let offscreenOrigin else { return layoutFrame }
        return CGRect(origin: offscreenOrigin, size: layoutFrame.size)
    }

    private func handleSpaceOrScreenDisturbance() {
        ensurePanel()
        refreshFrame()
        if state == .expanding || state == .expanded {
            visibilityRecovery.present()
        } else {
            needsSpaceRefresh = true
        }
    }

    /// 全屏切换/激活编辑器可能重排窗口层次；恢复已展开的面板，不激活 NotchDeck。
    /// 通知排队期间用户可能已经收起面板，必须按当前状态决定是否重新置前。
    private func restorePresentation() {
        ensurePanel()
        refreshFrame()
        guard state == .expanding || state == .expanded else { return }
        visibilityRecovery.present()
    }

    /// 恢复失败必须回到可再次唤起的状态，否则鼠标热区会一直误认面板已展开；
    /// 同时标记下一轮直接重建窗口，避免反复在坏 windowID 上空转。
    private func presentationDidFail() {
        guard state == .expanding || state == .expanded else { return }
        DebugLog.write("present stranded, reset to collapsed window=\(panel?.windowNumber ?? -1)")
        needsRebuildOnNextExpand = true
        animationGeneration += 1
        state = .collapsed
        appModel?.isExpanded = false
        presentation.didMount = nil
        presentation.isPresented = false
        panel?.orderOut(nil)
    }

    /// 稀少异常事件落盘（/tmp/notchdeck-debug.log），日常路径零开销零噪音
    enum DebugLog {
        static func write(_ message: String) {
            let line = "\(Date().timeIntervalSince1970) \(message)\n"
            let path = URL(fileURLWithPath: "/tmp/notchdeck-debug.log")
            if let handle = try? FileHandle(forWritingTo: path) {
                handle.seekToEndOfFile()
                handle.write(Data(line.utf8))
                try? handle.close()
            } else {
                try? Data(line.utf8).write(to: path)
            }
        }
    }

    /// 按当前配置重排窗口（收起状态下也生效，切换配置无感）
    private func refreshFrame() {
        guard let panel = ensurePanel(), let geometry = screenGeometry() else { return }
        let attached = appModel?.settings.notchAttached ?? SettingsStore.shared.notchAttached
        let layout = PanelLayout(screen: geometry, attached: attached)
        if presentation.layout != layout {
            presentation.layout = layout
        }
        applyAppearance()
        let targetFrame = effectiveFrame(for: layout.frame)
        if panel.frame != targetFrame {
            panel.setFrame(targetFrame, display: true)
        }
    }

    /// 接壤卡片保持深色，窗口本身也必须是深色外观。SwiftUI 的颜色跟随环境里的 colorScheme，
    /// 但材质（Liquid Glass）与滚动条、滑杆等系统控件跟随窗口外观——浅色系统下不强制，
    /// 接壤面板的玻璃是浅色的，正好在黑色硬件刘海下形成一条亮色接缝。
    /// 悬浮卡片跟随系统，外观交还给系统（nil）。
    private func applyAppearance() {
        panel?.appearance = presentation.layout?.isAttached == true ? NSAppearance(named: .darkAqua) : nil
    }

    /// 当前面板 frame（鼠标离开检测用）
    var panelFrame: NSRect {
        panel?.frame ?? .zero
    }

    /// UI 调试用：面板内容视图（配合 -NotchDeckDumpUI 导出渲染图）
    var panelContentView: NSView? {
        panel?.contentView
    }

    /// 测试诊断用：当前面板窗口 ID 与挂载协调器
    var panelWindowNumber: Int? { panel?.windowNumber }
    var presentationForTesting: PanelPresentation { presentation }

    /// 测试清理用：彻底摘除视图图并关闭窗口，防止离屏窗口残留动画污染后续用例
    func releaseForTesting() {
        subscriptions.removeAll()
        visibilityRecovery.cancel()
        animationGeneration += 1
        presentation.didMount = nil
        presentation.isPresented = false
        if let panel {
            panel.contentView = nil
            panel.orderOut(nil)
            panel.close()
        }
        panel = nil
        hostingView = nil
        appModel = nil
        state = .collapsed
        isConfigured = false
    }

    func toggle() {
        if state == .collapsed || state == .collapsing {
            expand()
        } else {
            collapse()
        }
    }

    func expand() {
        guard state == .collapsed || state == .collapsing, let appModel else { return }
        guard ensurePanel() != nil else { return }
        animationGeneration += 1
        let generation = animationGeneration
        state = .expanding

        refreshFrame()
        if needsRebuildOnNextExpand, !presentation.isPresented {
            needsRebuildOnNextExpand = false
            needsSpaceRefresh = false
            rebuildPanel(logReason: "present preventive rebuild")
        } else if needsSpaceRefresh, !presentation.isPresented, let panel {
            needsSpaceRefresh = false
            reattachSpaceMembership(of: panel)
        }

        if presentation.isPresented {
            // 收起途中折返：视图还在屏幕上，弹簧从当前轮廓直接转向，不必重新挂载。
            presentation.didMount = nil
            beginUnfold(generation: generation, appModel: appModel)
        } else {
            presentation.isPresented = true
            unfoldAfterMount(generation: generation)
        }
        visibilityRecovery.present()
    }

    /// 形变真正开始的时刻：翻转 `appModel.isExpanded` 后才起算 `holdDuration` 进入 `.expanded`。
    /// 不能从 `expand()` 调用时刻起算：若首帧挂载晚于 `holdDuration`（如减弱动态效果下仅 0.12s，
    /// 或跨 Space 重挂耗时 0.3~0.5s），提前变成 `.expanded` 会让挂载回调与挂载超时双双失效，
    /// 面板将停在 `isExpanded == false` 的 0 高度折叠态永久隐形。
    private func beginUnfold(generation: Int, appModel: AppModel) {
        appModel.isExpanded = true
        schedule(holdDuration) { [weak self] in
            guard let self, self.animationGeneration == generation, self.state == .expanding else { return }
            self.state = .expanded
        }
    }

    /// 先让折叠轮廓挂载并上屏，再翻转目标值。
    ///
    /// 弹簧只能从视图"上一次画出来的值"出发。挂载与翻转落在同一个事务里，视图第一次求值时
    /// 目标就已经是展开态——没有前值可插值，形变会丢失（屏幕外测试窗口里实测：轮廓停在空形状上
    /// 不再更新）。所以翻转只由视图挂载完成后的回调（`PanelPresentation.didMount`）触发。
    private func unfoldAfterMount(generation: Int) {
        presentation.didMount = { [weak self] in
            // 让挂载的那一帧先提交完：onAppear 发生在首次求值期间，这里挪到下一轮再翻转。
            self?.nextTurn { [weak self] in
                guard let self, self.animationGeneration == generation, self.state == .expanding,
                      let appModel = self.appModel else { return }
                self.presentation.didMount = nil
                guard !appModel.isExpanded else { return }
                self.beginUnfold(generation: generation, appModel: appModel)
            }
        }
        // 视图迟迟没有挂载上屏（窗口被系统压住、屏幕参数变动等）。不能到点盲目翻转——那正是
        // 上面要规避的情形；也不能一直停在"展开中"让热区误判。放弃这次展开，回到可再次唤起的状态。
        schedule(Self.mountTimeout) { [weak self] in
            guard let self, self.animationGeneration == generation, self.state == .expanding,
                  self.appModel?.isExpanded != true else { return }
            DebugLog.write("panel did not mount in \(Self.mountTimeout)s, reset to collapsed")
            self.needsRebuildOnNextExpand = true
            self.animationGeneration += 1
            self.visibilityRecovery.cancel()
            self.state = .collapsed
            self.presentation.didMount = nil
            self.presentation.isPresented = false
            self.panel?.orderOut(nil)
        }
    }

    /// 视图从置为挂载到完成首屏渲染的等待上限。正常情况下一两帧内完成；0.8s 足以容下
    /// 首次置前与跨 Space 恢复首帧布局，又不至于让一次失败的展开长时间占住热区。
    static let mountTimeout: TimeInterval = 0.8

    func collapse() {
        guard state == .expanded || state == .expanding, let appModel else { return }
        animationGeneration += 1
        let generation = animationGeneration
        state = .collapsing
        visibilityRecovery.cancel()
        presentation.didMount = nil
        appModel.isExpanded = false

        // 轮廓缩完才卸载视图并移出屏幕；提前移出会把还在收的轮廓截断成一帧。
        schedule(holdDuration) { [weak self] in
            guard let self, self.animationGeneration == generation else { return }
            self.state = .collapsed
            self.presentation.didMount = nil
            self.presentation.isPresented = false
            self.panel?.orderOut(nil)
        }
    }

    /// 状态机在形变开始后等待的时间。收起时必须落在弹簧"过零后为负"的窗口期内，
    /// 见 `NotchMotion.unfoldHold`。
    private var holdDuration: TimeInterval {
        reduceMotion() ? NotchMotion.stillDuration : NotchMotion.unfoldHold
    }
}
