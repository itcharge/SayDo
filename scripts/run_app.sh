#!/usr/bin/env bash
# 以环境变量密钥模式启动 dist/SayDo.app：完全不访问钥匙串，避免重建签名后弹登录钥匙串密码框。
#
# 用法：
#   ./scripts/run_app.sh
#   SAYDO_ENV_FILE=/path/to/env ./scripts/run_app.sh
#
# 默认读取项目根目录的 .env.local（已被 .gitignore 忽略），格式为每行 KEY=VALUE，
# 支持 # 注释、可选 export 前缀以及成对单/双引号。当前 shell 已导出的密钥变量也会一并传入，
# .env.local 中的同名变量优先。
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="${SAYDO_APP:-${ROOT}/dist/SayDo.app}"
ENV_FILE="${SAYDO_ENV_FILE:-${ROOT}/.env.local}"

if [[ ! -d "${APP}" ]]; then
    echo "error: 找不到 ${APP}，请先运行 ./scripts/build_app.sh" >&2
    exit 1
fi

SEEN_NAMES=$'\n'

add_env() {
    local name="$1" value="$2"
    [[ -z "${value}" ]] && return 0
    if [[ "${SEEN_NAMES}" == *$'\n'"${name}"$'\n'* ]]; then
        return 0
    fi
    SEEN_NAMES="${SEEN_NAMES}${name}"$'\n'
    export "${name}=${value}"
}

trim() {
    local value="$1"
    value="${value#"${value%%[![:space:]]*}"}"
    value="${value%"${value##*[![:space:]]}"}"
    printf '%s' "${value}"
}

if [[ -f "${ENV_FILE}" ]]; then
    while IFS= read -r line || [[ -n "${line}" ]]; do
        line="$(trim "${line}")"
        [[ -z "${line}" || "${line}" == \#* ]] && continue
        if [[ "${line}" == export[[:space:]]* ]]; then
            line="$(trim "${line#export}")"
        fi
        [[ "${line}" == *"="* ]] || continue
        name="$(trim "${line%%=*}")"
        value="$(trim "${line#*=}")"
        [[ "${name}" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || continue
        if [[ ${#value} -ge 2 && "${value}" == \"*\" && "${value}" == *\" ]]; then
            value="${value:1:${#value}-2}"
        elif [[ ${#value} -ge 2 && "${value}" == \'*\' && "${value}" == *\' ]]; then
            value="${value:1:${#value}-2}"
        fi
        add_env "${name}" "${value}"
    done < "${ENV_FILE}"
fi

# 当前 shell 已导出的常见密钥变量也传入（.env.local 中已定义的同名变量优先）。
KNOWN_VARS=(
    DEEPSEEK_API_KEY
    SAYDO_XFYUN_APP_ID XFYUN_APP_ID
    SAYDO_XFYUN_API_KEY XFYUN_API_KEY
    SAYDO_XFYUN_API_SECRET XFYUN_API_SECRET
    SAYDO_OPENAI_API_KEY OPENAI_API_KEY
)
for name in "${KNOWN_VARS[@]}"; do
    if [[ -n "${!name:-}" ]]; then
        add_env "${name}" "${!name}"
    fi
done

# 强制只读环境变量：即使某个变量没填，也不会回退去读钥匙串触发密码弹窗。
add_env "SAYDO_USE_ENV_KEYS" "1"

if pgrep -x SayDo >/dev/null 2>&1; then
    echo "==> 退出正在运行的 SayDo"
    pkill -x SayDo || true
    for _ in 1 2 3 4 5 6 7 8 9 10; do
        pgrep -x SayDo >/dev/null 2>&1 || break
        sleep 0.2
    done
fi

EXECUTABLE="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "${APP}/Contents/Info.plist" 2>/dev/null || basename "${APP}" .app)"
BIN="${APP}/Contents/MacOS/${EXECUTABLE}"
if [[ ! -x "${BIN}" ]]; then
    echo "error: 找不到可执行文件 ${BIN}" >&2
    exit 1
fi

echo "==> 以环境变量密钥模式启动 ${APP}（已读取 ${ENV_FILE}，不打印密钥值）"
# 直接执行应用包内二进制以可靠继承当前环境变量（macOS 的 open --env 在部分版本不会传入变量）。
nohup "${BIN}" >/dev/null 2>&1 &
disown || true
