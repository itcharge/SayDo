# Third-Party Notices

SayDo 的界面、提示词与代码由本项目独立设计与实现。以下列出开发过程中参考或致谢的开源项目与名称说明；相关名称与商标归其各自权利人所有，本项目与这些公司或项目不存在关联、合作或背书关系。

## 参考的开源项目

### OpenSkydive

- 项目：OpenSkydive（https://github.com/nafisfaysal/OpenSkydive）
- 用途：语音静音边界检测（`SpeechBoundaryDetector`）参考了该项目 `SpeechBoundary.swift` 中基于音频能量判断停顿的思路。
- 许可证：MIT License

```
MIT License

Copyright (c) 2026 Nafis Faysal

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```

### OpenSky

- 项目：OpenSky（https://github.com/saadkamal/opensky）
- 用途：局部画面区块对比（`PatchMatcher`）、审批前复核（`ApprovalGuard`）、本地操作影响评估（`ImpactEvaluator`）与本地快捷指令（`InstantCommandMatcher`）参考了该项目的思路与阈值设计。
- 许可证：MIT License

```
MIT License

Copyright (c) 2026 Saad Kamal and Opensky contributors

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```

### Freefall

- 项目：Freefall（https://github.com/walidboulanouar/freefall）
- 用途：语音会话状态流转与早提交交互（`VoiceInteractionState`、`VoiceSessionQueue`）参考了该项目的交互与实现思路。
- 许可证：MIT License

```
MIT License

Copyright (c) 2026 Freefall contributors

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```

## 名称说明

- OpenAI、ChatGPT、SkyDive 为 OpenAI 的产品或商标；SayDo 的交互方向受其启发，但未使用其界面素材、Logo 或代码。
- DeepSeek 为深度求索的模型与商标，SayDo 仅接入其兼容接口作为可选模型服务。
- 科大讯飞、讯飞语音听写为科大讯飞的产品与服务，SayDo 仅按其公开文档接入语音听写接口。
- 上述名称仅用于说明灵感来源、兼容性与服务接入，不表示任何关联、赞助或背书关系。
