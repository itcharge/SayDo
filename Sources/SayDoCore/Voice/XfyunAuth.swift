import CryptoKit
import Foundation

/// 讯飞语音听写（流式版）WebAPI 的鉴权 URL 生成。
///
/// 参考：https://www.xfyun.cn/doc/asr/voicedictation/API.html
/// - date：UTC 时间的 RFC1123 字符串（允许与服务器相差 5 分钟）
/// - signature_origin：`host: <host>\ndate: <date>\nGET <path> HTTP/1.1`
/// - signature：`base64(HMAC-SHA256(signature_origin, APISecret))`
/// - authorization：`base64(api_key="<APIKey>", algorithm="hmac-sha256", headers="host date request-line", signature="<signature>")`
public enum XfyunAuth {
    public static let defaultHost = "iat-api.xfyun.cn"
    public static let defaultPath = "/v2/iat"

    /// UTC RFC1123 时间，例如 `Wed, 10 Jul 2019 07:35:43 GMT`。
    public static func rfc1123Date(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        return formatter.string(from: date)
    }

    public static func signature(
        host: String,
        path: String,
        date: String,
        apiSecret: String,
        method: String = "GET"
    ) -> String {
        let origin = "host: \(host)\ndate: \(date)\n\(method) \(path) HTTP/1.1"
        let key = SymmetricKey(data: Data(apiSecret.utf8))
        let code = HMAC<SHA256>.authenticationCode(for: Data(origin.utf8), using: key)
        return Data(code).base64EncodedString()
    }

    public static func authorization(apiKey: String, signature: String) -> String {
        "api_key=\"\(apiKey)\", algorithm=\"hmac-sha256\", headers=\"host date request-line\", signature=\"\(signature)\""
    }

    /// 生成带鉴权参数的 `wss://` 地址。
    public static func signedURL(
        config: XfyunConfig,
        host: String = defaultHost,
        path: String = defaultPath,
        date: Date = Date()
    ) -> URL? {
        let value = config.trimmed
        guard !value.apiKey.isEmpty, !value.apiSecret.isEmpty else { return nil }
        let dateString = rfc1123Date(date)
        let sig = signature(host: host, path: path, date: dateString, apiSecret: value.apiSecret)
        let authOrigin = authorization(apiKey: value.apiKey, signature: sig)
        let auth = Data(authOrigin.utf8).base64EncodedString()
        var components = URLComponents()
        components.scheme = "wss"
        components.host = host
        components.path = path
        components.percentEncodedQuery = [
            "authorization=\(percentEncode(auth))",
            "date=\(percentEncode(dateString))",
            "host=\(percentEncode(host))",
        ].joined(separator: "&")
        return components.url
    }

    /// 仅保留 RFC3986 unreserved 字符，避免 base64 中的 `+ / =` 在查询串里被误解析。
    public static func percentEncode(_ value: String) -> String {
        var allowed = CharacterSet()
        allowed.insert(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }
}
