import Foundation

enum PluginTransferState: Equatable {
    case queued, downloading, failed(String), completed(String)

    var busy: Bool { self == .queued || self == .downloading }

    var message: String {
        switch self {
        case .queued: return "等待下载"
        case .downloading: return "正在下载并校验…"
        case .failed(let message), .completed(let message): return message
        }
    }
}

struct PluginUpdate: Identifiable {
    enum Kind: String { case package = "独立卡片", script = "GLM 解析适配", native = "原生组件" }
    let entry: PluginListing
    let kind: Kind
    let current: String?
    let available: String
    let requirement: String?

    var id: String { "\(entry.id).\(kind.rawValue)" }
    var notes: String? { kind == .script ? entry.script?.releaseNotes : entry.releaseNotes }
    var inApp: Bool { kind != .native && requirement == nil }
    var versions: String { current.map { "v\($0) → v\(available)" } ?? "修复至 v\(available)" }
}

extension PluginMarketplace {
    /// 适配脚本和原生版本可各有一条更新。可选适配的首次安装必须单独征得用户选择。
    var updates: [PluginUpdate] {
        var result: [PluginUpdate] = []
        for entry in listings where isInstalled(entry.id) {
            let id = entry.id
            if let script = entry.script {
                switch scriptState(for: id) {
                case .updatable(let version, _):
                    result.append(.init(entry: entry, kind: .script, current: version,
                                        available: script.version, requirement: nil))
                case .notInstalled where needsScriptRepair(id):
                    result.append(.init(entry: entry, kind: .script, current: nil,
                                        available: script.version, requirement: nil))
                default: break
                }
            }
            if hasNativeUpdate(for: entry) || (entry.package != nil && needsPackageUpdate(entry)) {
                result.append(.init(entry: entry, kind: entry.package == nil ? .native : .package,
                                    current: installedVersion(id), available: entry.version, requirement: requirement(for: entry)))
            }
        }
        return result
    }

    func needsPackageUpdate(_ entry: PluginListing) -> Bool {
        guard entry.package != nil, isInstalled(entry.id), let next = PluginVersion(entry.version) else { return false }
        guard let current = installedVersion(entry.id).flatMap(PluginVersion.init) else { return true }
        return current < next
    }

    @discardableResult
    func updateAll() -> Int {
        updates.filter(\.inApp).reduce(into: 0) { count, item in
            if schedule(item) { count += 1 }
        }
    }

    @discardableResult
    func update(_ item: PluginUpdate) -> Bool {
        guard item.inApp, updates.contains(where: { $0.id == item.id && $0.entry == item.entry }) else { return false }
        return schedule(item)
    }

    private func schedule(_ item: PluginUpdate) -> Bool {
        return item.kind == .script ? updateScript(for: item.entry.id) : updatePackage(for: item.entry.id)
    }
}
