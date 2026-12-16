import Foundation
import Testing
@testable import SayDoCore

@Suite("完成校验")
struct CompletionVerifierTests {
    private let frame = testFrame()

    @Test("校验 JSON：明确完成、明确未完成、低置信度未完成")
    func parsesCompletionChecks() {
        #expect(ModelCompletionVerifier.parse(#"{"done":true,"confidence":0.9,"reason":"文稿里已有 hello"}"#)
            == .complete(confidence: 0.9, reason: "文稿里已有 hello"))
        #expect(ModelCompletionVerifier.parse(#"{"done":false,"confidence":0.2,"reason":"输入框还是空的"}"#)
            == .incomplete(reason: "输入框还是空的"))
        if case .incomplete(let reason) = ModelCompletionVerifier.parse(#"{"done":true,"confidence":0.2,"reason":"不确定"}"#) {
            #expect(reason.contains("置信度不足"))
            #expect(reason.contains("不确定"))
        } else {
            Issue.record("低置信度应判为未完成")
        }
    }

    @Test("校验 JSON：Markdown 围栏、前后杂文与非法内容")
    func parsesWrappedOrInvalidJSON() {
        let fenced = "```json\n{\"done\":true,\"confidence\":0.8,\"reason\":\"页面已显示搜索结果\"}\n```"
        #expect(ModelCompletionVerifier.parse(fenced)
            == .complete(confidence: 0.8, reason: "页面已显示搜索结果"))
        let prose = "校验结果：{\"done\":false,\"confidence\":0.9,\"reason\":\"还在草稿里\"}，仅供参考。"
        #expect(ModelCompletionVerifier.parse(prose) == .incomplete(reason: "还在草稿里"))
        for malformed in ["这不是 JSON", "{}", #"{"done":"maybe","confidence":0.5}"#] {
            if case .unavailable = ModelCompletionVerifier.parse(malformed) {
                // 预期：格式不可用，不当作任务失败
            } else {
                Issue.record("应判为不可用：\(malformed)")
            }
        }
    }

    @Test("校验请求复用模型客户端，并通过 JSON 与截图提问")
    func verifiesThroughModelClient() async {
        let client = ReplayModelClient(scriptedJSON: [
            #"{"done":false,"confidence":0.85,"reason":"屏幕上没有输入 hello"}"#,
        ])
        let verifier = ModelCompletionVerifier(client: client, profile: testReplayProfile())
        let check = await verifier.verify(instruction: "在文本编辑里输入 hello", summary: "已输入 hello", frame: frame)
        #expect(check == .incomplete(reason: "屏幕上没有输入 hello"))
        let requests = await client.recordedRequests()
        #expect(requests.count == 1)
        #expect(requests[0].requiresJSONObject)
        #expect(requests[0].image?.jpegData == frame.imageData)
        #expect(requests[0].temperature == 0)
        #expect(requests[0].userText.contains("在文本编辑里输入 hello"))
        #expect(requests[0].userText.contains("已输入 hello"))
    }

    @Test("校验请求失败降级为不可用，不把网络故障当作未完成")
    func networkFailureIsUnavailable() async {
        let client = ReplayModelClient(replies: [.failure(.network("offline"))])
        let verifier = ModelCompletionVerifier(client: client, profile: testReplayProfile())
        let check = await verifier.verify(instruction: "输入 hello", summary: "已输入 hello", frame: frame)
        if case .unavailable(let reason) = check {
            #expect(!reason.isEmpty)
        } else {
            Issue.record("网络失败应为 unavailable，实际：\(check)")
        }
    }
}
