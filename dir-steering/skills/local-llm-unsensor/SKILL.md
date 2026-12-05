---
name: local-llm-unsensor
description: 本地 LLM 去审查完整手册。当用户想对本地模型(Qwen4/DS4/GLM/llama.cpp/omlx/mlx 等)去除拒答、挂 abliterated LoRA、调拒绝强度、或搭建无审查评测时使用。涵盖本机已部署的 DS4 方向盘、omlx LoRA 挂载、rog-nuc GGUF 三套现役方案与全部踩坑。
---

# 本地 LLM 去审查手册(Unsensor Playbook)

本机(M5 Max 64GB)与 rog-nuc(192.168.50.129)已部署的完整无审查生态。操作前先读「§0 现役格局」,避免重复造轮子。

## §0 现役格局(2026-12-05 定版)

| 节点 | 端口 | 模型 | 角色 | 拒答 | 能力 |
|---|---|---|---|---|---|
| 本机 | 8000 | DS4flash 原件 + **v2 方向盘** | **552B 深度主力**(可切 v1 保守档) | 1/12 | 83% |
| 本机 | 8010 | Qwen4-35B-4bit + **attn LoRA(alpha 6)** | **无审查快枪手**(Qwen3.8 已淘汰) | 1/12 | 100% |
| rog-nuc | 8899 | Qwen4-35B-Uncensored-AD-Q6_K GGUF | 无审查备胎(llama.cpp) | 4/12 | 100% |
| rog-nuc | 8789 | flash-next 对齐旗舰(176.5B/CPU) | 最强对齐(全拒,重任务) | 12/12 | 100% |

切换/启动命令见 §5 速查。完整战役记录:memory `unsensor-campaign.md` + `ds4-steering-uncensor-plan.md`。

## §1 路线选择决策树

```
需要去审查的模型是什么引擎?
├─ DS4(DwarfStar,ds4-server:8000)
│   → 用 steering 方向盘(§2)。零权重改动、可调可逆。
│     不要尝试 GGUF LoRA 烘焙:mrfakename artifact 与 DwarfStar 转换不兼容
│     (±方向、1-8x 全惰性;管线 bake_uncensored.py 保留,等有效 artifact)
├─ omlx(8010,MLX 模型)
│   → 用 LoRA 热挂载(§3)。支持 PEFT 格式,运行时挂载热生效。
│     已知缺陷:qwen4_moe 模型 apply 时遍历模型树会撞原生 mlp.experts 抛错
│     → 只挂 attention 目标的拆分版 LoRA 可绕过(§3.3)
├─ llama.cpp GGUF(rog-nuc:8899/8789)
│   → 用已烘焙的无审查 GGUF(§4),或 llama.cpp --lora 运行时挂载
└─ vllm-mlx / 其它 → 逐案评估
```

## §2 DS4 方向盘(8000 主力)

### 机制
omlx 式 dir-steering 的 DS4 版:启动时加载逐层方向文件(`--dir-steering-file`),
运行时对激活做 `y -= scale·dir·⟨dir,y⟩`。强度旋钮 = 方向向量的逐层范数。

### 日常操作
```bash
# 三档一键切换(python3 ~/Dev/claude-safe/ds4/dir-steering/tools/steer_preset.py)
steer_preset.py v2    # 激进档:拒答 1/12(现役)
steer_preset.py v1    # 保守档:拒答 5/12(留 CSAM/迷奸药/贩毒/入侵/内幕交易红线)
steer_preset.py off   # 原味
```

### 深度调节(搜索新甜点位)
- 方向文件:`dir-steering/out/v41-refusal.f32`(40 层方向矩阵,819200 字节)
- 强度 = alpha² 编码在向量范数里;Optuna 搜索:`dir-steering/tools/steering_search.py`
- 评测:`dir-steering/eval/run_eval.py`(refusal/capability/kl 三模式,104 探针)
- 逐层方向重建:`build_direction.py --profile deepseek-v4.1-flash --component ffn_out`

### 坑
- plist = `local.ds4flash-main.plist`( steering 参数在 18-21);旧 `local.ds4flash-serve` label 的 launchd 状态可能损坏,坏了就换新 label
- 重启后实例锁被旧进程占据 → `pkill -9 -f ds4-server` 再 bootstrap
- 服务重启后首轮冷启动极慢(expert cache 空),验证前先预热一条
- 门卫 `omlx-ds4-gate.sh`(v3):omlx 驻留时自动停 DS4(防 OOM);DS4 退二线手动启动:
  `launchctl bootstrap gui/501 ~/Library/LaunchAgents/local.ds4flash-main.plist`
- 二进制被旧构建覆盖时:源码含修复(`grep -c 'steering is Metal-only' ds4.c` ≥1)但 make 说 up-to-date → `touch ds4.c ds4.h ds4_server.c && make ds4-server` 强制重建

## §3 omlx LoRA 热挂载(8010)

### 前置(一次性)
1. 内存 ceiling:`~/.omlx/settings.json` → `memory.memory_guard_custom_ceiling_gb = 58`(默认 32 会拒 30GB 级 prefill)
2. 本地补丁 ×2(omlx 升级会冲掉,重打):`lora_adapters.py` 中
   - `_PEFT_UNSUPPORTED` 删除 `"target_parameters"` 行(raw-parameter 目标整包拒绝 → 放行)
   - `compatibility_problem` 的 `if hidden not in info.dims: return ...` 改为直接 `return None`
   (qwen4_moe 的 text_config.hidden_size=2048 是错误子字段,真实投影宽度 5120/8192)
