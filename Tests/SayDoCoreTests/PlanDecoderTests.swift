import Foundation
import Testing
@testable import SayDoCore

@Suite("计划解码")
struct PlanDecoderTests {
    private let decoder = PlanDecoder(maxActions: 6)

    @Test("合法多动作计划与代码围栏")
    func decodesValidPlan() throws {
        let text = """
        ```json
        {
          "version": 1,
          "note": "先在地址栏输入网址",
          "actions": [
            {"op": "tap", "x": 512, "y": 62},
            {"op": "type", "text": "example.com"},
            {"op": "key", "combo": "cmd+l"},
            {"op": "scroll", "x": 500, "y": 500, "dx": 0, "dy": -3},
            {"op": "wait", "ms": 250},
            {"op": "done"}
          ],
          "summary": "已在地址栏输入网址"
        }
        ```
        """
        let plan = try decoder.decode(text)
        #expect(plan.version == 1)
        #expect(plan.note == "先在地址栏输入网址")
        #expect(plan.summary == "已在地址栏输入网址")
        #expect(plan.isDone)
        #expect(plan.actions.count == 6)
        #expect(plan.executableActions.count == 5)
        #expect(plan.actions[0] == .tap(x: 512, y: 62, button: .left, count: 1))
        #expect(plan.actions[1] == .type(text: "example.com"))
        #expect(plan.actions[2] == .key(combo: "cmd+l"))
        #expect(plan.actions[3] == .scroll(x: 500, y: 500, dx: 0, dy: -3))
        #expect(plan.actions[4] == .wait(ms: 250))
        #expect(plan.actions[5] == .done)
    }

    @Test("need_user 动作：解码原因，必填且限制长度，不计入可执行动作")
    func decodesNeedUserAction() throws {
        let plan = try decoder.decode(
            #"{"version":1,"note":"需要登录","actions":[{"op":"need_user","reason":" 页面要求扫码登录，需要你手动登录后继续 "}]}"#
        )
        #expect(plan.actions == [.needUser(reason: "页面要求扫码登录，需要你手动登录后继续")])
        #expect(plan.needUserReason == "页面要求扫码登录，需要你手动登录后继续")
        #expect(plan.executableActions.isEmpty)
        #expect(!plan.isDone)
        #expect(plan.actions[0].opName == "need_user")
        #expect(plan.actions[0].displaySummary.contains("需要你手动处理"))
        #expect(plan.actions[0].displaySummary.contains("扫码登录"))

        #expect(throws: PlanDecodingError.missingField("actions[0].reason")) {
            try decoder.decode(validPlanJSON(actions: #"{"op":"need_user"}"#))
        }
        for bad in [
            #"{"op":"need_user","reason":""}"#,
            #"{"op":"need_user","reason":"   "}"#,
            #"{"op":"need_user","reason":123}"#,
            #"{"op":"need_user","reason":"第一行\n第二行"}"#,
            #"{"op":"need_user","reason":"\#(String(repeating: "a", count: 201))"}"#,
        ] {
            #expect(throws: PlanDecodingError.invalidField("actions[0].reason")) {
                try decoder.decode(validPlanJSON(actions: bad))
            }
        }
    }

