import Foundation
import WetoCore

extension HTTPFetching {

    /// Запрос с трассой: и удача, и отказ ложатся в журнал одинаково полно.
    /// Заголовки в трассу не попадают никогда — только адрес запроса.
    func fetchTraced(
        service: String,
        url: URL,
        headers: [String: String]
    ) async -> (result: Result<HTTPResponse, Error>, trace: GeoServiceTrace) {
        do {
            let answer = try await fetch(from: url, headers: headers)
            return (.success(answer), GeoServiceTrace(
                service: service,
                url: url.absoluteString,
                httpStatus: answer.statusCode,
                durationMilliseconds: Int((answer.duration * 1000).rounded()),
                body: String(data: answer.data, encoding: .utf8),
                phases: answer.phases
            ))
        } catch let failure as HTTPFetchError {
            return (.failure(failure), GeoServiceTrace(
                service: service,
                url: url.absoluteString,
                httpStatus: failure.statusCode,
                durationMilliseconds: Int((failure.response.duration * 1000).rounded()),
                body: String(data: failure.response.data, encoding: .utf8),
                failure: GeoFailure(failure).displayText,
                phases: failure.response.phases
            ))
        } catch let transport as HTTPTransportError {
            return (.failure(transport), GeoServiceTrace(
                service: service,
                url: url.absoluteString,
                failure: GeoFailure(transport).displayText,
                phases: transport.phases
            ))
        } catch {
            return (.failure(error), GeoServiceTrace(
                service: service,
                url: url.absoluteString,
                failure: GeoFailure(error).displayText
            ))
        }
    }
}
