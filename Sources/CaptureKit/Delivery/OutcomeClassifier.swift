import Foundation

public enum FailureKind: String, Sendable, Equatable {
    case network, timeout, requestTimeout, rateLimited, serverError          // transient
    case authentication, invalidConfiguration, clientError, unexpectedResponse // permanent
    case localFile, folderUnavailable
}

public enum DeliveryOutcome: Sendable, Equatable {
    case delivered
    case retry(FailureKind, message: String, retryAfter: TimeInterval?)
    case permanent(FailureKind, message: String)
}

/// Raw result of a transport attempt. Contains no content, credentials or URLs.
public struct TransportResult: Sendable, Equatable {
    public var statusCode: Int?
    public var retryAfterHeader: String?
    /// `URLError.Code.rawValue` when the failure was a URLError.
    public var urlErrorCode: Int?
    public var otherError: String?

    public init(statusCode: Int? = nil, retryAfterHeader: String? = nil, urlErrorCode: Int? = nil, otherError: String? = nil) {
        self.statusCode = statusCode; self.retryAfterHeader = retryAfterHeader
        self.urlErrorCode = urlErrorCode; self.otherError = otherError
    }
}

public enum OutcomeClassifier {
    public static func classify(_ result: TransportResult, now: Date = Date()) -> DeliveryOutcome {
        if let code = result.statusCode {
            let retryAfter = parseRetryAfter(result.retryAfterHeader, now: now)
            switch code {
            case 200...299: return .delivered
            case 408: return .retry(.requestTimeout, message: "HTTP 408 Request Timeout", retryAfter: retryAfter)
            case 429: return .retry(.rateLimited, message: "HTTP 429 Too Many Requests", retryAfter: retryAfter)
            case 500...599: return .retry(.serverError, message: "HTTP \(code) server error", retryAfter: retryAfter)
            case 401, 403: return .permanent(.authentication, message: "HTTP \(code): authentication rejected. Check the credentials.")
            case 404, 410: return .permanent(.invalidConfiguration, message: "HTTP \(code): endpoint not found. Check the URL.")
            case 400...499: return .permanent(.clientError, message: "HTTP \(code): request rejected by the endpoint")
            default: return .permanent(.unexpectedResponse, message: "HTTP \(code): unexpected response")
            }
        }
        if let raw = result.urlErrorCode {
            return classify(urlError: URLError.Code(rawValue: raw))
        }
        return .retry(.network, message: result.otherError ?? "Transfer failed", retryAfter: nil)
    }

    static func classify(urlError code: URLError.Code) -> DeliveryOutcome {
        switch code {
        case .timedOut:
            return .retry(.timeout, message: "The request timed out", retryAfter: nil)
        case .notConnectedToInternet, .networkConnectionLost, .cannotConnectToHost, .cannotFindHost,
             .dnsLookupFailed, .internationalRoamingOff, .dataNotAllowed, .callIsActive, .resourceUnavailable:
            return .retry(.network, message: "Network unavailable (\(code.rawValue))", retryAfter: nil)
        case .badURL, .unsupportedURL:
            return .permanent(.invalidConfiguration, message: "The endpoint URL is invalid")
        case .secureConnectionFailed, .serverCertificateUntrusted, .serverCertificateHasBadDate,
             .serverCertificateHasUnknownRoot, .serverCertificateNotYetValid, .clientCertificateRejected,
             .appTransportSecurityRequiresSecureConnection:
            return .permanent(.invalidConfiguration, message: "Secure connection failed. Check the endpoint's certificate and that it uses HTTPS.")
        case .userAuthenticationRequired:
            return .permanent(.authentication, message: "Authentication required")
        default:
            return .retry(.network, message: "Network error (\(code.rawValue))", retryAfter: nil)
        }
    }

    /// Retry-After: delta-seconds or an HTTP-date.
    public static func parseRetryAfter(_ header: String?, now: Date = Date()) -> TimeInterval? {
        guard let header = header?.trimmingCharacters(in: .whitespaces), !header.isEmpty else { return nil }
        if let seconds = TimeInterval(header) { return max(seconds, 0) }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        if let date = formatter.date(from: header) { return max(date.timeIntervalSince(now), 0) }
        return nil
    }
}
