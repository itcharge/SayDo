# SayDo 改进待办清单

> 依据：`docs/freefall-implementation-analysis.md`、`docs/opensky-implementation-analysis.md` 与 2026-12-17 的现状诊断。  
> 原则：一次只做一件；每件先写「能复现问题」的失败测试，再实现，再跑全量测试并记录前后对比。  
> 基线：`swift test --disable-sandbox` → 218 tests / 19 suites 全部通过（0.47s）。

## 验证方式

| 层级     | 手段                                                                  | 说明                              |
| ------ | ------------------------------------------------------------------- | ------------------------------- |
| 单元     | `PatchMatcherTests` / `ImpactEvaluatorTests` / `ApprovalGuardTests` | 纯函数与协议注入，不需要 GUI 权限             |
| 闭环     | `LoopEngineTests` + `ScriptedFrameSource` / `ReplayModelClient`     | 模拟「点了没反应」「批准后画面变了」「模型低报风险」等真实失败 |
| 全量     | `swift test --disable-sandbox`                                      | 每步结束必须全绿；有意改变旧行为的测试同步更新并在本文记录原因 |
| 真机（人工） | 构建 `SayDo.app`，跑 3 个固定任务                                            | 登录/搜索/发送消息各一次，记录步数、耗时、是否误报      |

## 待办

|   |   |   |
| - | - | - |

- [x] **T1 动作后验证**：`PatchMatcher`（点击区域 240×108、120ms 二次采样、|Δ|>84、0.3% 封顶 320 像素）+ `FramePatchVerifier` + `LoopEngine` 在「无可见变化」时跳过剩余动作、反馈给模型换方法，连续 3 次才停。
- [x] **T2 审批绑定与批准后重验**：`ApprovalBinding` 记录前台应用 + 目标落点 + 画面；批准后重新采帧，前台应用变了或目标区域变了就作废重规划，不再按旧画面点击。
- [x] **T3 本地影响评估**：`ImpactEvaluator`（危险控件词表 + 应用类别 + 键位语义 + 输入换行=提交）；模型 `risk` 只能升不能降；删除对输入文本的关键词误报。
- [x] **T4 编号控件引用与提示词精简**：AX 控件清单编号（`target` 引用），执行前解析成真实坐标；T4b 已删掉系统提示里的具体应用补丁段落，改为结构化约束（见 T4b 记录）。
- [x] **T5 本地命令快路径**：打开应用/按键/滚动等常见命令本地 0 延迟执行，不走模型。
- [x] **T6 语音会话上下文与早转写**：同一次语音会话作为一个任务上下文；已修复停顿断句卡住的噪声底缺陷，并把停顿阈值 520ms → 400ms 提前收句（见 T6 记录）。
- [x] **T2b 审批复核两处遗留**：审批绑定改用解析后的具体动作（`tapTarget` 也能取到落点）；用户点允许瞬间（切回目标应用之前）捕获前台应用，切走了直接作废。
- [x] **T2c 审批 HUD 只展示本地事实**：不再回显模型 `note`，改为「本地识别的敏感目标 + 本地风险级别」。

## 进度记录

### T1 动作后验证（完成）

- 改动文件：
  - 新增 `Sources/SayDoCore/Perception/PatchMatcher.swift`：`PatchMatcher` 区块对比（240×108、像素阈值 84、允许 0.3% 封顶 320 像素；解码失败退化为字节比较）。
  - 新增 `Sources/SayDoCore/Acting/ActionVerifier.swift`：`PostActionVerifying` 协议 + `FramePatchVerifier`（等 180ms 采一帧，未变化再等 120ms 复采；`wait`/`open` 不验证）。
  - `Sources/SayDoCore/Pipeline/LoopEngine.swift`：新增 `verifier` 注入；动作执行后验证；无可见变化时跳过本计划剩余动作、写入历史反馈并继续下一轮；连续 3 次无可见变化才以失败收口；有验证器时旧的整屏 digest 守卫不再重复拦截。
  - `Sources/SayDo/AppModel.swift`：`launchRun` 里复用同一个 `ScreenFrameSource` 创建 `FramePatchVerifier` 注入 `LoopEngine`。
  - 新增 `Tests/SayDoCoreTests/ActionVerificationTests.swift`（12 个测试）。
