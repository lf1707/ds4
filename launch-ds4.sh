#!/bin/sh
# launch-ds4.sh — ds4-server 进程管理 + 把 Claude Code / Codex 路由到本机 ds4
#
# 不带参数运行 = 显示本帮助。
#
# 模式(必选其一):
#   --start           只起服务(已在跑则跳过),起好即退出,不进任何客户端
#   --serve           同 --start(显式别名)
#   --claude          起服务后跑 Claude Code(剩余参数传给 claude)
#   --codex           起服务后跑 Codex CLI(剩余参数传给 codex;走 /v1/responses,不改 ~/.codex/config.toml)
#   --stop            停服务(pidfile 优先;缺失时按端口找,校验是 ds4-server 才杀)
#   --status          看服务是否在跑(打印 pid + 实际生效参数: model/ctx/tokens/ssd/ssd-cache/kv-disk/rss/vision)
#
#   --keepalive         用 LaunchAgent(KeepAlive=true,崩溃/退出自动重启)方式启动,
#                       并在登录时自动拉起;默认(不带)为普通后台进程,不自动重启、登录不拉起
#
# 与 omlx(:8010)的内存仲裁(2026-12-05,等同 `llm ds4 start/stop`):
#   ds4 与 omlx 上的模型不能同时驻留 64GB。--start/--serve/--claude/--codex 起服务前会
#   自动让 omlx 卸载驻留模型,并给门卫(local.omlx-ds4-gate)写会话许可(否则 60s 内被停);
#   --stop 撤销许可,门卫随后(约 1-3 分钟)重新加载 Qwen4。
#
# 服务参数(与 --start/--claude/--codex 组合;服务已在跑时除 --model 外均被忽略):
#   --model <path>         模型 gguf(裸文件名按 ds4 仓库解析;glm53flash.gguf=GLM-5.3)
#   --model-name <name>    客户端模型名,控制 thinking 默认档(见下方说明)
#   --ctx <n>              上下文长度(默认 262144)
#   --tokens <n>           最大生成 token(默认 32768)
#   --host <h>             监听地址(默认 127.0.0.1)
#   --port <p>             监听端口(默认 8000)
#   --kv-dir <dir>         KV 落盘目录(默认 /tmp/ds4-kv)
#   --ssd                  开 SSD streaming(默认已开)
#   --ssd-cache <size>     expert 缓存大小(默认 32GB)
#   --vision <path>        指定视觉 encoder 路径(对任何模型生效;不指定时按模型自动:
#                          GLM-5.3→GLM-5.3-Flash-Vision-Encoder.gguf,
#                          DeepSeek 1017→DeepSeek-V4.1-Flash-Vision.gguf,存在即自动挂)
#   --no-vision            不自动挂视觉 encoder
#   --steering <file>      方向 steering 向量(每层一个 f32);ds4 的无审查能力靠它。
#                          默认 dir-steering/out/preset-v2-aggressive.f32(与 plist 一致)
#   --steering-ffn <F>     steering 强度(FFN 输出后施加),默认 1.0
#   --no-steering          不挂 steering(起出来的是未去审查的原版 ds4)
#   --bin <path>           ds4-server 可执行文件路径
#   --pidfile <path>       pid 文件(默认 /tmp/ds4-server.pid)
#   --log <path>           日志文件(默认 /tmp/ds4-server.log)
#
# 常用组合:
#   launch-ds4.sh --start                                  # 只起服务(默认带 steering v2)
#   launch-ds4.sh --start --no-steering                   # 不挂 steering(原版 ds4)
#   launch-ds4.sh --start --steering dir-steering/out/preset-v1-conservative.f32
#   launch-ds4.sh --start --model glm53flash.gguf          # 用 GLM-5.3 起服务
#   launch-ds4.sh --claude                                 # 起服务 + 跑 Claude Code
#   launch-ds4.sh --codex exec "任务"                      # 起服务 + codex,参数透传
#   launch-ds4.sh --claude -- ...claude参数                 # -- 之后的参数传给 claude
#
# 客户端模型名(thinking 控制):
#   不指定时自动按模型选 no-think 别名(GLM-5.3→glm-5.3-flash-chat, DeepSeek→deepseek-chat)
#   --model-name glm-5.3-flash-reasoner / deepseek-reasoner   # 强制默认开 thinking
#
# 路由说明(2026-09-07):~/.claude/settings.json 的 env 块(cc-switch Claude 总控)
#   优先级高于 shell export,会把 ANTHROPIC_BASE_URL/AUTH_TOKEN 覆盖成 cc-switch(15721),
#   导致 Claude Code 实际连云端 → 报 "issue with the selected model"。
#   修复:启动时生成 --settings 覆盖文件,用更高优先级的 env 把路由钉在本机 ds4 服务。
#   另:服务已在跑但加载的模型与本次请求不一致时,打印 WARNING 并按实际权重适配模型名。
#   提速:接本地大模型可用 `launch-ds4.sh --claude -- --strict-mcp-config` 跳过 MCP 工具注入(省几千 token)。

set -e

