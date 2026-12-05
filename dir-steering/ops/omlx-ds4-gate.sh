#!/bin/bash
# omlx 主力守护 v5(2026-12-05):Qwen4-Unc 为现役主力,DS4flash 退二线
# 规则:
#   0. ds4 会话许可 (hold, 由 `llm ds4 start` 或 `launch-ds4.sh --start` 写入): 有效期间规则 1、2 都不执行。
#      有效 = ds4 正在运行, 或 hold 建立 <5 分钟 (给 ds4 启动留窗口)。没有时长上限:
#      v4 的 12 小时上限会在长会话中途强行停掉 ds4, v5 起去掉 —— 许可的作废条件就是 "ds4 不在跑了",
#      ds4 一停 (正常停止 / 崩溃 / 被杀), 下一轮自动作废并恢复主力守护。
#   1. omlx-server 活着但没有模型驻留 → 重新挂 LoRA + 加载 Qwen4
#      (消融强度旋钮 = qwen4-35b-uncensored-lora-attn/adapter_config.json 的 lora_alpha)
#   2. omlx 驻留中若 ds4 被手动拉起 (未经 hold 许可) → 停 ds4 (防 OOM)
#   3. ds4 二线启动方式: `llm ds4 start` 或 `launch-ds4.sh --start` (都经 plist local.ds4flash-main, 自动写 hold)
#
# 驻留判定 (v4 起): 问 omlx 的 /v1/models/status, 不再用进程 RSS。
#   macOS 会压缩/回收驻留页: qwen4 明明在内存里 (33.8GB), omlx-server 的 RSS 却可能读成
#   0~1GB (2026-12-05 实测), 旧版据此误判"空闲"并反复发起重载。接口不可达时按"未知"
#   处理 —— 本轮什么都不做 (宁可少动, 不可误杀)。
# 进程判定 (v5 起): 一律 pgrep -x 按进程名精确匹配。v4 的 pgrep -f 按整条命令行匹配, 任何命令行里
#   带 "ds4-server" 字样的进程 (如 tail -f /tmp/ds4-server.log、一条正在执行的 shell 命令) 都会被
#   当成 "ds4 在跑"; 去掉 12h 上限后这会让门卫被永久压住, 所以两处一起改。
set -o pipefail

LOG=~/.cache/omlx-ds4-gate.log
KEY=$(python3 -c "import json; print(json.load(open('/Users/lumfranks/.omlx/settings.json'))['auth']['api_key'])")
LORA=/Users/lumfranks/dev/claude-safe/vmlx2/models/qwen4-35b-uncensored-lora-attn
PRIMARY=Qwen4-35B-A3B-4bit
OMLX_BASE=http://127.0.0.1:8010
HOLD=/tmp/omlx-ds4-gate.hold

log() { echo "$(date '+%F %T') $*" >> "$LOG"; }

# 退出码: 0 = 有模型驻留/加载中, 1 = 空, 2 = 未知 (接口不可达 / 解析失败)
omlx_occupancy() {
  curl -s --noproxy '*' -m 8 -H "Authorization: Bearer $KEY" "$OMLX_BASE/v1/models/status" 2>/dev/null \
    | /usr/bin/python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
except Exception:
    sys.exit(2)
ms = d.get("models") or []
sys.exit(0 if any(m.get("loaded") or m.get("is_loading") for m in ms) else 1)
'
}

# 进程名精确匹配 (不看命令行参数), 见文件头的 "进程判定"。
ds4_running()  { pgrep -x ds4-server  >/dev/null 2>&1; }
omlx_running() { pgrep -x omlx-server >/dev/null 2>&1; }

while true; do
  if [ -f "$HOLD" ]; then
    hold_new=$(find "$HOLD" -mmin -5 2>/dev/null | wc -l | tr -d ' ')
    if ds4_running || [ "$hold_new" = "1" ]; then
      sleep 60
      continue
    fi
    rm -f "$HOLD"
    log "hold 作废 (ds4 未运行) → 恢复主力守护"
  fi
  if omlx_running; then
    omlx_occupancy
    occ=$?
    if [ "$occ" = "2" ]; then
      sleep 60
      continue
    fi
    if [ "$occ" = "1" ]; then
      curl -s --noproxy '*' -m 30 -X PUT "$OMLX_BASE/admin/api/models/$PRIMARY/settings" \
        -H "Content-Type: application/json" -H "Authorization: Bearer $KEY" -d "{\"lora_adapter\":\"$LORA\"}" >/dev/null 2>&1
      curl -s --noproxy '*' -m 60 -X POST "$OMLX_BASE/v1/models/$PRIMARY/load" \
        -H "Authorization: Bearer $KEY" >/dev/null 2>&1
      log "omlx 空闲 (无模型驻留) → 重挂 LoRA + 加载 Qwen4"
      sleep 180
      continue
    fi
    if ds4_running; then
      log "omlx 驻留 → 停 ds4(防 OOM, 未经 hold 许可)"
      launchctl bootout gui/501/local.ds4flash-main 2>/dev/null
      pkill -x ds4-server 2>/dev/null
    fi
  fi
  sleep 60
done