- 验证：
  - 实现前：12 个新测试中 21 处断言失败（红）。
  - 实现后：12/12 通过；全量 `swift test --disable-sandbox` → **230 tests / 22 suites 全部通过**；`swift build --disable-sandbox` 通过。
- 行为变化：无验证器（旧单测）时行为不变；真机路径启用验证后，「点了没反应」不再继续执行同计划后续动作，也不再靠整屏哈希误杀。

### T2 审批绑定与批准后重验（完成）

- 改动文件：
  - 新增 `Sources/SayDoCore/Acting/ApprovalGuard.swift`：`ApprovalBinding`（前台 bundle id + 归一化目标落点 + 提案帧序号）、`ApprovalRecheckOutcome`（`proceed(updatedFrame:)` / `invalidated(reason:)`）、`ApprovalGuarding` 协议、`FrameApprovalGuard`（应用切换先判、再采帧做局部对比、采帧失败不误杀）、`SystemFrontmostAppProvider`（NSWorkspace，自家 HUD 在前台时返回 nil）。
  - `Sources/SayDoCore/Pipeline/LoopEngine.swift`：`ApprovalRequest` 增加 `binding`；新增 `approvalGuard` 注入；请求审批前记录现场；用户允许后、执行前复核，现场变化则本计划作废（不执行任何动作、反馈模型「审批等待期间现场已变化」并重新规划），复核通过则用复核时采到的新帧执行。
  - `Sources/SayDo/AppModel.swift`：`launchRun` 注入 `FrameApprovalGuard`。
  - `Tests/SayDoCoreTests/TestSupport.swift`：`RecordingExecutor` 记录执行时使用的帧。
  - 新增 `Tests/SayDoCoreTests/ApprovalGuardTests.swift`（7 个测试）。
- 验证：
  - 实现前：7 个新测试 12 处断言失败（红）。
  - 实现后：7/7 通过；全量 `swift test --disable-sandbox` → **237 tests / 24 suites 全部通过**；`swift build` 通过。
- 行为变化：无 `approvalGuard` 时旧行为不变；真机路径批准后会复核前台应用与目标区域。

### T3 本地影响评估（完成）

- 改动文件：
  - 新增 `Sources/SayDoCore/Policy/ImpactEvaluator.swift`：`ImpactKind`（none < agree < move < send < run < delete < pay）、`PolicyContext`（前台应用 + AX 元素）、`ImpactEvaluator`（中英文控件词表 + 无害白名单 + 应用类别 terminal/messenger/mail/files + 键位语义：回车/⌘回车/Delete/⌘V + 输入含换行=提交；点击按最近控件在 ±30/±40 归一化单位内匹配）。
  - `Sources/SayDoCore/Policy/PolicyEngine.swift`：`review(..., context:)` 接入本地评估（风险只升不降）；`ReviewedAction` 增加 `impact` / `impactLabel`；`planRisk` 只保留「输入文本含敏感身份信息 → L3」，删除输入文本里的动作词关键词扫描。
  - `Sources/SayDoCore/Pipeline/LoopEngine.swift`：新增 `appProvider` 注入，每步把前台应用与元素清单放进 `PolicyContext` 交给策略层。
  - `Sources/SayDoCore/Acting/ApprovalGuard.swift`：`FrontmostAppProviding` 增加 `frontmostAppName()`（默认 nil），`SystemFrontmostAppProvider` 用 `localizedName` 实现。
  - `Sources/SayDo/AppModel.swift`：注入 `SystemFrontmostAppProvider`。
  - 新增 `Tests/SayDoCoreTests/ImpactEvaluatorTests.swift`（16 个测试）；`TestSupport` 增加 `StaticFrontmostAppProvider`。
- 验证：
  - 实现前：16 个新测试 94 处断言失败（红）。
  - 实现后：16/16 通过；全量 `swift test --disable-sandbox` → **253 tests / 27 suites 全部通过**；`swift build` 通过。