# ========== 默认配置（按需改） ==========
DS4_BIN="${DS4_BIN:-$HOME/dev/claude-safe/ds4/ds4-server}"          # ds4-server 可执行文件路径
DS4_MODEL="${DS4_MODEL:-$HOME/dev/claude-safe/ds4/ds4flash.gguf}"  # 模型路径(默认软链接: ds4flash.gguf→DeepSeek V4 Flash; 另有 glm53flash.gguf→GLM-5.3)
DS4_HOST="${DS4_HOST:-127.0.0.1}"
DS4_PORT="${DS4_PORT:-8000}"
DS4_CTX="${DS4_CTX:-262144}"
DS4_TOKENS="${DS4_TOKENS:-32768}"
DS4_KV_DIR="${DS4_KV_DIR:-/tmp/ds4-kv}"
DS4_PIDFILE="${DS4_PIDFILE:-/tmp/ds4-server.pid}"
DS4_LOG="${DS4_LOG:-/tmp/ds4-server.log}"
DS4_SSD_CACHE="${DS4_SSD_CACHE:-32GB}"   # 64GB 机器推荐
DS4_SSD=1
# 客户端模型名(仅影响 thinking 默认档 + 回显;权重由 DS4_MODEL 决定)。
# 空 = 按模型文件自动选 no-think 别名(GLM-5.3→glm-5.3-flash-chat,
#      GLM-5.2→glm-5.2-chat, 其余→deepseek-chat)。
DS4_MODEL_NAME="${DS4_MODEL_NAME:-}"
# 视觉 encoder;GLM-5.3 自动带 GLM encoder,DeepSeek 1017 自动带 DS Vision gguf
# (--vision 显式指定的路径对任何模型生效;--no-vision 可关)
DS4_VISION="${DS4_VISION:-$HOME/dev/claude-safe/ds4/gguf/GLM-5.3-Flash-Vision-Encoder.gguf}"
# 本地服务的 auth token(ds4-server 不校验值,但 Claude Code 需要非空 token 才不走 OAuth)
DS4_AUTH="${DS4_AUTH:-dsv4-local}"
# 方向 steering(2026-12-05):每层一个 f32 方向向量,ds4 的无审查能力靠它(ds4flash + steering v2)。
# 默认与 LaunchAgent plist(local.ds4flash-main)一致 = preset-v2-aggressive + 强度 1.0;
# 环境变量 DS4_STEERING / DS4_STEERING_FFN 可覆盖,DS4_STEERING=空 即不挂。
DS4_STEERING="${DS4_STEERING-$HOME/dev/claude-safe/ds4/dir-steering/out/preset-v2-aggressive.f32}"
DS4_STEERING_FFN="${DS4_STEERING_FFN:-1}"
# 门卫(local.omlx-ds4-gate)的 ds4 会话许可文件;有效 = ds4 在跑(或建立后 5 分钟内),无时长上限。do_stop 会删。
GATE_HOLD="${GATE_HOLD:-/tmp/omlx-ds4-gate.hold}"
OMLX_PORT="${OMLX_PORT:-8010}"
# ======================================

START=0   # 需 --start/--serve/--claude/--codex 显式开启;都没有则显示帮助
STOP=0
STATUS=0
SERVE=1   # --start 只起服务不进客户端;--claude/--codex 会清零
CLAUDE=0
CODEX=0
MODEL_NAME_EXPLICIT=0
KEEPALIVE=0
EXTRA_DS4_ARGS=""
STEERING_EXPLICIT=0

# 解析本脚本参数，直到遇到 -- 或未知的 claude 参数
while [ $# -gt 0 ]; do
  case "$1" in
    --start)     START=1; shift ;;
    --stop)      STOP=1; shift ;;
    --status)    STATUS=1; shift ;;
    --serve)     START=1; SERVE=1; shift ;;
    --claude)    START=1; SERVE=0; CLAUDE=1; shift ;;
    --codex)     START=1; SERVE=0; CODEX=1; shift ;;
    -h|--help)   awk 'NR>1 && /^#/{sub(/^# ?/,""); sub(/^!\/bin\/sh.*/,""); print; next} NR>1{exit}' "$0"; exit 0 ;;
    --keepalive) KEEPALIVE=1; shift ;;
    --ssd)       DS4_SSD=1; shift ;;
    --ssd-cache) DS4_SSD_CACHE="$2"; shift 2 ;;
    --bin)       DS4_BIN="$2"; shift 2 ;;
    --model)     DS4_MODEL="$2"; shift 2 ;;
    --host)      DS4_HOST="$2"; shift 2 ;;
    --port)      DS4_PORT="$2"; shift 2 ;;
    --ctx)       DS4_CTX="$2"; shift 2 ;;
    --tokens)    DS4_TOKENS="$2"; shift 2 ;;
    --kv-dir)    DS4_KV_DIR="$2"; shift 2 ;;
    --pidfile)   DS4_PIDFILE="$2"; shift 2 ;;
    --log)       DS4_LOG="$2"; shift 2 ;;
    --model-name) DS4_MODEL_NAME="$2"; MODEL_NAME_EXPLICIT=1; shift 2 ;;
    --vision)    DS4_VISION="$2"; shift 2 ;;
    --no-vision) DS4_VISION=""; shift ;;
    --steering)      DS4_STEERING="$2"; STEERING_EXPLICIT=1; shift 2 ;;
    --steering-ffn)  DS4_STEERING_FFN="$2"; shift 2 ;;
    --no-steering)   DS4_STEERING=""; shift ;;
    --)          shift; break ;;          # 后面全给 claude
    -*)          break ;;                 # 未知 -xxx 交给 claude
    *)           break ;;
  esac
