import Foundation

/// 目录可以引用独立的数据包或内置组件的适配脚本。原生代码和卡片渲染器始终由宿主提供。
struct PluginCatalog: Codable, Equatable {
    let schemaVersion: Int
    var plugins: [PluginListing]
    /// 正式应用随附的目录向发布工具声明宿主已支持的包格式。
    var packageFormats: [String]? = nil

    static let repositoryURL = URL(string: "https://github.com/DeanWanghewei/NotchDeck-Plugins")!
    static let downloadURL = URL(string: "https://raw.githubusercontent.com/DeanWanghewei/NotchDeck-Plugins/main/catalog.json")!
    static let releasesURL = URL(string: "https://github.com/DeanWanghewei/NotchDeck/releases")!
    static let maximumBytes = 256 * 1024

    static func decode(_ data: Data) throws -> Self {
        guard data.count <= maximumBytes else { throw PluginCatalogError.invalidCatalog }
        guard let catalog = try? JSONDecoder().decode(Self.self, from: data) else {
            throw PluginCatalogError.invalidCatalog
        }
        return try catalog.validated()
    }

    func validated() throws -> Self {
        guard schemaVersion == 1 || schemaVersion == 2 else { throw PluginCatalogError.unsupportedSchema }
        var ids = Set<String>()
        guard plugins.count <= 100, plugins.allSatisfy({ entry in
            Self.isValidID(entry.id) && ids.insert(entry.id).inserted &&
            !entry.name.isEmpty && entry.name.count <= 80 &&
            !entry.summary.isEmpty && entry.summary.count <= 300 &&
            !entry.details.isEmpty && entry.details.count <= 4000 &&
            !entry.author.isEmpty && entry.author.count <= 80 &&
            entry.systemImage.count <= 80 &&
            PluginVersion(entry.version) != nil && PluginVersion(entry.minimumAppVersion) != nil &&
            entry.capabilities.count <= 12 && entry.capabilities.allSatisfy { !$0.isEmpty && $0.count <= 200 } &&
            Self.isRepositoryLink(entry.documentationURL) && Self.isRepositoryLink(entry.sourceURL) &&
            Self.validNotes(entry.releaseNotes) &&
            (entry.script.map { entry.id == "subscriptions" && Self.isValidScriptSource($0) } ?? true) &&
            (entry.package == nil || (schemaVersion == 2 && entry.script == nil && entry.validPackageURL != nil))
        }) else { throw PluginCatalogError.invalidCatalog }
        return self
    }

    static func isValidID(_ id: String) -> Bool {
        (1...64).contains(id.utf8.count) &&
        id.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }
    }

    private static func validNotes(_ notes: String?) -> Bool {
        guard let notes else { return true }
        return notes.count <= 1000 && !notes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    static func isDigest(_ hash: String) -> Bool {
        hash.utf8.count == 64 && hash.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    static func bundled() throws -> Self {
        guard let url = Bundle(for: PluginMarketplace.self).url(forResource: "bundled-catalog", withExtension: "json"),
              let data = try? Data(contentsOf: url) else { throw PluginCatalogError.missingBundle }
        return try decode(data)
    }

    /// 两个官方仓库职责分开；精确路径边界保留旧缓存，不能用相似仓库名扩大信任范围。
    private static func trustedURL(_ url: URL, host: String, prefixes: [String]) -> Bool {
        guard url.scheme == "https", url.host == host, url.user == nil, url.password == nil,
              url.port == nil, url.query == nil, url.fragment == nil,
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              !components.percentEncodedPath.contains("%") else { return false }
        let parts = url.path.split(separator: "/", omittingEmptySubsequences: false).dropFirst()
        guard !parts.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }) else { return false }
        return prefixes.contains { url.path.hasPrefix($0) }
    }

    private static func isRepositoryLink(_ url: URL) -> Bool {
        trustedURL(url, host: "github.com", prefixes: [
            "/DeanWanghewei/NotchDeck/", "/DeanWanghewei/NotchDeck-Plugins/",
        ])
    }

    /// 新脚本来自独立仓库；旧地址仅为已发布目录和本机缓存保留，不接受重定向。
    static func isTrustedScriptURL(_ url: URL) -> Bool {
        trustedURL(url, host: "raw.githubusercontent.com", prefixes: [
            "/DeanWanghewei/NotchDeck-Plugins/main/adapters/",
            "/DeanWanghewei/NotchDeck/main/marketplace/scripts/",
        ]) && url.path.hasSuffix(".js")
    }

    static func isValidScriptSource(_ script: PluginScriptSource) -> Bool {
        guard let url = URL(string: script.url), isTrustedScriptURL(url),
              isDigest(script.sha256), validNotes(script.releaseNotes),
              PluginVersion(script.version) != nil else { return false }
        return true
    }
}

struct PluginListing: Codable, Equatable, Identifiable {
    let id: String
    var name: String
    var summary: String
    var details: String
    var systemImage: String
    var author: String
    var version: String
    var minimumAppVersion: String
    var capabilities: [String]
    var documentationURL: URL
    var sourceURL: URL
    /// schemaVersion 2 的可选字段；v1 目录与未声明脚本的条目解码为 nil。
    var script: PluginScriptSource?
    var package: PluginPackageSource? = nil
    var releaseNotes: String? = nil

    /// 下载位置由宿主按 id 和版本唯一推导，目录不能指定其他插件、可变别名或任意 URL。
    var validPackageURL: URL? {
        guard let package, package.format == "card-v1", PluginCatalog.isValidID(id),
              PluginVersion(version) != nil, PluginCatalog.isDigest(package.sha256),
              package.url == "https://raw.githubusercontent.com/DeanWanghewei/NotchDeck-Plugins/main/packages/\(id)/\(version)/plugin.json"
        else { return nil }
        return URL(string: package.url)
    }
}

struct PluginPackageSource: Codable, Equatable {
    let format: String
    let url: String
    let sha256: String
}

/// 市场适配脚本来源声明；version 独立于插件实现版本，仅用于脚本自身的更新比对。
struct PluginScriptSource: Codable, Equatable {
    let url: String
    let sha256: String
    let version: String
    var releaseNotes: String? = nil
}

/// 当前目录使用纯数字版本，按分量比较，避免 1.10 被字符串排序判成旧版。
struct PluginVersion: Comparable {
    private let components: [Int]

    init?(_ value: String) {
        let parts = value.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...3).contains(parts.count), parts.allSatisfy({
            !$0.isEmpty && $0.count <= 6 && $0.utf8.allSatisfy { (48...57).contains($0) }
        }) else { return nil }
        let numbers = parts.compactMap { Int($0) }
        guard numbers.count == parts.count else { return nil }
        components = numbers + Array(repeating: 0, count: 3 - numbers.count)
    }

    static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.components.lexicographicallyPrecedes(rhs.components)
    }
}

enum PluginCatalogError: Error, Equatable {
    case invalidCatalog, unsupportedSchema, missingBundle, network, http(Int)

    var message: String {
        switch self {
        case .invalidCatalog: return "插件目录格式无效，已保留当前目录。"
        case .unsupportedSchema: return "该目录需要更新版本的 NotchDeck，已保留当前目录。"
        case .missingBundle: return "未找到应用随附目录，请重新下载 NotchDeck。"
        case .network: return "无法连接 GitHub，仍可使用当前目录。"
        case .http(let status): return "GitHub 目录暂不可用（HTTP \(status)），仍可使用当前目录。"
        }
    }
}