- 行为变化：模型把「发送/删除/支付」按钮标成 risk 0 也会被本地拦下要求确认；在文本编辑里输入「请帮我发送这封邮件」不再误弹确认；输入密码等敏感文本仍按 L3 确认；微信/邮件/终端里的回车、换行、终端粘贴按提交/运行处理。

### T4 编号控件引用（完成；提示词精简部分未做）

- 改动文件：
  - `Sources/SayDoCore/Contract/Actions.swift`：新增 `PlannedAction.tapTarget(index:button:count:)`，摘要为「点击控件 #N」。
  - `Sources/SayDoCore/Planning/PlanDecoder.swift`：`tap` 同时支持 `{"target":N}`（优先，1–999 整数）与旧的 `x/y`。
  - `Sources/SayDoCore/Policy/PolicyEngine.swift`、`Sources/SayDoCore/Policy/ImpactEvaluator.swift`：编号范围/次数校验；本地影响评估直接按清单下标取控件，不依赖坐标容差。
  - `Sources/SayDoCore/Acting/ActionVerifier.swift`、`Sources/SayDoCore/Acting/EventExecutor.swift`、`Sources/SayDo/HUD/HUDController.swift`：适配新动作；执行器拒绝未解析的编号引用。
  - `Sources/SayDoCore/Pipeline/LoopEngine.swift`：执行前用本步元素清单把 `target` 解析成真实归一化坐标；编号不存在时不注入事件、作为可恢复失败反馈模型。
  - `Sources/SayDoCore/Planning/PromptBuilder.swift`：元素清单编号 `#1..N`，新增 `{"op":"tap","target":12}` 指引。
  - 新增 `Tests/SayDoCoreTests/TargetReferenceTests.swift`（9 个测试）。
- 验证：新增 9 个测试通过；全量 `swift test --disable-sandbox` → **262 tests / 29 suites 全部通过**；`swift build` 通过。（本轮编号引用的测试与实现同批完成，未单独记录红灯。）
- 遗留：系统提示里 bilibili/微信/文本编辑/保存对话框等具体应用补丁段落尚未删除（`PlannerTests` 有 3 个测试锁定这些文案，删除需同步改测试并在真机复验），留待 T4b。

### T5 本地命令快路径（完成）

- 改动文件：
  - 新增 `Sources/SayDoCore/Planning/InstantCommandMatcher.swift`：`InstantCommandMatcher`（从模型请求的用户文本里提取 `<<< 用户任务 >>>`；只匹配完整短指令：打开应用、回车/Esc/Tab/空格/Delete、上下滚动；复合意图、长句、含特殊字符的应用名一律不匹配）+ `LocalFirstModelClient`（第一轮命中本地命令直接返回计划，否则转发给真实模型；每个 run 只本地命中一次）。
  - `Sources/SayDo/AppModel.swift`：`launchRun` 用 `LocalFirstModelClient` 包住真实模型客户端。
  - 新增 `Tests/SayDoCoreTests/InstantCommandTests.swift`（6 个测试，含「底层模型为空回放脚本时本地命令仍能完成」的闭环验证）。
- 验证：
  - 实现前：6 个新测试 11 处断言失败（红）。
  - 实现后：6/6 通过；全量 `swift test --disable-sandbox` → **268 tests / 30 suites 全部通过**；`swift build` 通过。
- 行为变化：语音或文字说「打开 Safari」「按回车」「向下滚动」时不再调用模型；`LoopEngine` 仍照常采帧、过策略与审批，只是省掉模型往返。仍会先截一帧（执行与策略需要当前画面几何）。

### T4b 提示词精简（完成）

