import Combine
import Foundation

/// 目录和适配脚本共用传输策略。每个请求独占串行代理队列，响应超限和任务结束只回调一次。
final class PluginDownload: NSObject, URLSessionDataDelegate {
    enum Failure: Error {
        case network, http(Int), tooLarge
    }

    private let maximumBytes: Int
    private var completion: ((Result<Data, Failure>) -> Void)?
    private var buffer = Data()

    private init(maximumBytes: Int, completion: @escaping (Result<Data, Failure>) -> Void) {
        self.maximumBytes = maximumBytes
        self.completion = completion
    }

    static func fetch(url: URL, accept: String, maximumBytes: Int, configuration: URLSessionConfiguration,
                      completion: @escaping (Result<Data, Failure>) -> Void) -> AnyCancellable {
        let client = PluginDownload(maximumBytes: maximumBytes, completion: completion)
        configuration.timeoutIntervalForRequest = 12
        configuration.timeoutIntervalForResource = 15
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        let session = URLSession(configuration: configuration, delegate: client, delegateQueue: nil)
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.setValue(accept, forHTTPHeaderField: "Accept")
        let task = session.dataTask(with: request)
        task.resume()
        return AnyCancellable { task.cancel() }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let response = response as? HTTPURLResponse, response.statusCode == 200 else {
            finish(session, .failure(.http((response as? HTTPURLResponse)?.statusCode ?? 0)))
            completionHandler(.cancel)
            return
        }
        guard response.expectedContentLength <= maximumBytes else {
            finish(session, .failure(.tooLarge))
            completionHandler(.cancel)
            return
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard buffer.count + data.count <= maximumBytes else {
            finish(session, .failure(.tooLarge)); return
        }
        buffer.append(data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if error != nil { finish(session, .failure(.network)) }
        else { finish(session, .success(buffer)) }
    }

    private func finish(_ session: URLSession, _ result: Result<Data, Failure>) {
        guard let completion else { return }
        self.completion = nil
        session.invalidateAndCancel()
        completion(result)
    }
}
