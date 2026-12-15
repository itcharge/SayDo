#!/usr/bin/env bash
# 运行 SayDoCore 全部单元测试；不依赖真实桌面、真实 API Key 或网络。
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

# 本机 SwiftPM 沙箱可能不可用，统一关闭沙箱。
exec swift test --disable-sandbox "$@"