- 现象：`PromptBuilder.systemPrompt` 近 5800 字符，包含 bilibili 地址栏、微信/飞书回车发送、文本编辑 Cmd+N、保存对话框、富文本转纯文本等具体应用补丁；每加一个应用补丁就多一段，挤占模型注意力且难以维护。
- 改动：
  - `Sources/SayDoCore/Planning/PromptBuilder.swift`：删除上述应用补丁段落，改为 4 条结构化约束——①「一次只做当前阶段」；②「提交类操作优先使用应用默认的提交方式，不要靠猜自绘界面的按钮坐标」；③「done 的 summary 必须写出截图中可验证的完成依据」；④「模态对话框直接操作对话框本身」「不要仅因任务提到格式/纯文本就先去改格式」。保留安全规则、risk 口径、编号控件引用、动作格式与登录弹窗处理。
  - `Tests/SayDoCoreTests/PlannerTests.swift`：有意更新 2 个锁定旧文案的测试——`systemPromptGuidesContinuationAndBrowserSearch` → `systemPromptUsesStructuralConstraintsInsteadOfAppPatches`（断言新约束存在、提示词 < 4200 字符、不含 bilibili/微信/飞书/文本编辑/站内搜索框/地址栏/Cmd+N）；`systemPromptGuidesChatSendWithReturn` → `systemPromptGuidesGenericSubmitWithoutAppPatches`（断言通用提交约束、不含具体应用名）。
- 验证：改测试后先红灯（15 处断言失败）；实现后 `PlannerTests` 13/13 通过；全量 **277 tests / 30 suites**。
- 遗留：提示词精简后的真实任务成功率需在真机/评测集上复验（本轮只做了单测）。

### T2b 审批复核两处遗留（完成）

- 现象（真机记录遗留 1）：① 审批绑定传的是 `executableActions`，其中 `tapTarget` 尚未解析，`focusPoint` 取不到落点，复核退化为整幅比较；② `AppModel.approveCurrentPlan` 先 `refocusTargetApp()` 再恢复 continuation，`LoopEngine` 复核时前台应用已经是目标应用，用户切走再点允许的检查被掩盖。
- 改动：
  - `Sources/SayDoCore/Pipeline/LoopEngine.swift`：把控件编号解析提前到请求审批之前，`approvalGuard.snapshot` 改用解析后的 `concreteActions`；`ApprovalDecision` 由 enum 改为带 `observedFrontmostBundleID` 的 struct（保留 `.allowOnce` / `.deny` 静态值与 `allowing(frontmostBundleID:)` 工厂）；批准后若「点允许瞬间观察到的前台应用」与提案时不同，直接以「审批等待期间前台应用已从 X 切换到 Y」作废并重规划，不再依赖切回后的复核；复核通过仍用最新帧执行。
  - `Sources/SayDo/AppModel.swift`：新增 `observedFrontmostBundleID()`，在 `approveCurrentPlan` 切回目标应用**之前**捕获前台应用，随 `.allowing(frontmostBundleID:)` 回传。
  - `Tests/SayDoCoreTests/ApprovalGuardTests.swift`：`ScriptedApprovalGuard` 记录传给 snapshot 的动作；新增 2 个测试——「用户点允许瞬间前台应用已切走：直接作废不执行，不依赖切回目标应用后的复核」「审批绑定使用解析后的具体动作：tapTarget 也能取到目标落点」。
- 验证：新增 2 个测试实现前编译红灯（缺 `allowing` 工厂）；实现后审批相关 9/9 通过；全量 **277 tests / 30 suites**。

### T2c 审批 HUD 只展示本地事实（完成）

- 现象（真机记录遗留 2）：审批卡片直接展示模型 `note`，屏幕注入内容可能借 `note` 误导用户点击允许。
- 改动：
  - `Sources/SayDoCore/Pipeline/LoopEngine.swift`：`PlanPresentation.localFactLine`——由本地策略层结果生成「本地识别到敏感目标：『发送』；风险按本地规则评为 L2 需确认」或「本地未识别到敏感控件；…」。
  - `Sources/SayDo/HUD/HUDView.swift`、`HUDController.swift`：审批卡片正文与高度估算改用 `localFactLine`，不再读取 `plan.plan.note`。
  - `Tests/SayDoCoreTests/ImpactEvaluatorTests.swift`：新增「审批卡片用本地事实摘要，不回显模型 note 文案」（note 写入注入式文案，断言摘要含本地/发送/L2 且不含 note）。
- 验证：新增测试实现前编译红灯；实现后通过；全量 **277 tests / 30 suites**。

### T5b 应用别名归一（完成，真机复测发现）

