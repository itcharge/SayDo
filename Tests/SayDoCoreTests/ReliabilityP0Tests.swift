import CoreGraphics
import Foundation
import ImageIO
import Testing
@testable import SayDoCore

private func okChatBody(_ content: String) -> String {
    let root: [String: Any] = [
        "choices": [
            [
                "message": ["role": "assistant", "content": content],
                "finish_reason": "stop",
            ],
        ],
        "usage": ["prompt_tokens": 11, "completion_tokens": 22, "total_tokens": 33],
    ]
    guard let data = try? JSONSerialization.data(withJSONObject: root),
          let string = String(data: data, encoding: .utf8) else {
        return "{}"
    }
    return string
}

private func makeJPEG(
    width: Int,
    height: Int,
    background: CGFloat,
    patchRect: CGRect? = nil,
    patchColor: CGFloat = 1
) -> Data {
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    guard let context = CGContext(
        data: nil,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: width * 4,
        space: colorSpace,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else { preconditionFailure("无法创建位图上下文") }
    context.setFillColor(CGColor(red: background, green: background, blue: background, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    if let patchRect {
        context.setFillColor(CGColor(red: patchColor, green: patchColor, blue: patchColor, alpha: 1))
        context.fill(patchRect)
    }
    guard let image = context.makeImage() else { preconditionFailure("无法生成测试图像") }
    let data = NSMutableData()
    guard let destination = CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil) else {
        preconditionFailure("无法创建 JPEG 输出")
    }
    CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.92] as CFDictionary)
    precondition(CGImageDestinationFinalize(destination), "JPEG 编码失败")
    return data as Data
}

