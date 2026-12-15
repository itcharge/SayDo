import Foundation

/// 讯飞听写的请求参数（语言 / 口音 / 动态修正），由应用语音语言映射得到。
public struct XfyunRequestOptions: Equatable, Sendable {
    public let language: String
    public let accent: String?
    public let dynamicCorrection: Bool

    public init(language: String, accent: String?, dynamicCorrection: Bool) {
        self.language = language
        self.accent = accent
        self.dynamicCorrection = dynamicCorrection
    }

    /// zh → `zh_cn` + `mandarin` + 动态修正；en → `en_us`（不支持动态修正）。
    public static func forLocale(_ locale: Locale) -> XfyunRequestOptions {
        let code = locale.language.languageCode?.identifier.lowercased() ?? "zh"
        if code == "en" {
            return XfyunRequestOptions(language: "en_us", accent: nil, dynamicCorrection: false)
        }
        return XfyunRequestOptions(language: "zh_cn", accent: "mandarin", dynamicCorrection: true)
    }
}

/// 讯飞 WebSocket 文本帧（JSON）构造。
public enum XfyunFrame {
    public static let last = "{\"data\":{\"status\":2}}"

    public static func first(appID: String, options: XfyunRequestOptions, audioBase64: String) -> String? {
        var business: [String: Any] = [
            "language": options.language,
            "domain": "iat",
            "ptt": 1,
            "eos": 10000,
        ]
        if let accent = options.accent {
            business["accent"] = accent
        }
        if options.dynamicCorrection {
            business["dwa"] = "wpgs"
        }
        let payload: [String: Any] = [
            "common": ["app_id": appID],
            "business": business,
            "data": [
                "status": 0,
                "format": "audio/L16;rate=16000",
                "encoding": "raw",
                "audio": audioBase64,
            ],
        ]
        return jsonString(payload)
    }

    public static func continuation(audioBase64: String) -> String {
        let payload: [String: Any] = [
            "data": [
                "status": 1,
                "format": "audio/L16;rate=16000",
                "encoding": "raw",
                "audio": audioBase64,
            ],
        ]
        return jsonString(payload) ?? "{\"data\":{\"status\":1}}"
    }

    private static func jsonString(_ object: [String: Any]) -> String? {
        guard JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(withJSONObject: object),
              let text = String(data: data, encoding: .utf8) else {
            return nil
        }
        return text
    }
}

// MARK: - 响应解析

public struct XfyunResponse: Decodable, Equatable, Sendable {
    public let code: Int
    public let message: String?
    public let sid: String?
    public let data: XfyunResponseData?

    public init(code: Int, message: String? = nil, sid: String? = nil, data: XfyunResponseData? = nil) {
        self.code = code
        self.message = message
        self.sid = sid
        self.data = data
    }
}

public struct XfyunResponseData: Decodable, Equatable, Sendable {
    public let status: Int?
    public let result: XfyunResponseResult?

    public init(status: Int? = nil, result: XfyunResponseResult? = nil) {
        self.status = status
        self.result = result
    }
}

public struct XfyunResponseResult: Decodable, Equatable, Sendable {
    public let sn: Int?
    public let ls: Bool?
    public let bg: Int?
    public let ed: Int?
    public let ws: [XfyunResponseWord]?
    public let pgs: String?
    public let rg: [Int]?

    public init(
        sn: Int? = nil,
        ls: Bool? = nil,
        bg: Int? = nil,
        ed: Int? = nil,
        ws: [XfyunResponseWord]? = nil,
        pgs: String? = nil,
        rg: [Int]? = nil
    ) {
        self.sn = sn
        self.ls = ls
        self.bg = bg
        self.ed = ed
        self.ws = ws
        self.pgs = pgs
        self.rg = rg
    }
}

public struct XfyunResponseWord: Decodable, Equatable, Sendable {
    public let bg: Int?
    public let cw: [XfyunResponseWordCandidate]?

    public init(bg: Int? = nil, cw: [XfyunResponseWordCandidate]? = nil) {
        self.bg = bg
        self.cw = cw
    }
}