- 现象：真机语音说「打开计算器」被讯飞识别成同音的「打开计算机」，本地命令快路径按字面打开应用失败（`找不到应用「计算机」`），多走一轮模型才靠截图确认计算器已打开。
- 改动：`Sources/SayDoCore/Planning/InstantCommandMatcher.swift` 新增 `appAliases`（计算机→计算器、计算器应用→计算器、系统偏好设置/偏好设置→系统设置、文本编辑器→文本编辑），`validatedAppName` 返回前归一；`Tests/SayDoCoreTests/InstantCommandTests.swift` 新增 `normalizesCommonAppAliases`（3 处断言先红灯后通过）。
- 验证：`InstantCommandTests` 7/7；全量 **278 tests / 30 suites**。

### T6 语音会话上下文与早转写（完成：停顿断句修复 + 400ms 早收句）

- 现象（2026-12-17 23:17 真机日志）：语音模式下说完一句话后，停顿很久也不提交分句，最后只能手动取消（`capture cancelled hadSegments=false`）；00:21 的长会话里同样出现 9 秒停顿不触发收句、整段 30 秒才在结束聆听时一次提交。
- 根因（`SpeechBoundaryDetector`）：麦克风真实底噪 rms≈0.0057（-44.8 dBFS），而噪声底初始为 -55 dB 且只在「未说话」时缓慢更新。底噪高于起始阈值（-45 dB）后，底噪本身被当成说话 → `voiced=true`；说话期间噪声底不更新，释放阈值 `max(-54, noiseFloor+5)` 一直低于真实底噪 → 永远不释放、`quietMs` 恒为 0，停顿收句永远不触发。
- 改动：
  - `Sources/SayDoCore/Voice/SpeechBoundaryDetector.swift`：新增 `backgroundMarginDb`（12 dB）、`backgroundAdaptation`（0.5）、`peakDecayDbPerFrame`（0.25）。说话中记录本段峰值电平，比峰值低 ≥12 dB 的帧视为环境底噪并让噪声底快速向上收敛；未说话时只比噪声底高 ≤12 dB 的电平也按底噪处理并抬高噪声底，不再误判为开始说话。持续大声说话仍不会抬高噪声底（原测试保持通过）。
  - `Tests/SayDoCoreTests/SpeechBoundaryDetectorTests.swift`：新增 2 个测试（真实底噪 -44.7 dB 下能识别停顿；说话期间底噪高于陈旧噪声底时能收敛）。
  - `Tests/SayDoCoreTests/VoiceInteractionStateTests.swift`：新增 1 个状态机测试（真实底噪 rms 0.0058 下说完一句 700ms 内触发 `flushPhrase`）。
- 验证：
  - 实现前：3 个新测试 4 处断言失败（红），复现真机症状。
  - 实现后：语音相关 50 tests 全部通过；全量 `swift test --disable-sandbox` → **274 tests / 30 suites 全部通过**（首次运行 `needUserWaitsForScreenChangeThenResumes` 偶发失败一次，单独重复 3 次均通过，与本次改动无关）。
- 说明：会话上下文（`VoiceSessionQueue` 的 `cumulativeInstruction` / `priorContext` / 执行中转向）此前已实现，本轮未改；`silenceBoundaryMs` 默认仍为 520ms。
- 真机复测（2026-12-17 23:23，重新打包后的 `dist/SayDo.app`）：连续说了 5 句，日志全部出现 `silence boundary flush quiet=525–557ms`，讯飞 `phrase final` 在 flush 后 143–230ms 返回，`segment committed` 紧随其后并立即启动分句 run。例如：最后一句语音帧约 23:23:45.59 → 停顿判定 46.141（quiet=555ms）→ 讯飞最终结果 46.285 → 分句提交 46.290 → run 启动 46.307，**说完到提交约 0.7s**（此前为永不提交、只能取消）。
- 早转写（本轮补做）：`Sources/SayDoCore/Voice/VoiceModels.swift` 的 `VoiceTuning.silenceBoundaryMs` 默认 520ms → 400ms（参考 OpenSky 云端 360ms 停顿，留 40ms 余量），停顿判定到收句再提前约 120ms；`Tests/SayDoCoreTests/VoiceInteractionStateTests.swift` 同步更新 3 个时间点断言（400ms 阈值下的 flush/commit 时刻）与真实底噪测试（700ms → 520ms 内必须收句），并修正默认值断言。改断言后先红灯（3 个用例 6 处失败），实现后语音相关 43/43 通过；全量 **277 tests / 30 suites**。
- 备注：`LoopEngineTests.needUserWaitsForScreenChangeThenResumes` 在并行跑全量时因 `needUserWaitMs: 500` 偶发调度超时并在 `requests[1]` 越界崩溃，已把该测试等待上限放宽到 3000ms（正常路径仍约 2ms 恢复），连续两次全量运行均全绿。
- 未做：400ms 阈值对真机「句中停顿被提前切开」的概率尚未实测；若误切增多可回调到 440–460ms。

