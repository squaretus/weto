import Foundation
import WetoCore

/// Что спросить у одного сервиса адреса. Заголовки уже собраны, секретные тоже:
/// граница про настройки и хранилище секретов ничего не знает.
public struct IPServiceRequest: Equatable, Sendable {
    public let id: String
    public let name: String
    public let url: String
    public let jsonField: String?
    public let headers: [String: String]

    public init(service: IPService, headers: [String: String]) {
        self.id = service.id
        self.name = service.name
        self.url = service.url
        self.jsonField = service.field
        self.headers = headers
    }
}

/// Граница проверки адреса: спросить сервисы параллельно и вернуть их ответы
/// в том порядке, в каком их спрашивали.
public protocol IPChecking: Sendable {
    func check(_ requests: [IPServiceRequest]) async -> [IPServiceReading]
}

/// Один запрос на сервис, у каждого своя сессия `URLSession`: соединения между проверками
/// не живут (`URLSessionHTTPFetcher`), а мёртвое соединение туннеля с подменой адресов
/// не должно отдаваться следующему запросу. Нужен только внешний IPv4 — ни ipinfo,
/// ни подтверждение страны тут не спрашиваются.
public struct IPChecker: IPChecking {

    private let fetcher: HTTPFetching

    /// Без перенаправлений: заголовки запроса бывают секретными, и уходить с ним на чужой хост нельзя.
    public init(
        fetcher: HTTPFetching = URLSessionHTTPFetcher(
            timeout: Constants.geoRequestTimeoutSeconds, redirectPolicy: .refuse
        )
    ) {
        self.fetcher = fetcher
    }

    public func check(_ requests: [IPServiceRequest]) async -> [IPServiceReading] {
        await withTaskGroup(of: (Int, IPServiceReading).self) { group in
            for (index, request) in requests.enumerated() {
                group.addTask { (index, await ask(request)) }
            }
            var readings: [(Int, IPServiceReading)] = []
            for await item in group { readings.append(item) }
            return readings.sorted { $0.0 < $1.0 }.map(\.1)
        }
    }

    private func ask(_ request: IPServiceRequest) async -> IPServiceReading {
        guard IPService.isValidURL(request.url), let url = URL(string: request.url) else {
            return IPServiceReading(
                id: request.id, name: request.name, answer: .failure(.transport("некорректный URL")),
                trace: GeoServiceTrace(service: request.name, url: request.url, failure: "некорректный URL")
            )
        }
        let traced = await fetcher.fetchTraced(service: request.name, url: url, headers: request.headers)
        switch traced.result {
        case .success(let response):
            switch AddressCheck.extractAddress(from: response.data, field: request.jsonField) {
            case .success(let address):
                return IPServiceReading(
                    id: request.id, name: request.name, answer: .address(address), trace: traced.trace
                )
            case .failure(let failure):
                return IPServiceReading(
                    id: request.id, name: request.name, answer: .failure(failure), trace: traced.trace
                )
            }
        case .failure(let error):
            let failure: IPServiceFailure
            if let http = error as? HTTPFetchError {
                failure = .http(http.statusCode)
            } else {
                failure = .transport(GeoFailure(error).displayText)
            }
            return IPServiceReading(id: request.id, name: request.name, answer: .failure(failure), trace: traced.trace)
        }
    }
}
