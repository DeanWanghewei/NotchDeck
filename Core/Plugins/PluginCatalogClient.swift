import Combine
import Foundation

typealias PluginCatalogCompletion = (Result<Data, PluginCatalogError>) -> Void
typealias PluginCatalogFetch = (@escaping PluginCatalogCompletion) -> AnyCancellable

/// 仅市场页面检查更新时读取固定 GitHub 目录。
enum PluginCatalogClient {
    static func fetch(configuration: URLSessionConfiguration = .ephemeral,
                      completion: @escaping PluginCatalogCompletion) -> AnyCancellable {
        PluginDownload.fetch(url: PluginCatalog.downloadURL, accept: "application/json",
                             maximumBytes: PluginCatalog.maximumBytes, configuration: configuration) { result in
            completion(result.mapError { error in
                switch error {
                case .network: return .network
                case .http(let status): return .http(status)
                case .tooLarge: return .invalidCatalog
                }
            })
        }
    }
}