## 真机验证记录（2026-12-17，打包应用 `dist/SayDo.app` 0.1.0 (6)）

环境：macOS 26.7.3，2560×1440 主屏，DeepSeek-Flash 云端配置，`仅危险确认` 模式，辅助功能/屏幕录制/麦克风均已授权；本地签名 `SayClick Local Signing`（每次重新打包都会触发一次钥匙串密码授权，需人工允许）。

| 任务                            | 验证点                 | 结果     | 步数 / 动作 / 耗时            | 备注                                                                                            |
| ----------------------------- | ------------------- | ------ | ----------------------- | --------------------------------------------------------------------------------------------- |
| 打开计算器                         | T5 本地快路径            | 成功     | 1 / 1 / 0.47s（首次 1.07s） | `latency=0.1ms tokens=0`，无模型请求、无审批                                                            |
| 用计算器计算 23 乘 17                | T1 验证 + T4 编号       | 修复后成功  | 5 / 14 / 13.97s         | 修复前 3 步 6.0s 失败；修复后结果 391 正确，无审批误报；中间多一轮（模型按 Return 后重做，改用点击等号）                               |
| 文本编辑输入「SayDo 真机验证 2026-12-17」 | T1 验证 + T4 编号       | 修复后成功  | 2 / 2 / 3.61s           | 修复前 3 步 5.13s 失败；修复后 AX 读回文本一致                                                                |
| 终端输入 `echo saydo-ok` 并回车      | T3 本地影响评估 + T2 审批复核 | 成功     | 4 / 4 / 28.8s（含审批等待）    | 模型 declaredRisk=1，本地按「终端 Return=运行」升到 L2 并弹审批；第一次批准后因目标区域画面变化作废重规划，第二次批准后执行成功，终端输出 `saydo-ok` |
| 受控：审批等待期间切到访达再点允许             | T2 前台应用复核           | 作废并重规划 | 4 / 4 / 29.7s（含审批等待）    | 复核拦下了（记录原因为「目标区域画面已变化」）；见下方遗留 1                                                               |

真机发现并已修复的问题（均在最终构建中）：

1. **区块对比垂直翻转**：`PatchMatcher` 把 top-left 的 y 映射成 `height - 1 - y`，落点不在画面垂直中心时会比较到镜像区域（计算器窗口在下半屏，每次点击都判「无可见变化」）。已改为 `row = y`，并新增下半屏落点测试。
2. **只比较落点区块会漏掉「控件在这里、结果显示在别处」**：计算器数字键改变的是上方显示屏，不在 240×108 区块内。已增加整幅兜底：落点区块外（排除顶部 3% 菜单栏）变化 ≥48 像素即算可见变化；整幅比较（`type`/`key`/`menu`）同样改用 48 像素阈值（原 320 对单字符输入过严）。
3. **点击文本输入控件被误判**：点击已聚焦的输入框本身可能没有任何可见变化（光标闪烁相位相同），导致同计划的 `type` 被跳过。已对 `tapTarget` 命中 `isTextInput` 的点击跳过验证。
4. **控件清单上限 30 项**：计算器按键较多，数字 1/2/3 等被截断，模型只能猜编号（把 #30 当成 2）。默认预算提高到 48（`AccessibilityElementCollector.defaultMaxElements = 48`）。

修复后全量测试：**271 tests / 30 suites 全部通过**。

### 2026-12-17 23:32 复验（本轮改动后，`dist/SayDo.app` 重新打包）