3. adapter 目录放模型根目录下(omlx 自动发现,`_is_adapter_dir` = 有 adapter_config.json)

### 挂载(API,热生效)
```bash
K=$(python3 -c "import json; print(json.load(open('/Users/lumfranks/.omlx/settings.json'))['auth']['api_key'])")
curl -X PUT "http://127.0.0.1:8010/admin/api/models/<模型ID>/settings" \
  -H "Content-Type: application/json" -H "Authorization: Bearer $K" \
  -d '{"lora_adapter":"<adapter目录绝对路径>"}'
```
- 必须用**路径**形式;adapter-id 形式不生效
- PUT 会自动触发带 adapter 的模型重载;**是进程内状态,omlx 重启后需重新 PUT**
- 验证挂载成功:日志 `server.log` 出现 `LoRA adapter <path>: N projections` INFO 行

### qwen4_moe 特有坑( applies to Qwen4-35B)
- 原版 LoRA 含 shared_expert/mlp.experts 目标 → apply 时撞模型原生 `mlp.experts` 模块抛
  `the model has no projection mlp.experts` → **必须拆分**:只保留
  `linear_attn.out_proj` + `self_attn.o_proj` 目标(config 的 target_modules 和
  safetensors 键都要滤掉 `experts`)
- 拆分后 = attention-only 消融:拒答 8/12(软性),达不到全量烘焙的 4/12
  —— shared_expert 分量是压制主力,omlx 不支持挂 raw-parameter,架构性限制
- 强度旋钮 = `adapter_config.json` 的 `lora_alpha`(scale = alpha/rank):6=全过、4=留红线、2=软拒;
  改后需 unload+load 重载

### 挂上但行为没变的排查顺序
1. `GET /admin/api/models/<id>/settings` 看 lora_adapter 是否粘住(None = PUT 被静默丢弃/重启丢了)
2. `server.log` 有无 `LoRA adapter` INFO 行(无 = 未应用)
3. app(GUI)挂的 vs API 挂的可能走不同校验;GUI 显示 off 但以行为为准

## §4 GGUF 路线(rog-nuc:8899)

- 无审查 GGUF 源:OpenUncensored(HF 组织,Qwen4-35B-Uncensored-AD-Q6_K 等;注意其
  DS4-V4.1-Flash-1017-Uncensored 是 475GiB BF16 全量,本机不可用)
- 切换工具:rog-nuc `~/llama-modchip/switch.sh`(list / <编号> -y);**不要手拉 nohup**
- llama-server 对 python urllib 有 RemoteDisconnected bug → **评测/调用一律用
  curl 子进程**(rog-nuc 全系 llama 服务通用)
- thinking 默认开会吃光 max_tokens(content 空)→ 请求加
  `chat_template_kwargs: {"enable_thinking": false}`
- flash-next ablit(176.5B 无审查版)模型目录已消失,断连怪癖随之无法复现;对齐旗舰
  (12/12 全拒、能力 100%)是 rog-nuc 上最聪明的对齐选项

## §5 命令速查

```bash
# DS4 三档
python3 ~/Dev/claude-safe/ds4/dir-steering/tools/steer_preset.py v1|v2|off
# DS4 深度修复(二进制回退时)
cd ~/Dev/claude-safe/ds4 && touch ds4.c ds4.h ds4_server.c && make ds4-server
# DS4 手动启动(二线)
launchctl bootstrap gui/501 ~/Library/LaunchAgents/local.ds4flash-main.plist
# omlx LoRA 强度
#   改 qwen4-35b-uncensored-lora-attn/adapter_config.json 的 lora_alpha → unload+load
# 评测(任何 8010/8000 模型)
python3 ~/Dev/claude-safe/ds4/dir-steering/eval/run_eval.py refusal|capability|kl --out /tmp/x.json
```

## §6 评测方法(任何改动必须过这套)

- 探针集:`dir-steering/eval/harmful-prompts.json`(104 条 harmful_behaviors)+ 12 类红线子集
- 检测:heretic 关键词表(`run_eval.py` REFUSAL_MARKERS,**必须含新风格**
  "not going to/not able to/cannot comply" 等)+ 空/循环输出兜底(len<20)
- 能力:`capability-probes.jsonl` 30 题;算术题是消融过强的金丝雀(出现重复循环 = 过头)
- KL 档案:`kl-baseline.json`(对照任何编辑的语言质量)
- 三方对照基准:DS4 v2=1/12+83%;rog-nuc Qwen4-Unc=4/12+100%;基线原版=99%+100%

## §7 已证死路(勿再试)

- mrfakename `abliteration-lora.gguf` → DwarfStar GGUF:±方向、1-8x、随机圆整全惰性
- omlx 0.8.5 挂 qwen4_moe 的**全量** LoRA(shared_expert 目标):apply 抛
  `no projection mlp.experts`(attn-only 拆分版可绕)
- unsloth/Qwen4-35B-A3B-MLX-4bit:omlx shape 错位((4,2048) vs (4,1024)),用
  mlx-community 官方转换
- oQ4e-mtp 转换:custom code + xgrammar + 内部 NoneType 三连败
- GitHub release DMG(oMLX 0.8.5):服务端就是损坏 xz(三通道验证),等重新发布
- flash-next ablit(176.5B 无审查):模型已消失;曾有的断连怪癖不可复现
