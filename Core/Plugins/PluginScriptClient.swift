import Combine
import Foundation

typealias PluginScriptCompletion = (Result<Data, PluginScriptError>) -> Void
typealias PluginScriptFetch = (URL, @escaping PluginScriptCompletion) -> AnyCancellable

enum PluginScriptError: Error, Equatable {
    case network, http(Int), tooLarge, checksumMismatch, storage, unavailable

    var message: String {
        switch self {
        case .network: return "无法下载脚本，请检查网络后重试"
        case .http(let status): return "脚本暂不可用（HTTP \(status)），已保留当前脚本"
        case .tooLarge: return "脚本超过 256 KiB 上限，已保留当前脚本"
        case .checksumMismatch: return "脚本校验不符，已保留当前脚本"
        case .storage: return "无法写入脚本文件，请检查应用 Data 目录权限"
        case .unavailable: return "脚本不存在或已损坏，请重新安装"
        }
    }
}

/// 仅在用户显式点击“更新/安装脚本”时下载；传输策略与目录刷新一致：
/// 固定来源、拒绝重定向（防把请求带去任意主机）、256 KiB 上限、无 Cookie 与缓存。
enum PluginScriptClient {
    static let maximumBytes = 256 * 1024

    static func fetch(url: URL, configuration: URLSessionConfiguration = .ephemeral,
                      completion: @escaping PluginScriptCompletion) -> AnyCancellable {
        guard PluginCatalog.isTrustedScriptURL(url) else {
            completion(.failure(.unavailable))
            return AnyCancellable {}
        }
        return PluginDownload.fetch(url: url, accept: "text/plain, application/javascript",
                                    maximumBytes: maximumBytes, configuration: configuration) { result in
            completion(result.mapError { error in
                switch error {
                case .network: return .network
                case .http(let status): return .http(status)
                case .tooLarge: return .tooLarge
                }
            })
        }
    }
}