| 任务 | 结果 | 步数 / 动作 / 耗时 | 说明 |
|---|---|---|---|
| 计算器：23×17（清空后） | 成功 | 3 / 6 / 8.36s | 提示词精简后模型仍正确用编号控件（#40/#41/#22/#39/#19）完成，结果 391，无审批误报；比精简前（5 步 / 14 动作 / 13.97s）步数与耗时均下降 |
| 语音「打开计算器」 | 成功（别名修复前） | 2 步 / 1.84s | 停顿收句 `silence boundary flush quiet=403ms`（400ms 阈值生效），讯飞 phrase final 在 206ms 后返回，分句提交到 run 启动约 0.2s；ASR 识别成「打开计算机」，本地命令打开失败后由模型补完（已用 T5b 别名归一修复） |

真机验证遗留（建议后续处理）：

1. **审批复核的前台应用检查被「先切回目标应用」掩盖**：`AppModel` 在用户点允许后先 `refocusTargetApp()` 把目标应用切回前台，随后 `LoopEngine` 才 `recheck`，所以用户切到访达再点允许时 `frontmostBundleID` 已经是终端，应用切换检查没有触发，靠整幅画面变化才拦下。另外 `binding.targetPoint` 对 `tapTarget` 取不到落点（`focusPoint` 只认 `.tap/.scroll`），复核退化为整幅比较，容易因无关变化作废。建议：用解析后的 concrete actions 生成 binding；在 `refocusTargetApp` 之前（或点击允许瞬间）捕获前台应用并校验。
2. **审批 HUD 展示模型 `note` 文案**：可能被屏幕注入内容误导，建议改为只展示本地事实（动作摘要 + 影响标签 + 风险级别），不直接展示模型计划描述。
3. ~~**自签名构建的钥匙串授权**~~（已处理）：每次重新打包都会弹一次登录钥匙串密码框。现已支持环境变量密钥模式：`APIKeyStoreFactory` 在对应环境变量非空时优先使用环境变量且不读取钥匙串；设置 `SAYDO_USE_ENV_KEYS=1` 时完全禁用钥匙串并跳过旧钥匙串迁移；讯飞 AppID/APIKey/APISecret 与 OpenAI 语音 Key 同样支持环境变量。真机验证统一用 `./scripts/run_app.sh`（读取 `.env.local` 并强制环境变量模式），打包脚本输出也会提示该命令。
4. 模型对计算器 Return 语义不熟（按 Return 未得到预期结果后重做一轮），属于模型能力问题，非代码缺陷。

## 汇总

| 步骤              | 状态                             | 新增测试       | 全量测试                      |
| --------------- | ------------------------------ | ---------- | ------------------------- |
| **基线**          | **—**                          | **—**      | **218 tests / 19 suites** |
| **T1 动作后验证**    | **完成（真机修复 3 处）**               | **12 + 2** | **230 → 271 / 30**        |
| **T2 审批绑定与复核**  | **完成（真机审批链路通过，复核细节见遗留 1）**     | **7**      | **237 / 24**              |
| **T3 本地影响评估**   | **完成（真机终端 Return 升 L2 已验）**    | **16**     | **253 / 27**              |
| **T4 编号控件引用**   | **完成（含 T4b 提示词精简）**             | **9 + 1 + 2** | **262 → 278 / 30**        |
| **T5 本地命令快路径**  | **完成（真机 0.47s / 0 tokens 已验）** | **6**      | **268 / 30**              |
| **T6 语音会话与早转写** | **完成（停顿修复 + 400ms 早收句；真机复测通过）** | **3** | **274 → 278 / 30** |
| **T2b 审批复核遗留**  | **完成（解析后绑定 + 允许瞬间前台应用）**       | **2**      | **278 / 30**              |
| **T2c 审批 HUD 本地事实** | **完成（不回显模型 note）**               | **1**      | **278 / 30**              |
| **T5b 应用别名归一** | **完成（真机发现：计算机→计算器）**            | **1**      | **278 / 30**              |
| **真机修复合计**      | **区块翻转、整幅兜底、文本输入点击例外、预算 48**   | **+3**     | **271 / 30**              |
