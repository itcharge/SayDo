#!/bin/sh
# 汇总 SayDo 诊断日志中的流式埋点（stream_metrics）。
# 用法：./scripts/stream_metrics.sh [日志文件路径]
# 默认读取 ~/Library/Application Support/SayDo/logs/saydo.log
set -eu

LOG="${1:-$HOME/Library/Application Support/SayDo/logs/saydo.log}"

if [ ! -f "$LOG" ]; then
    echo "找不到日志文件：$LOG" >&2
    echo "先在应用里运行至少一个任务，再执行本脚本；也可以用参数指定日志路径。" >&2
    exit 1
fi

grep ' stream_metrics ' "$LOG" | awk '
function val(line, key,   pat, i, s) {
    pat = key "="
    i = index(line, pat)
    if (i == 0) return ""
    s = substr(line, i + length(pat))
    sub(/[ \r\n].*$/, "", s)
    return s
}
function num(line, key,   v) {
    v = val(line, key)
    return (v == "" || v == "-") ? "" : v + 0
}
function add(which, v) {
    if (v == "") return
    n[which]++
    sum[which] += v
    if (!(which in lo) || v < lo[which]) lo[which] = v
    if (!(which in hi) || v > hi[which]) hi[which] = v
}
BEGIN {
    m = 5
    key[1] = "requestMs";            label[1] = "总请求耗时";          unit[1] = "ms"
    key[2] = "firstActionMs";        label[2] = "首个动作到达";        unit[2] = "ms"
    key[3] = "firstActionToReplyEndMs"; label[3] = "首动作后剩余生成"; unit[3] = "ms"
    key[4] = "lastActionToReplyEndMs";  label[4] = "末动作后剩余生成"; unit[4] = "ms"
    key[5] = "charsAfterFirstAction";   label[5] = "首动作后剩余字符"; unit[5] = "chars"
}
{
    total++
    if (val($0, "streamingEnabled") == "1") streaming++
    if (val($0, "streamingEnabled") == "0") nonStreaming++
    for (i = 1; i <= m; i++) add(key[i], num($0, key[i]))
}
END {
    if (total == 0) {
        print "没有找到 stream_metrics 记录：请先确认模型开启流式能力并运行过任务。"
        exit 0
    }
    printf "规划记录：%d 条（流式 %d / 非流式 %d）\n", total, streaming, nonStreaming
    for (i = 1; i <= m; i++) {
        k = key[i]
        if (n[k] > 0) {
            printf "%-20s n=%-3d min=%7.1f  avg=%7.1f  max=%7.1f  %s\n", label[i], n[k], lo[k], sum[k] / n[k], hi[k], unit[i]
        }
    }
    if (n["firstActionToReplyEndMs"] > 0) {
        printf "\n解读：首个动作解出后，模型平均还继续生成 %.1f ms（占完整请求的平均比例见上表 requestMs）。若该值很小，真正流式执行的延迟收益有限。\n", sum["firstActionToReplyEndMs"] / n["firstActionToReplyEndMs"]
    }
}
'
