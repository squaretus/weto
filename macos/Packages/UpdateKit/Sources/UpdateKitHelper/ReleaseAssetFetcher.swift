import Foundation
import UpdateKitCore

/// Скачивание небольших служебных ассетов релиза (`SHA256SUMS` и его подпись) в память.
///
/// Те же правила, что у пакета: первый адрес — только каталог релизов своего репозитория
/// на github.com, перенаправления — только на хосты доставки GitHub, только 200.
/// Потолок размера нужен потому, что ответ читается целиком под root.
public final class ReleaseAssetFetcher: NSObject, URLSessionTaskDelegate, @unchecked Sendable {

    /// Сумм на десяток файлов — килобайты; мегабайт с большим запасом.
    static let sizeLimit = 1 << 20

    private let configuration: UpdateFeedConfiguration

    public init(configuration: UpdateFeedConfiguration) {
        self.configuration = configuration
        super.init()
    }

    public func fetch(
        _ string: String,
        completion: @escaping @Sendable (Result<Data, Error>) -> Void
    ) {
        guard ReleasePackageURL.isTrusted(
            string, owner: configuration.owner, repository: configuration.repository
        ), let url = URL(string: string) else {
            completion(.failure(HelperError.invalidURL))
            return
        }

        var request = URLRequest(url: url)
        request.timeoutInterval = 30

        // Сессия на запрос: общий пул соединений здесь ничего не даёт.
        let session = URLSession(configuration: .ephemeral, delegate: self, delegateQueue: nil)
        session.dataTask(with: request) { data, response, error in
            session.finishTasksAndInvalidate()

            if let error {
                completion(.failure(error))
                return
            }
            if let http = response as? HTTPURLResponse, http.statusCode != 200 {
                completion(.failure(HelperError.httpError(http.statusCode)))
                return
            }
            guard let data, !data.isEmpty else {
                completion(.failure(HelperError.emptyResponse))
                return
            }
            guard data.count <= Self.sizeLimit else {
                completion(.failure(HelperError.downloadFailed("ответ больше \(Self.sizeLimit) байт")))
                return
            }
            completion(.success(data))
        }.resume()
    }

    public func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        guard let url = request.url, ReleasePackageURL.isTrustedRedirect(url) else {
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }
}