public struct XfyunResponseWordCandidate: Decodable, Equatable, Sendable {
    public let w: String?
    public let sc: Double?

    public init(w: String? = nil, sc: Double? = nil) {
        self.w = w
        self.sc = sc
    }
}

/// 单次响应应用后的结果。
public struct XfyunAssemblerUpdate: Equatable, Sendable {
    public let text: String
    public let isFinal: Bool

    public init(text: String, isFinal: Bool) {
        self.text = text
        self.isFinal = isFinal
    }
}

/// 拼接讯飞听写结果，支持 `dwa=wpgs` 动态修正：
/// - `pgs == "apd"` 或缺失：追加当前 `sn` 的结果；
/// - `pgs == "rpl"` 且带 `rg: [start, end]`：先移除 `sn` 落在 `[start, end]` 的旧结果，再用当前结果替换；
/// - `ls == true` 或 `data.status == 2` 表示最终结果。
public struct XfyunResultAssembler: Equatable, Sendable {
    public struct Entry: Equatable, Sendable {
        public var sn: Int
        public var text: String
    }

    public private(set) var entries: [Entry] = []
    public private(set) var isFinished = false

    public init() {}

    public var text: String {
        entries.map(\.text).joined()
    }

    public mutating func apply(_ response: XfyunResponse) -> XfyunAssemblerUpdate {
        if let data = response.data {
            if let result = data.result {
                let pieces = result.ws?.flatMap { $0.cw?.compactMap(\.w) ?? [] } ?? []
                let fragment = pieces.joined()
                let sn = result.sn ?? ((entries.last?.sn ?? 0) + 1)

                if result.pgs == "rpl", let range = result.rg, range.count >= 2 {
                    entries.removeAll { $0.sn >= range[0] && $0.sn <= range[1] }
                }
                if let index = entries.firstIndex(where: { $0.sn == sn }) {
                    entries[index].text = fragment
                } else if !fragment.isEmpty {
                    entries.append(Entry(sn: sn, text: fragment))
                    entries.sort { $0.sn < $1.sn }
                }
                if result.ls == true {
                    isFinished = true
                }
            }
            if data.status == 2 {
                isFinished = true
            }
        }
        return XfyunAssemblerUpdate(text: text, isFinal: isFinished)
    }
}

/// 讯飞业务错误码到中文原因的映射。
public enum XfyunErrorMapper {
    public static func reason(code: Int, message: String?) -> String {
        switch code {
        case 10005:
            return "AppID 授权失败或未开通语音听写服务，请检查 AppID 以及控制台是否已开通「语音听写（流式版）」"
        case 10163:
            return "请求参数错误或单帧音频过长"
        case 11200:
            return "未授权该功能或授权已过期"
        case 11201, 11202:
            return "请求过于频繁或并发超限，请稍后重试"
        case 11203:
            return "授权已过期"
        case 10200:
            return "会话读取超时"
        case 10014, 10114:
            return "会话超时"
        default:
            let detail = message?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return detail.isEmpty ? "讯飞服务返回错误" : detail
        }
    }
}

/// 把 16kHz / 16bit / 单声道 PCM 切成讯飞推荐的 40ms 帧（1280 字节）。
public struct XfyunAudioChunker: Equatable, Sendable {
    public static let chunkSize = 1280

    public private(set) var pending = Data()

    public init() {}

    public mutating func feed(_ data: Data) -> [Data] {
        pending.append(data)
        var chunks: [Data] = []
        while pending.count >= Self.chunkSize {
            chunks.append(Data(pending.prefix(Self.chunkSize)))
            pending.removeFirst(Self.chunkSize)
        }
        return chunks
    }

    /// 取出不足一帧的剩余字节；确保长度为偶数（16bit 采样）。
    public mutating func flush() -> Data? {
        guard !pending.isEmpty else { return nil }
        let usable = pending.count - (pending.count % 2)
        guard usable > 0 else {
            pending.removeAll()
            return nil
        }
        let data = Data(pending.prefix(usable))
        pending.removeAll()
        return data
    }
}