@Suite("点击后效与防空转（P0）")
struct ActionOutcomeAndGuardTests {
    @Test("动作确认不会生效（禁用控件）时反馈未生效并让模型换方法")
    func actionNoEffectFeedsBackAndContinues() async throws {
        let frames = ScriptedFrameSource(frames: [
            testFrame(sequence: 1, imageData: Data([0xFF, 0xD8, 0xFF, 0x31, 0xD9])),
            testFrame(sequence: 2, imageData: Data([0xFF, 0xD8, 0xFF, 0x32, 0xD9])),
        ])
        let executor = RecordingExecutor(noEffectAtZeroBasedIndex: 0)
        let elements = StaticWindowElementProvider(list: [
            AXElementSummary(role: "AXButton", label: "创建", isTextInput: false, normalizedX: 500, normalizedY: 300),
        ])
        let client = ReplayModelClient(scriptedJSON: [
            validPlanJSON(actions: #"{"op":"tap_element","id":1}"#, note: "点击创建"),
            validPlanJSON(actions: #"{"op":"done"}"#, summary: "已处理"),
        ])
        let engine = LoopEngine(frameSource: frames, executor: executor, elementProvider: elements)

        let outcome = await engine.run(
            runID: "run-no-effect",
            instruction: "点击创建按钮",
            profile: testReplayProfile(),
            planner: Planner(client: client),
            options: RunOptions(mode: .auto, maxSteps: 4, localFastPath: false),
            approver: ScriptedApprover(),
            onEvent: { _ in }
        )

        #expect(outcome.status == .completed(summary: "已处理"))
        #expect(outcome.steps == 2)
        #expect(outcome.executedActions == 0, "确认不会生效的动作不记为已执行")
        let requests = await client.recordedRequests()
        #expect(requests.count == 2)
        #expect(requests[1].userText.contains("未生效(1/1)"))
        #expect(requests[1].userText.contains("禁用状态"))
        #expect(requests[1].userText.contains("点击 (500, 300)（目标 [AXButton]「测试按钮」）"))
    }

    @Test("焦点失败且窗口没有空白输入框时，提示双击条目标题进入编辑而不是继续 type")
    func focusFailureHintPointsToEditableItems() async throws {
        let frames = ScriptedFrameSource(frames: [
            testFrame(sequence: 1, imageData: Data([0xFF, 0xD8, 0xFF, 0x51, 0xD9])),
            testFrame(sequence: 2, imageData: Data([0xFF, 0xD8, 0xFF, 0x52, 0xD9])),
        ])
        let focusError = ActionExecutionError.typeTargetNotFocused("焦点角色 AXOutline")
        let executor = RecoveringExecutor(failures: [focusError])
        let elements = StaticWindowElementProvider(list: [
            AXElementSummary(
                role: "AXTextField",
                label: "新建待办",
                isTextInput: false,
                isEditableItem: true,
                normalizedX: 940,
                normalizedY: 483
            ),
            AXElementSummary(role: "AXButton", label: "添加提醒事项", isTextInput: false, normalizedX: 740, normalizedY: 183),
        ])
        let client = ReplayModelClient(scriptedJSON: [
            validPlanJSON(actions: #"{"op":"type","text":"买牛奶"}"#, note: "输入买牛奶"),
            validPlanJSON(actions: #"{"op":"done"}"#, summary: "已改名为买牛奶"),
        ])
        let engine = LoopEngine(frameSource: frames, executor: executor, elementProvider: elements)

        let outcome = await engine.run(
            runID: "run-focus-editable",
            instruction: "把新建待办改名为买牛奶",
            profile: testReplayProfile(),
            planner: Planner(client: client),
            options: RunOptions(mode: .auto, maxSteps: 4),
            approver: ScriptedApprover(),
            onEvent: { _ in }
        )

        #expect(outcome.status == .completed(summary: "已改名为买牛奶"))
        let requests = await client.recordedRequests()
        #expect(requests.count == 2)
        #expect(requests[1].userText.contains("没有空白输入控件"))
        #expect(requests[1].userText.contains("count=2"))
        #expect(requests[1].userText.contains("[AXTextField「新建待办」]"))
    }

    @Test("连续输入焦点失败时升级反馈，列出可输入控件并提示改用 tap_element")
    func focusFailureHintEscalates() async throws {
        let frames = ScriptedFrameSource(frames: [
            testFrame(sequence: 1, imageData: Data([0xFF, 0xD8, 0xFF, 0x41, 0xD9])),
            testFrame(sequence: 2, imageData: Data([0xFF, 0xD8, 0xFF, 0x42, 0xD9])),
            testFrame(sequence: 3, imageData: Data([0xFF, 0xD8, 0xFF, 0x43, 0xD9])),
        ])
        let focusError = ActionExecutionError.typeTargetNotFocused("焦点角色 AXButton「创建」")
        let executor = RecoveringExecutor(failures: [focusError, focusError])
        let elements = StaticWindowElementProvider(list: [
            AXElementSummary(role: "AXButton", label: "创建", isTextInput: false, normalizedX: 500, normalizedY: 300),
            AXElementSummary(role: "AXTextField", label: "搜索", isTextInput: true, normalizedX: 560, normalizedY: 130),
        ])
        let client = ReplayModelClient(scriptedJSON: [
            validPlanJSON(actions: #"{"op":"type","text":"你好"}"#, note: "输入你好"),
            validPlanJSON(actions: #"{"op":"type","text":"世界"}"#, note: "输入世界"),
            validPlanJSON(actions: #"{"op":"done"}"#, summary: "完成"),
        ])
        let engine = LoopEngine(frameSource: frames, executor: executor, elementProvider: elements)

        let outcome = await engine.run(
            runID: "run-focus-fail",
            instruction: "在搜索框里输入你好",
            profile: testReplayProfile(),
            planner: Planner(client: client),
            options: RunOptions(mode: .auto, maxSteps: 5),
            approver: ScriptedApprover(),
            onEvent: { _ in }
        )

        #expect(outcome.status == .completed(summary: "完成"))
        let requests = await client.recordedRequests()
        #expect(requests.count == 3)
        #expect(requests[1].userText.contains("请先用 tap_element 点击元素清单里的输入控件"))
        #expect(requests[1].userText.contains("#2 [AXTextField「搜索」]"))
        #expect(requests[2].userText.contains("已连续 2 次输入因焦点不对失败"))
        #expect(requests[2].userText.contains("tap_element"))
    }
}

@Suite("画面实质变化分析")
struct FrameChangeAnalyzerTests {
    @Test("小幅改动不算实质变化，大面积改动算实质变化")
    func distinguishesSubstantiveChange() throws {
        let base = makeJPEG(width: 640, height: 360, background: 0.5)
        // 单个网格单元大小（64×36 网格 → 每格 10×10 像素）内的小色块。
        let minor = makeJPEG(width: 640, height: 360, background: 0.5, patchRect: CGRect(x: 100, y: 100, width: 10, height: 10))
        let major = makeJPEG(width: 640, height: 360, background: 0.5, patchRect: CGRect(x: 100, y: 100, width: 240, height: 180))

        let minorDiff = try #require(FrameChangeAnalyzer.analyze(from: base, to: minor))
        #expect(!minorDiff.isSubstantive, "变化面积 \(minorDiff.percentText) 应低于阈值")

        let majorDiff = try #require(FrameChangeAnalyzer.analyze(from: base, to: major))
        #expect(majorDiff.isSubstantive, "变化面积 \(majorDiff.percentText) 应达到阈值")
        #expect(majorDiff.changedCells > minorDiff.changedCells)
    }

    @Test("相同画面没有变化；无法解码的数据返回 nil")
    func identicalAndInvalidImages() {
        let base = makeJPEG(width: 320, height: 180, background: 0.4)
        let same = FrameChangeAnalyzer.analyze(from: base, to: base)
        #expect(same?.changedCells == 0)
        #expect(same?.isSubstantive == false)
        #expect(FrameChangeAnalyzer.analyze(from: Data([0x01]), to: base) == nil)
    }
}

@Suite("严格 JSON Schema 输出")
struct PlanJSONSchemaTests {
    @Test("Schema 结构严格：对象禁止额外字段且所有属性必填，动作分支覆盖全部 op")
    func schemaIsStrictAndComplete() throws {
        let schema = PlanJSONSchema.schema(maxActions: 4)
        #expect(schema["additionalProperties"] as? Bool == false)
        let required = Set(try #require(schema["required"] as? [String]))
        let properties = try #require(schema["properties"] as? [String: Any])
        #expect(required == Set(properties.keys))
        #expect(required == ["version", "risk", "note", "actions", "summary"])

        let actions = try #require(properties["actions"] as? [String: Any])
        #expect(actions["maxItems"] as? Int == 4)
        #expect(actions["minItems"] as? Int == 1)
        let items = try #require(actions["items"] as? [String: Any])
        let branches = try #require(items["anyOf"] as? [[String: Any]])
        #expect(branches.count == 10)

        var seenOps: Set<String> = []
        for branch in branches {
            #expect(branch["additionalProperties"] as? Bool == false)
            let branchRequired = Set(try #require(branch["required"] as? [String]))
            let branchProperties = try #require(branch["properties"] as? [String: Any])
            #expect(branchRequired == Set(branchProperties.keys))
            let opProperty = try #require(branchProperties["op"] as? [String: Any])
            let ops = try #require(opProperty["enum"] as? [String])
            #expect(ops.count == 1)
            if let op = ops.first { seenOps.insert(op) }
        }
        #expect(seenOps == ["tap", "tap_element", "type", "key", "scroll", "open", "menu", "wait", "need_user", "done"])
    }

    @Test("Planner 在请求中附带严格 Schema")
    func plannerAttachesSchema() async throws {
        let client = ReplayModelClient(scriptedJSON: [validPlanJSON(actions: #"{"op":"done"}"#, summary: "完成")])
        let planner = Planner(client: client, maxActions: 4)
        _ = try await planner.plan(
            instruction: "打开访达",
            frame: testFrame(),
            history: [],
            profile: testReplayProfile()
        )
        let request = try #require(await client.recordedRequests().first)
        let rawSchema = try #require(request.responseJSONSchema)
        #expect(request.responseSchemaName == PlanJSONSchema.schemaName)
        let schema = try jsonObject(from: Data(rawSchema.utf8))
        #expect(schema["additionalProperties"] as? Bool == false)
    }

    @Test("开启 jsonSchemaMode 时发送 response_format: json_schema")
    func clientSendsJSONSchema() async throws {
        var profile = testDeepSeekProfile()
        profile.capabilities.jsonSchemaMode = true
        let stub = StubHTTPTransport(steps: [.response(status: 200, body: okChatBody("{}"))])
        let client = OpenAICompatibleClient(
            profile: profile,
            keyStore: InMemoryAPIKeyStore(["deepseek-flash": "fixture-api-key"]),
            transport: stub,
            sleeper: { _ in }
        )
        let request = CompletionRequest(
            system: "s",
            userText: "u",
            image: nil,
            requiresJSONObject: true,
            maxOutputTokens: 512,
            temperature: 0,
            responseJSONSchema: PlanJSONSchema.jsonString(maxActions: 4),
            responseSchemaName: PlanJSONSchema.schemaName
        )
        _ = try await client.complete(request)

        let body = try jsonObject(from: stub.requests().first?.httpBody)
        let format = try #require(body["response_format"] as? [String: Any])
        #expect(format["type"] as? String == "json_schema")
        let jsonSchema = try #require(format["json_schema"] as? [String: Any])
        #expect(jsonSchema["name"] as? String == "saydo_plan")
        #expect(jsonSchema["strict"] as? Bool == true)
        let schema = try #require(jsonSchema["schema"] as? [String: Any])
        #expect(schema["additionalProperties"] as? Bool == false)
    }

    @Test("网关不支持 json_schema 时降级为 json_object 重试一次")
    func clientFallsBackToJSONObject() async throws {
        var profile = testDeepSeekProfile()
        profile.capabilities.jsonSchemaMode = true
        let rejected = #"{"error":{"message":"response_format.type: json_schema is not supported"}}"#
        let stub = StubHTTPTransport(steps: [
            .response(status: 400, body: rejected),
            .response(status: 200, body: okChatBody("{}")),
        ])
        let client = OpenAICompatibleClient(
            profile: profile,
            keyStore: InMemoryAPIKeyStore(["deepseek-flash": "fixture-api-key"]),
            transport: stub,
            sleeper: { _ in }
        )
        let request = CompletionRequest(
            system: "s",
            userText: "u",
            image: nil,
            requiresJSONObject: true,
            maxOutputTokens: 512,
            temperature: 0,
            responseJSONSchema: PlanJSONSchema.jsonString(maxActions: 4)
        )
        _ = try await client.complete(request)

        let requests = stub.requests()
        #expect(requests.count == 2)
        let first = try jsonObject(from: requests[0].httpBody)
        #expect((first["response_format"] as? [String: Any])?["type"] as? String == "json_schema")
        let second = try jsonObject(from: requests[1].httpBody)
        #expect((second["response_format"] as? [String: Any])?["type"] as? String == "json_object")
    }

    @Test("旧配置缺少 jsonSchemaMode 字段时按 false 解码")
    func capabilitiesDecodeLegacyDefaults() throws {
        let legacy = #"{"vision":true,"jsonObjectMode":true,"streaming":true,"audioStreaming":false}"#
        let capabilities = try JSONDecoder().decode(ModelCapabilities.self, from: Data(legacy.utf8))
        #expect(capabilities.jsonSchemaMode == false)
        #expect(capabilities.jsonObjectMode == true)
        #expect(capabilities.streaming == true)

        var updated = capabilities
        updated.jsonSchemaMode = true
        let encoded = try JSONEncoder().encode(updated)
        let decoded = try JSONDecoder().decode(ModelCapabilities.self, from: encoded)
        #expect(decoded == updated)
    }
}