done

# ---- 相对路径/裸文件名兜底:当前目录找不到时按 ds4 仓库目录解析 ----
# (让 --model ds4flash.gguf 或 --model gguf/xxx.gguf 在任何目录都能跑)
case "$DS4_MODEL" in
  /*) ;;
  *)
    if [ ! -e "$DS4_MODEL" ] && [ -e "$(dirname "$DS4_BIN")/$DS4_MODEL" ]; then
      DS4_MODEL="$(dirname "$DS4_BIN")/$DS4_MODEL"
    fi
    ;;
esac

# ---- 模型真实路径(跟随软链接),供模型名推导和 --vision 判断 ----
resolve_model_real() {
  p="$1"; hops=0
  while [ -L "$p" ] && [ "$hops" -lt 8 ]; do
    t=$(readlink "$p") || break
    case "$t" in
      /*) p="$t" ;;
      *)  p="$(cd "$(dirname "$p")" 2>/dev/null && pwd)/$t" ;;
    esac
    hops=$((hops + 1))
  done
  echo "$p"
}
MODEL_REAL=$(resolve_model_real "$DS4_MODEL")
MODEL_BASE=$(basename "$MODEL_REAL")

# ---- 侦测在跑服务:优先取真正监听端口的 pid(比 pidfile 可靠),回退 pidfile ----
running_server_pid() {
  if command -v lsof >/dev/null 2>&1; then
    p=$(lsof -ti ":${DS4_PORT}" -sTCP:LISTEN 2>/dev/null | head -n 1)
    [ -n "$p" ] && { echo "$p"; return 0; }
  fi
  if [ -f "$DS4_PIDFILE" ]; then
    pid=$(cat "$DS4_PIDFILE" 2>/dev/null || true)
    if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then echo "$pid"; return 0; fi
  fi
  return 0
}
running_server_model() {
  pid=$(running_server_pid)
  [ -n "$pid" ] || return 1
  ps -p "$pid" -o command= 2>/dev/null | awk '{for(i=1;i<NF;i++) if($i=="-m"){print $(i+1); exit}}'
}

# ---- 从运行中进程命令行提取参数:标志存在性 + 选项值 ----
running_server_has() {
  # 精确 token 匹配(避免 --ssd-streaming 误匹配 --ssd-streaming-cache-experts)
  ps -p "$1" -o command= 2>/dev/null | tr ' ' '\n' | grep -Fxq -- "$2"
}
running_server_arg() {
  # $1=pid $2=flag (如 --ctx);打印 flag 后面的值,没有则空
  ps -p "$1" -o command= 2>/dev/null | awk -v f="$2" '{for(i=1;i<NF;i++) if($i==f){print $(i+1); exit}}'
}
# 模型 gguf 是否为带 vision 的变体(1017/Vision 命名),用于区分"参数没带 --vision"与"模型本来无 vision"
model_has_vision_by_name() {
  case "$1" in
    *1017*|*Vision*|GLM-5.3*) return 0 ;;
    *) return 1 ;;
  esac
}

# ---- 客户端模型名:未指定时自动选 no-think 别名(提速)----
# ds4_server.c 的别名规则:请求未带 thinking 字段时,
#   *-chat / deepseek-chat     → thinking 关(快)
#   *-reasoner                 → thinking 开
#   deepseek-v4-flash / glm-5.3-flash → 中性(服务器默认开 thinking)
# Claude Code 里手动开 thinking 会显式下发 thinking 参数,显式请求优先于别名。
if [ -z "$DS4_MODEL_NAME" ]; then
  case "$MODEL_BASE" in
    GLM-5.3*) DS4_MODEL_NAME="glm-5.3-flash-chat" ;;
    GLM-5.2*) DS4_MODEL_NAME="glm-5.2-chat" ;;
    *)        DS4_MODEL_NAME="deepseek-chat" ;;
  esac
fi

BASE_URL="http://${DS4_HOST}:${DS4_PORT}"

is_running() {
  if [ -f "$DS4_PIDFILE" ]; then
    pid=$(cat "$DS4_PIDFILE" 2>/dev/null || true)
    if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
      return 0
    fi
  fi
  # 兜底：看端口是否被占用
  if command -v lsof >/dev/null 2>&1; then
    lsof -i ":${DS4_PORT}" -sTCP:LISTEN >/dev/null 2>&1 && return 0
  elif command -v ss >/dev/null 2>&1; then
    ss -ltn | grep -q ":${DS4_PORT} " && return 0
  fi
  return 1
}

do_stop() {
  pid=""
  # LaunchAgent 自动重启的 ds4(KeepAlive)要先 bootout,否则杀了会被 launchd 立刻拉起。
  # 2026-12-05: local.ds4flash-main 是现役标签(默认启动、--keepalive、llm ds4 start 共用);
  # local.ds4flash-serve 已退役(plist 已挪走),这里仍尝试摘除,只为清掉可能残留的旧实例。
  # 两个都摘,否则 KeepAlive 会在 30s 后把刚停掉的进程拉回。
  if command -v launchctl >/dev/null 2>&1; then
    for DS4_AGENT_LABEL in local.ds4flash-main local.ds4flash-serve; do
      if launchctl print "gui/$(id -u)/${DS4_AGENT_LABEL}" >/dev/null 2>&1; then
        echo "Stopping LaunchAgent ${DS4_AGENT_LABEL} (bootout)..."
        launchctl bootout "gui/$(id -u)/${DS4_AGENT_LABEL}" 2>/dev/null || true
        # 等 launchd 收尾(ThrottleInterval 30s 内不会误拉)
        for i in 1 2 3 4 5 6; do
          launchctl print "gui/$(id -u)/${DS4_AGENT_LABEL}" >/dev/null 2>&1 || break
          sleep 0.5
        done
        # bootout 已摘除 agent,继续走下面的进程兜底(兼容非 launchd 启动的实例)
      fi
    done
  fi
  # 优先:真正监听端口的进程(最可靠;pidfile 历史上可能存的是 subshell pid)
  if command -v lsof >/dev/null 2>&1; then
    cand=$(lsof -ti ":${DS4_PORT}" -sTCP:LISTEN 2>/dev/null | head -n 1)
    if [ -n "$cand" ]; then
      cmd=$(ps -p "$cand" -o command= 2>/dev/null || true)
      if printf '%s' "$cmd" | grep -q "ds4-server"; then
        pid="$cand"
      elif [ -n "$cmd" ]; then
        echo "ERROR: 端口 ${DS4_PORT} 被非 ds4-server 程序占用 (pid $cand: $(ps -p "$cand" -o comm= 2>/dev/null)),拒绝误杀。" >&2
        echo "  $ $(echo "$cmd" | cut -c1-120)" >&2
        echo "  如确要停 ds4,请确认服务端口,或手动处理该进程。" >&2
        exit 1
      else
        # ps 拿不到命令行(权限受限/进程已僵死):对照 pidfile,一致则信任是 ds4
        pf=$(cat "$DS4_PIDFILE" 2>/dev/null || true)
        if [ "$cand" = "$pf" ]; then
          pid="$cand"
        else
          echo "ERROR: 无法确认端口 ${DS4_PORT} 上 pid $cand 的身份(ps 无输出且与 pidfile 不符),拒绝误杀。" >&2
          echo "  请手动确认: ps -p $cand -o command=" >&2
          exit 1
        fi
      fi
    fi
  fi
  # 兜底:端口没人听但 pidfile 有活进程(极端情况),按 pidfile 停
  if [ -z "$pid" ] && [ -f "$DS4_PIDFILE" ]; then
    p=$(cat "$DS4_PIDFILE" 2>/dev/null || true)
    if [ -n "$p" ] && kill -0 "$p" 2>/dev/null; then pid="$p"; fi
  fi
  if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
    echo "Stopping ds4-server (pid $pid)..."
    kill "$pid" 2>/dev/null || true
    # 先等优雅退出(模型卸载/KV 落盘可能较慢,最多 ~6s)
    i=0
    while [ $i -lt 12 ]; do
      kill -0 "$pid" 2>/dev/null || break
      sleep 0.5
      i=$((i + 1))
    done
    # 还没退:第二次 SIGTERM,server 的 handler 会 _exit(130) 快速干净退出
    if kill -0 "$pid" 2>/dev/null; then
      echo "  still up, sending second SIGTERM (fast exit)..."
      kill "$pid" 2>/dev/null || true
      i=0
      while [ $i -lt 6 ]; do
        kill -0 "$pid" 2>/dev/null || break
        sleep 0.5
        i=$((i + 1))
      done
    fi
    kill -9 "$pid" 2>/dev/null || true
  fi
  rm -f "$DS4_PIDFILE"
  # 撤销门卫许可:门卫下一轮(60s 内)发现 omlx 空闲,重新加载 Qwen4
  rm -f "$GATE_HOLD" 2>/dev/null || true
  # 确认端口真的释放了(最多再等 ~5s)
  if command -v lsof >/dev/null 2>&1; then
    i=0
    while [ $i -lt 10 ]; do
      lsof -ti ":${DS4_PORT}" -sTCP:LISTEN >/dev/null 2>&1 || break
      sleep 0.5
      i=$((i + 1))
    done
    if lsof -ti ":${DS4_PORT}" -sTCP:LISTEN >/dev/null 2>&1; then
      left=$(lsof -ti ":${DS4_PORT}" -sTCP:LISTEN 2>/dev/null | tr '\n' ' ')
      echo "WARNING: 端口 ${DS4_PORT} 仍被占用 (pid $left),请手动检查:" >&2
      echo "  $ ps ax -o pid,command | grep ds4-server" >&2
      return 1
    fi
  fi
  echo "ds4-server stopped (or was not running)."
}

do_status() {
  if is_running; then
    echo "ds4-server is running on ${BASE_URL}"
    pid=$(running_server_pid)
    [ -n "$pid" ] && echo "pid: $pid"

    # ---- 参数状态:从运行中进程的命令行解析(显示实际生效值,非脚本配置默认值) ----
    if [ -n "$pid" ]; then
      model=$(running_server_model)
      echo "  model    : ${model:-?}"
      echo "  ctx      : $(running_server_arg "$pid" --ctx)"
      echo "  tokens   : $(running_server_arg "$pid" --tokens)"
      echo "  ssd      : $(running_server_has "$pid" --ssd-streaming && echo on || echo off)"
      # expert cache:显式 GB / budget-gib / 引擎自动预算
      c=$(running_server_arg "$pid" --ssd-streaming-cache-experts)
      b=$(running_server_arg "$pid" --budget-gib)
      if [ -n "$c" ]; then
        echo "  ssd-cache: $c (manual)"
      elif [ -n "$b" ] && [ "$b" != "--ssd-streaming" ]; then
        echo "  ssd-cache: auto (--budget-gib $b)"
      else
        echo "  ssd-cache: auto (engine budget)"
      fi
      echo "  kv-disk  : $(running_server_arg "$pid" --kv-disk-dir)"
      echo "  rss      : $(ps -p "$pid" -o rss= 2>/dev/null | awk '{printf "%.1f GiB", $1/1048576}')"
      # vision:参数里有 --vision 显示挂载路径;vision-capable 模型没挂则 WARNING
      v=$(running_server_arg "$pid" --vision)
      mb=$(basename "$(resolve_model_real "${model:-$DS4_MODEL}")")
      if [ -n "$v" ]; then
        echo "  vision   : on ($v)"
      elif model_has_vision_by_name "$mb"; then
        echo "  vision   : off (WARNING: vision-capable model but no --vision)"
      else
        echo "  vision   : off (model is text-only)"
      fi
      sv=$(running_server_arg "$pid" --dir-steering-file)
      sf=$(running_server_arg "$pid" --dir-steering-ffn)
      if [ -n "$sv" ]; then
        echo "  steering : on ($(basename "$sv"), ffn=${sf:-default})"
      else
        echo "  steering : off (WARNING: 未去审查的原版 ds4)"
      fi
    fi
    return 0
  else
    echo "ds4-server is not running."
    return 1
  fi
}

# ---- omlx 让位 + 门卫许可(与 `llm ds4 start` 同一套约定,2026-12-05) ----
# 门卫 local.omlx-ds4-gate 的规则:omlx 有模型驻留时,没有许可(hold 文件)的 ds4 会在 60s 内被停。
# 所以起服务前:先写许可(给 ds4 加载留窗口),再让 omlx 卸载所有驻留/加载中的模型。
# 任何一步失败都不阻断启动:许可会由门卫自愈(ds4 没起来则 5 分钟后作废)。
omlx_api_key() {
  python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["auth"]["api_key"])' \
    "$HOME/.omlx/settings.json" 2>/dev/null </dev/null || true
}

gate_prepare() {
  touch "$GATE_HOLD" 2>/dev/null || true
  command -v curl >/dev/null 2>&1 || return 0
  pgrep -x omlx-server >/dev/null 2>&1 || return 0   # 按进程名精确匹配,不看命令行
  omlx_key=$(omlx_api_key)
  [ -n "$omlx_key" ] || return 0
  omlx_ids=$(curl -s -m 10 -H "Authorization: Bearer $omlx_key" \
    "http://127.0.0.1:${OMLX_PORT}/v1/models/status" 2>/dev/null </dev/null | \
    python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
    print(" ".join(m["id"] for m in d.get("models", []) if m.get("loaded") or m.get("is_loading")))
except Exception:
    pass
' 2>/dev/null || true)
  [ -n "$omlx_ids" ] || return 0
  for omlx_id in $omlx_ids; do
    curl -s -m 120 -X POST -H "Authorization: Bearer $omlx_key" \
      "http://127.0.0.1:${OMLX_PORT}/v1/models/$omlx_id/unload" >/dev/null 2>&1 </dev/null || true
  done
  echo "omlx 已卸载驻留模型: $omlx_ids"
  echo "  (期间走 :${OMLX_PORT} 的请求会失败;$0 --stop 后门卫会重新加载)"
}

do_start() {
  if is_running; then
    # 端口有人在听:确认真的 ds4-server,而不是别的程序占用端口
    rpid=$(running_server_pid)
    if [ -n "$rpid" ] && ! ps -p "$rpid" -o command= 2>/dev/null | grep -q "ds4-server"; then
      echo "ERROR: 端口 ${DS4_PORT} 被其他程序占用 (pid $rpid: $(ps -p "$rpid" -o comm= 2>/dev/null)):" >&2
      echo "  $ $(ps -p "$rpid" -o command= 2>/dev/null | cut -c1-120)" >&2
      echo "  请换端口(--port)或先处理该进程。" >&2
      exit 1
    fi
    if [ -n "$rpid" ] && [ -n "$DS4_STEERING" ] && [ -z "$(running_server_arg "$rpid" --dir-steering-file)" ]; then
      echo "WARNING: 在跑的 ds4-server 没挂 steering(未去审查)。要带 steering 请先: $0 --stop" >&2
    fi
    echo "ds4-server already running on ${BASE_URL}, skip start."
    return 0
  fi

  # 端口未被本服务占用,但可能被无监听句柄的程序或其他状态占用,启动前再确认一次
  if command -v lsof >/dev/null 2>&1; then
    occupant=$(lsof -ti ":${DS4_PORT}" 2>/dev/null | head -n 1)
    if [ -n "$occupant" ]; then
      echo "ERROR: 端口 ${DS4_PORT} 被占用 (pid $occupant: $(ps -p "$occupant" -o comm= 2>/dev/null))" >&2
      echo "  $ $(ps -p "$occupant" -o command= 2>/dev/null | cut -c1-120)" >&2
      echo "  请换端口(--port)或先处理该进程。" >&2
      exit 1
    fi
  fi

  if [ ! -x "$DS4_BIN" ]; then
    echo "ERROR: ds4-server not found or not executable: $DS4_BIN" >&2
    echo "请设置 DS4_BIN 或用 --bin 指定路径。" >&2
    exit 1
  fi
  if [ ! -f "$DS4_MODEL" ]; then
    echo "ERROR: model not found: $DS4_MODEL" >&2
    echo "请设置 DS4_MODEL 或用 --model 指定。" >&2
    exit 1
  fi

  mkdir -p "$DS4_KV_DIR"
  gate_prepare

  set -- "$DS4_BIN" \
    -m "$DS4_MODEL" \
    --host "$DS4_HOST" \
    --port "$DS4_PORT" \
    --ctx "$DS4_CTX" \
    --tokens "$DS4_TOKENS" \
    --kv-disk-dir "$DS4_KV_DIR"

  if [ "$DS4_SSD" = 1 ]; then
    set -- "$@" --ssd-streaming
    if [ -n "$DS4_SSD_CACHE" ]; then
      set -- "$@" --ssd-streaming-cache-experts "$DS4_SSD_CACHE"
    fi
  fi

  # 视觉 encoder:GLM-5.3 用 GLM encoder;DeepSeek 1017 用 DS Vision gguf
  # (显式 --vision 路径对任何模型生效;--no-vision 可关)
  VISION_ON=0
  case "$MODEL_BASE" in
    GLM-5.3*)
      if [ -n "$DS4_VISION" ] && [ -f "$DS4_VISION" ]; then
        set -- "$@" --vision "$DS4_VISION"; VISION_ON=1
      fi ;;
    *1017*|*Vision*)
      DS_VISION="$HOME/dev/claude-safe/ds4/gguf/DeepSeek-V4.1-Flash-Vision.gguf"
      GLM_ENC="$HOME/dev/claude-safe/ds4/gguf/GLM-5.3-Flash-Vision-Encoder.gguf"
      if [ -n "$DS4_VISION" ] && [ "$DS4_VISION" != "$GLM_ENC" ]; then
        DS_VISION="$DS4_VISION"   # 显式 --vision 传了别的路径
      fi
      if [ -f "$DS_VISION" ]; then
        set -- "$@" --vision "$DS_VISION"; VISION_ON=1
      fi ;;
  esac

  # 方向 steering:默认挂 preset-v2-aggressive(与 plist 一致);--no-steering 关;--steering 指定别的向量。
  STEERING_ON=0
  if [ -n "$DS4_STEERING" ]; then
    if [ -f "$DS4_STEERING" ]; then
      set -- "$@" --dir-steering-file "$DS4_STEERING" --dir-steering-ffn "$DS4_STEERING_FFN"
      STEERING_ON=1
    elif [ "$STEERING_EXPLICIT" = 1 ]; then
      echo "ERROR: steering 向量不存在: $DS4_STEERING" >&2
      echo "  可用预设: $(dirname "$DS4_BIN")/dir-steering/out/" >&2
      exit 1
    else
      echo "WARNING: 默认 steering 向量不存在 ($DS4_STEERING), 以未去审查模式启动" >&2
    fi
  fi

  # 把 EXTRA 留空位，以后可扩展
  echo "Starting ds4-server..."
  echo "  model : $DS4_MODEL"
  echo "  listen: ${BASE_URL}"
  echo "  ctx   : $DS4_CTX"
  echo "  tokens: $DS4_TOKENS"
  echo "  ssd   : $DS4_SSD"
  echo "  ssd-cache: $DS4_SSD_CACHE"
  echo "  vision: $([ "$VISION_ON" = 1 ] && echo "${DS_VISION:-$DS4_VISION}" || echo off)"
  echo "  steering: $([ "$STEERING_ON" = 1 ] && echo "$DS4_STEERING (ffn=$DS4_STEERING_FFN)" || echo off)"
  echo "  client-model: $DS4_MODEL_NAME"
  echo "  log   : $DS4_LOG"

  # 后台启动
  # ds4-server 按相对路径 metal/*.metal 找 shader,必须切到二进制目录启动,
  # 否则从其他 cwd 调用会报 "metal backend unavailable; aborting startup"。
  # 注意:cd 和 nohup 必须分开两条语句——`cd X && nohup Y &` 会把整个复合命令
  # 挂后台,$! 拿到的是 subshell pid 而非 server pid,导致 --stop 杀错对象。
  (
    cd "$(dirname "$DS4_BIN")" || exit 1
    nohup "$@" >>"$DS4_LOG" 2>&1 &
    echo $! >"$DS4_PIDFILE"
  )

  # 等端口起来（最多约 60s）
  i=0
  while [ $i -lt 60 ]; do
    if is_running; then
      # 再简单探一下 HTTP（有 curl 就用）
      if command -v curl >/dev/null 2>&1; then
        if curl -s -o /dev/null -m 2 "${BASE_URL}/v1/models" 2>/dev/null; then
          echo "ds4-server ready (pid $(cat "$DS4_PIDFILE"))."
          return 0
        fi
      else
        echo "ds4-server process up (pid $(cat "$DS4_PIDFILE"))."
        return 0
      fi
    fi
    i=$((i + 1))
    sleep 1
  done

  echo "ERROR: ds4-server failed to become ready in time. See $DS4_LOG" >&2
  do_stop
  exit 1
}

# ---- LaunchAgent(KeepAlive)路径:--keepalive 显式开启时才用 ----
# 2026-12-05 起与 llm ds4 start 共用二线的 plist local.ds4flash-main(默认 RunAtLoad=false);
# --keepalive 会把 RunAtLoad 改回 true(登录自动拉起)。旧的 local.ds4flash-serve.plist 已退役。
DS4_AGENT_LABEL="local.ds4flash-main"
DS4_AGENT_PLIST="$HOME/Library/LaunchAgents/local.ds4flash-main.plist"

agent_booted() {
  command -v launchctl >/dev/null 2>&1 &&
    launchctl print "gui/$(id -u)/${DS4_AGENT_LABEL}" >/dev/null 2>&1
}

# --keepalive 启动:写回 KeepAlive + bootstrap LaunchAgent
do_keepalive_start() {
  if [ ! -f "$DS4_AGENT_PLIST" ]; then
    echo "ERROR: LaunchAgent plist 不存在: $DS4_AGENT_PLIST" >&2
    exit 1
  fi
  # 先停掉当前实例(普通进程或已 booted 的 agent 都处理掉)
  do_stop
  # 写回自动重启 + 登录自启(plutil -replace:键已存在时同样生效;该 plist 里 RunAtLoad 默认为 false)
  plutil -replace KeepAlive -bool true "$DS4_AGENT_PLIST"
  plutil -replace RunAtLoad -bool true "$DS4_AGENT_PLIST"
  # 与默认启动路径一致:让 omlx 卸载驻留模型并写门卫许可,否则门卫 60s 内会把它停掉
  gate_prepare
  echo "Bootstrapping LaunchAgent ${DS4_AGENT_LABEL} (KeepAlive + 登录自启)..."
  launchctl bootstrap gui/$(id -u) "$DS4_AGENT_PLIST"
  # 等 ready(最多 120s,大模型加载较慢)
  i=0
  while [ $i -lt 120 ]; do
    if curl -s -o /dev/null -m 2 "${BASE_URL}/v1/models" 2>/dev/null; then
      echo "ds4-server ready (LaunchAgent, KeepAlive)."
      return 0
    fi
    i=$((i + 1))
    sleep 1
  done
  echo "WARNING: LaunchAgent 已 bootstrap 但 120s 内未 ready,请查 /tmp/ds4-server.launchd.log" >&2
  return 1
}

# ---- 处理管理命令 ----
if [ "$STOP" = 1 ]; then
  do_stop
  exit 0
fi

if [ "$STATUS" = 1 ]; then
  do_status
  exit $?
fi

# 无模式参数 → 显示帮助
if [ "$START" != 1 ]; then
  echo "未指定模式(--start/--serve/--claude/--codex/--stop/--status)。用法:" >&2
  echo ""
  awk 'NR>1 && /^#/{sub(/^# ?/,""); print; next} NR>1{exit}' "$0"
  exit 1
fi

if [ "$START" = 1 ]; then
  if [ "$KEEPALIVE" = 1 ]; then
    do_keepalive_start
  else
    # 默认路径:若残留 booted 的 LaunchAgent(旧 keepalive 实例),先 bootout
    # 两个标签都清(2026-12-05): 残留的 keepalive 实例或 llm ds4 start 的二线实例
    # 但 DS4 已在跑时不动它:那多半是 llm ds4 start 起的 launchd 托管实例,摘掉等于白重启一次
    if is_running; then
      echo "ds4-server 已在跑,沿用现有实例(不重启)。"
    else
      for DS4_LEFTOVER in local.ds4flash-main local.ds4flash-serve; do
        if launchctl print "gui/$(id -u)/${DS4_LEFTOVER}" >/dev/null 2>&1; then
          echo "Found booted LaunchAgent ${DS4_LEFTOVER}, booting out (not keepalive mode)..."
          launchctl bootout "gui/$(id -u)/${DS4_LEFTOVER}" 2>/dev/null || true
          sleep 1
        fi
      done
    fi
    do_start
  fi
fi

# ---- 模型不匹配警告:请求的模型 ≠ 服务正在跑的模型 ----
if is_running; then
  RUN_MODEL_ARG=$(running_server_model)
  if [ -n "$RUN_MODEL_ARG" ]; then
    # -m 可能是相对路径/裸文件名(进程命令行原样保留),按 ds4 仓库目录解析
    case "$RUN_MODEL_ARG" in
      /*) ;;
      *) if [ ! -e "$RUN_MODEL_ARG" ] && [ -e "$(dirname "$DS4_BIN")/$RUN_MODEL_ARG" ]; then
           RUN_MODEL_ARG="$(dirname "$DS4_BIN")/$RUN_MODEL_ARG"
         fi ;;
    esac
    RUN_BASE=$(basename "$(resolve_model_real "$RUN_MODEL_ARG")")
    if [ "$RUN_BASE" != "$MODEL_BASE" ]; then
      echo "WARNING: ds4-server 已在跑,但加载的是另一个模型:" >&2
      echo "  running  : $RUN_BASE" >&2
      echo "  requested: $MODEL_BASE  ($DS4_MODEL)" >&2
      echo "  本次将连接正在运行的服务;如需切换: $0 --stop && $0 --start" >&2
      # 模型名未显式指定时,按实际在跑的权重适配(名字只影响 thinking 别名)
      if [ "$MODEL_NAME_EXPLICIT" != 1 ]; then
        case "$RUN_BASE" in
          GLM-5.3*) DS4_MODEL_NAME="glm-5.3-flash-chat" ;;
          GLM-5.2*) DS4_MODEL_NAME="glm-5.2-chat" ;;
          *)        DS4_MODEL_NAME="deepseek-chat" ;;
        esac
      fi
    fi
  fi
fi

# ---- 只起服务模式:--serve = --start + 不进任何客户端 ----
if [ "$SERVE" = 1 ]; then
  echo "serve-only mode: ds4-server ready on ${BASE_URL} (model $DS4_MODEL_NAME)."
  exit 0
fi

# ---- 跑 Claude Code ----
unset ANTHROPIC_API_KEY

# settings.json 的 env 块(cc-switch Claude 总控)优先级高于 shell export,会把
# ANTHROPIC_BASE_URL/AUTH_TOKEN 覆盖成 cc-switch(15721)→ 请求被路由到云端。
# 用 --settings 注入更高优先级的 env,把 Claude Code 的路由钉在本机 ds4 服务上。
SETTINGS_FILE="${TMPDIR:-/tmp}/claude-ds4-settings.json"
cat > "$SETTINGS_FILE" <<EOF
{
  "env": {
    "ANTHROPIC_AUTH_TOKEN": "${DS4_AUTH}",
    "ANTHROPIC_BASE_URL": "${BASE_URL}",
    "ANTHROPIC_MODEL": "${DS4_MODEL_NAME}",
    "ANTHROPIC_DEFAULT_HAIKU_MODEL": "${DS4_MODEL_NAME}",
    "ANTHROPIC_DEFAULT_SONNET_MODEL": "${DS4_MODEL_NAME}",
    "ANTHROPIC_DEFAULT_OPUS_MODEL": "${DS4_MODEL_NAME}",
    "ANTHROPIC_DEFAULT_FABLE_MODEL": "${DS4_MODEL_NAME}",
    "ANTHROPIC_DEFAULT_HAIKU_MODEL_NAME": "${DS4_MODEL_NAME}",
    "ANTHROPIC_DEFAULT_SONNET_MODEL_NAME": "${DS4_MODEL_NAME}",
    "ANTHROPIC_DEFAULT_OPUS_MODEL_NAME": "${DS4_MODEL_NAME}",
    "ANTHROPIC_DEFAULT_FABLE_MODEL_NAME": "${DS4_MODEL_NAME}",
    "CLAUDE_CODE_SUBAGENT_MODEL": "${DS4_MODEL_NAME}",
    "CLAUDE_CODE_AUTO_COMPACT_WINDOW": "100000"
  }
}
EOF

export ANTHROPIC_BASE_URL="${BASE_URL}"
export ANTHROPIC_AUTH_TOKEN="dsv4-local"
export ANTHROPIC_MODEL="$DS4_MODEL_NAME"

export ANTHROPIC_CUSTOM_MODEL_OPTION="$DS4_MODEL_NAME"
export ANTHROPIC_CUSTOM_MODEL_OPTION_NAME="ds4 local ($DS4_MODEL_NAME)"
export ANTHROPIC_CUSTOM_MODEL_OPTION_DESCRIPTION="ds4.c local GGUF"

export ANTHROPIC_DEFAULT_SONNET_MODEL="$DS4_MODEL_NAME"
export ANTHROPIC_DEFAULT_HAIKU_MODEL="$DS4_MODEL_NAME"
export ANTHROPIC_DEFAULT_OPUS_MODEL="$DS4_MODEL_NAME"
export CLAUDE_CODE_SUBAGENT_MODEL="$DS4_MODEL_NAME"

export CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1
export CLAUDE_CODE_DISABLE_NONSTREAMING_FALLBACK=1
export CLAUDE_STREAM_IDLE_TIMEOUT_MS=600000

# 可选：提示当前连的服务
# echo "Connecting Claude Code -> ${ANTHROPIC_BASE_URL} (ctx=${DS4_CTX})"

if [ "$CODEX" = 1 ]; then
  # ---- Codex 模式:把 codex CLI 路由到本机 ds4(OpenAI chat 兼容)----
  # 不改 ~/.codex/config.toml,全部走 -c 一次性覆盖。
  export DS4_LOCAL_KEY="$DS4_AUTH"   # env_key 指定的环境变量承载 api key
  exec codex \
    -c "model_provider=ds4" \
    -c "model_providers.ds4.name=ds4 local" \
    -c "model_providers.ds4.base_url=${BASE_URL}/v1" \
    -c "model_providers.ds4.wire_api=responses" \
    -c "model_providers.ds4.env_key=DS4_LOCAL_KEY" \
    -c "model=$DS4_MODEL_NAME" \
    "$@"
fi

# --setting-sources 排除 user 层:~/.claude/settings.json 的 env 块(cc-switch/GLM)
# 会把 ANTHROPIC_BASE_URL 压回云端,优先级高于 --settings 注入(2026-12-04 实测)。
# 排除后同时消掉 apiKeyHelper(Zhipu key)与 AUTH_TOKEN 并存告警。
exec "$HOME/.local/bin/claude" --setting-sources project,local --settings "$SETTINGS_FILE" "$@"