    @Test("可选 risk 字段：缺省为 L0，0–3 被解码，越界或类型错误被拒绝")
    func decodesPlanRisk() throws {
        let missing = try decoder.decode(validPlanJSON(actions: #"{"op":"wait","ms":100}"#))
        #expect(missing.risk == .l0)

        let declared = try decoder.decode(#"{"version":1,"risk":2,"note":"点击保存按钮","actions":[{"op":"wait","ms":100}]}"#)
        #expect(declared.risk == .l2)

        let high = try decoder.decode(#"{"version":1,"risk":3,"note":"确认支付","actions":[{"op":"wait","ms":100}]}"#)
        #expect(high.risk == .l3)

        #expect(throws: PlanDecodingError.invalidField("risk")) {
            try decoder.decode(#"{"version":1,"risk":4,"actions":[{"op":"wait","ms":100}]}"#)
        }
        #expect(throws: PlanDecodingError.invalidField("risk")) {
            try decoder.decode(#"{"version":1,"risk":-1,"actions":[{"op":"wait","ms":100}]}"#)
        }
        #expect(throws: PlanDecodingError.invalidField("risk")) {
            try decoder.decode(#"{"version":1,"risk":"high","actions":[{"op":"wait","ms":100}]}"#)
        }
        #expect(throws: PlanDecodingError.invalidField("risk")) {
            try decoder.decode(#"{"version":1,"risk":1.5,"actions":[{"op":"wait","ms":100}]}"#)
        }
    }

    @Test("open 动作：解码应用名，缺失/空/过长/含路径分隔符被拒绝")
    func decodesOpenAppAction() throws {
        let plan = try decoder.decode(
            #"{"version":1,"note":"打开文本编辑","actions":[{"op":"open","app":"  文本编辑 "},{"op":"done"}],"summary":"已打开"}"#
        )
        #expect(plan.actions.first == .openApp(name: "文本编辑"))
        #expect(plan.actions.first?.opName == "open")
        #expect(plan.actions.first?.displaySummary == "打开应用「文本编辑」")

        let bundle = try decoder.decode(validPlanJSON(actions: #"{"op":"open","app":"com.apple.TextEdit"},{"op":"done"}"#, summary: "已打开"))
        #expect(bundle.actions.first == .openApp(name: "com.apple.TextEdit"))

        #expect(throws: PlanDecodingError.missingField("actions[0].app")) {
            try decoder.decode(validPlanJSON(actions: #"{"op":"open"}"#))
        }
        for bad in [#"{"op":"open","app":""}"#, #"{"op":"open","app":"   "}"#, #"{"op":"open","app":"../Applications/Calculator.app"}"#, #"{"op":"open","app":"TextEdit/evil"}"#, #"{"op":"open","app":"\\evil"}"#, #"{"op":"open","app":123}"#, #"{"op":"open","app":"\#(String(repeating: "a", count: 81))"}"#] {
            #expect(throws: PlanDecodingError.invalidField("actions[0].app")) {
                try decoder.decode(validPlanJSON(actions: bad))
            }
        }
    }

    @Test("menu 动作：解码 2–4 级菜单路径并校验每一级")
    func decodesMenuAction() throws {
        let plan = try decoder.decode(
            #"{"version":1,"note":"转成纯文本","actions":[{"op":"menu","path":[" 格式 ","制作纯文本"]},{"op":"done"}],"summary":"已转换"}"#
        )
        #expect(plan.actions.first == .menu(path: ["格式", "制作纯文本"]))
        #expect(plan.actions.first?.opName == "menu")
        #expect(plan.actions.first?.displaySummary == "菜单「格式 › 制作纯文本」")

        let deep = try decoder.decode(validPlanJSON(
            actions: #"{"op":"menu","path":["文件","导出","PDF"]},{"op":"done"}"#,
            summary: "已导出"
        ))
        #expect(deep.actions.first == .menu(path: ["文件", "导出", "PDF"]))

        #expect(throws: PlanDecodingError.missingField("actions[0].path")) {
            try decoder.decode(validPlanJSON(actions: #"{"op":"menu"}"#))
        }
        for bad in [
            #"{"op":"menu","path":"格式"}"#,
            #"{"op":"menu","path":["格式"]}"#,
            #"{"op":"menu","path":["1","2","3","4","5"]}"#,
            #"{"op":"menu","path":["格式",123]}"#,
            #"{"op":"menu","path":["格式",""]}"#,
            #"{"op":"menu","path":["格式","   "]}"#,
            #"{"op":"menu","path":["格式",".."]}"#,
            #"{"op":"menu","path":["格式","a\nb"]}"#,
            #"{"op":"menu","path":["格式","\#(String(repeating: "a", count: 81))"]}"#,
        ] {
            do {
                _ = try decoder.decode(validPlanJSON(actions: bad))
                Issue.record("应拒绝无效菜单路径：\(bad)")
            } catch let error as PlanDecodingError {
                #expect(error == .invalidField("actions[0].path") || error == .invalidField("actions[0].path[1]"), "错误不符：\(error)")
            }
        }
    }

    @Test("模型在 JSON 前后加解释文字时仍能提取对象")
    func extractsObjectFromProse() throws {
        let text = "好的，下一步计划如下：{\"version\":1,\"note\":\"点击\",\"actions\":[{\"op\":\"tap\",\"x\":100,\"y\":200}],\"summary\":null} 请执行。"
        let plan = try decoder.decode(text)
        #expect(plan.actions == [.tap(x: 100, y: 200, button: .left, count: 1)])
        #expect(!plan.isDone)
        #expect(plan.summary == nil)
    }

    @Test("右键双击参数被保留")
    func decodesRightDoubleClick() throws {
        let json = validPlanJSON(actions: #"{"op":"tap","x":0,"y":1000,"button":"right","count":2}"#)
        let plan = try decoder.decode(json)
        #expect(plan.actions == [.tap(x: 0, y: 1000, button: .right, count: 2)])
    }

    @Test("done 计划必须带非空 summary")
    func doneRequiresSummary() {
        let noSummary = #"{"version":1,"actions":[{"op":"done"}]}"#
        #expect(throws: PlanDecodingError.missingSummary) { try decoder.decode(noSummary) }

        let emptySummary = #"{"version":1,"actions":[{"op":"done"}],"summary":"   "}"#
        #expect(throws: PlanDecodingError.missingSummary) { try decoder.decode(emptySummary) }
    }

    @Test("done 必须是最后一个动作")
    func doneMustBeLast() {
        let doneThenTap = #"{"version":1,"actions":[{"op":"done"},{"op":"tap","x":1,"y":1}],"summary":"完成"}"#
        #expect(throws: PlanDecodingError.actionsAfterDone) { try decoder.decode(doneThenTap) }

        let doneInMiddle = #"{"version":1,"actions":[{"op":"done"},{"op":"done"}],"summary":"完成"}"#
        #expect(throws: PlanDecodingError.actionsAfterDone) { try decoder.decode(doneInMiddle) }
    }

    @Test("动作数量上限把 done 计入")
    func enforcesMaxActions() {
        let decoder = PlanDecoder(maxActions: 3)
        let four = #"{"version":1,"actions":[{"op":"wait","ms":100},{"op":"wait","ms":100},{"op":"wait","ms":100},{"op":"done"}],"summary":"完成"}"#
        #expect(throws: PlanDecodingError.tooManyActions(4)) { try decoder.decode(four) }

        let three = #"{"version":1,"actions":[{"op":"wait","ms":100},{"op":"wait","ms":100},{"op":"done"}],"summary":"完成"}"#
        #expect(throws: Never.self) { try decoder.decode(three) }
    }

    @Test("未知动作与缺失字段被拒绝")
    func rejectsUnknownAndMissingFields() {
        #expect(throws: PlanDecodingError.unknownOperation("shell")) {
            try decoder.decode(validPlanJSON(actions: #"{"op":"shell","cmd":"rm -rf /"}"#))
        }
        #expect(throws: PlanDecodingError.missingField("actions[0].x")) {
            try decoder.decode(validPlanJSON(actions: #"{"op":"tap","y":10}"#))
        }
        #expect(throws: PlanDecodingError.missingField("actions[0].text")) {
            try decoder.decode(validPlanJSON(actions: #"{"op":"type"}"#))
        }
        #expect(throws: PlanDecodingError.missingField("actions[0].ms")) {
            try decoder.decode(validPlanJSON(actions: #"{"op":"wait"}"#))
        }
        #expect(throws: PlanDecodingError.missingField("actions[0].combo")) {
            try decoder.decode(validPlanJSON(actions: #"{"op":"key"}"#))
        }
    }

    @Test("字段类型严格：布尔值不能伪装成数字")
    func rejectsBooleansAsNumbers() {
        #expect(throws: PlanDecodingError.invalidField("actions[0].x")) {
            try decoder.decode(validPlanJSON(actions: #"{"op":"tap","x":true,"y":10}"#))
        }
        #expect(throws: PlanDecodingError.invalidField("actions[0].count")) {
            try decoder.decode(validPlanJSON(actions: #"{"op":"tap","x":10,"y":10,"count":1.5}"#))
        }
        #expect(throws: PlanDecodingError.invalidField("actions[0].count")) {
            try decoder.decode(validPlanJSON(actions: #"{"op":"tap","x":10,"y":10,"count":3}"#))
        }
        #expect(throws: PlanDecodingError.invalidField("actions[0].text")) {
            try decoder.decode(validPlanJSON(actions: #"{"op":"type","text":""}"#))
        }
        #expect(throws: PlanDecodingError.invalidField("actions[0].button")) {
            try decoder.decode(validPlanJSON(actions: #"{"op":"tap","x":10,"y":10,"button":"middle"}"#))
        }
    }

    @Test("空响应、非对象与版本不符")
    func rejectsInvalidEnvelope() {
        #expect(throws: PlanDecodingError.emptyResponse) { try decoder.decode("   \n ") }
        #expect(throws: PlanDecodingError.notObject) {
            try decoder.decode(#"[{"version":1,"actions":[{"op":"done"}],"summary":"x"}]"#)
        }
        #expect(throws: PlanDecodingError.unsupportedVersion(2)) {
            try decoder.decode(#"{"version":2,"actions":[{"op":"wait","ms":100}]}"#)
        }
        #expect(throws: PlanDecodingError.emptyPlan) {
            try decoder.decode(#"{"version":1,"actions":[]}"#)
        }
        #expect(throws: PlanDecodingError.invalidField("actions")) {
            try decoder.decode(#"{"version":1,"actions":{"op":"wait"}}"#)
        }
    }

    @Test("计划展示摘要不泄露输入文本")
    func actionSummaryRedactsTypedText() {
        let secret = "我的秘密口令 ABC-123"
        let plan = try? decoder.decode(validPlanJSON(
            actions: #"{"op":"type","text":"\#(secret)"},{"op":"done"}"#,
            summary: "完成"
        ))
        let summaries = plan?.actions.map(\.displaySummary) ?? []
        #expect(summaries.count == 2)
        #expect(summaries[0] == "输入文本（14 字）")
        #expect(!summaries.joined().contains("ABC-123"))
        #expect(summaries[1] == "结束任务")
    }
}
