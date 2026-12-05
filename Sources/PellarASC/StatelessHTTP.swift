import Foundation

/// Requests carry bearer tokens and responses carry user data, so neither may
/// reach a URL cache, cookie jar or credential store; `URLSession.shared`
/// persists them under `~/Library/Caches` and `~/Library/HTTPStorages`.
public enum StatelessHTTP {
    /// A new value on every read: configurations are mutable reference types.
    public static var configuration: URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        return configuration
    }

    public static let session = URLSession(configuration: configuration)
}
