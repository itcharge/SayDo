import Foundation

/// 默认模型配置。DeepSeek-Flash 只是一个可替换的预设，不进入核心循环。
public extension ModelProfile {
    static let deepSeekFlashID = "deepseek-flash"

    static var deepSeekFlash: ModelProfile {
        ModelProfile(
            id: deepSeekFlashID,
            title: "DeepSeek-Flash 4.1",
            adapter: .openAICompatible,
            baseURL: builtInURL("https://api.deepseek.com"),
            modelID: "deepseek-flash",
            keychainAccount: "deepseek-flash",
            capabilities: ModelCapabilities(vision: true, jsonObjectMode: true, streaming: true),
            imagePolicy: ImagePolicy(maxSide: 1440, jpegQuality: 0.72, detail: .high),
            reasoning: .off,
            thinkingParameter: .deepSeekDisabledV1,
            limits: ModelLimits(
                timeout: 90,
                maxOutputTokens: 1024,
                maxRetries: 1,
                retryBaseDelay: 0.4,
                retryJitter: 0.2
            ),
            dataBoundary: .cloud
        )
    }

    /// 内置常量 URL 的构造失败属于编程错误；避免在业务代码里散落强制解包。
    static func builtInURL(_ string: String) -> URL {
        guard let url = URL(string: string) else {
            preconditionFailure("Invalid built-in URL: \(string)")
        }
        return url
    }
}
