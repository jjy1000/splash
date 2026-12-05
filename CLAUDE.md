# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## 项目身份 (fork)

**位置**: `/Users/jiangjianyan/jjy/普通开发项目文件夹/Splash/` (原 `Splash-main`, 2026-11-19 改名)。
**上游**: https://github.com/incoai/splash — 上游 1.6.1 起硬性要求 GPU family ≥9 (M3+), 本机是 M2 Max (family 8)。
**本 fork**: 远端两个 —— `origin` = https://github.com/paperniuk/splash.git (**只读**: 本机凭据 jjy1000 对它 403 无写权限), `jjy` = https://github.com/jjy1000/splash.git (2026-11-21 由 paperniuk/splash fork 而来, **push 一律走 `jjy`**)。工作分支 `build-m1` (跟踪 `jjy/build-m1`), 降门槛让 Apple7/8 可跑。
装机 `/Applications/Splash.app` (bundle id `io.github.paperniuk.splash-m1`), 用户数据 `~/Library/Application Support/Splash/`。

## 常用命令

```bash
# 引擎 (C++20 + Metal, 改 runtime/ 才需要)
make -j4 all                                  # → build/splash + build/splash.metallib + build/host-step.metallib

# 检查 (无模型权重, 需受支持的 Mac)
make check                                    # = check-source + check-native-engine + check-python + check-app
make check-source                             # architecture-check + git diff --check
make architecture-check                       # 五层依赖检查 (见下), 单独跑
make check-native-engine                      # = check-native-cpu(跑) + check-native-metal(跑) + check-native-build(全部 native 目标只编译不跑)
make test-engine test-engine-cpu test-engine-metal  # native 测试 (不需权重)
make test-sanitizers test-sanitizers-metal    # TSAN 构建在 build/metal-tsan

# 真模型回归 (先 make install MODEL=…)
make install test-real test-http-real MODEL=mlx-community/Qwen3.8-27B-4bit
make release-check BASELINE=<保留的 build 检出>   # 发布闸门: 要求工作树 clean; 跑 test-real/verify-models/test-http-real + test-performance-real (ABBA 顺序比本 build 与 BASELINE, 并比权重图像, 见 dev/benchmarks/backend_regression.py)

# 单个测试
build/engine-tests/<name>                     # native 测试二进制 (名定义在 dev/native.mk; 常见: engine / ragged-scheduler / memory-ledger / native-engine-loop / engine-sim / expert-store / ane-ffn-startup / runtime-status / weight-residency / fake-memory / timing-profile / gguf-preparation / kv-page-tier-host / draft-attention / engine-cache); metal 套件要 build/splash.metallib 在位
swift test --package-path app                 # app 测试 (app/Tests)
swift test --package-path app --filter <TestName>   # app 单测 (swift-testing 过滤)
.venv/bin/python -m unittest dev.tests.tools.test_smoke_real   # python 单模块 (全量: make check-python)
.venv/bin/python -m unittest dev.tests.server.test_request_contract -k http   # python 单用例
# Python 测试就在被测物旁边: dev/tests/server, dev/tests/install, dev/tests/tools

# 打包 (版本号每次递增 m1.N → m1.N+1, 旧 dmg 不删)
make app                                      # = install-environment + all, 组装 Splash.app
python3 dev/tools/package_app.py dmg --version 1.6.1-m1.6 --macos-min 26.4

# Python lint: ruff, 配置在 dev/ruff.toml
```

打包坑: `dmg` 目标若 `dist/Splash-<version>.dmg` 已存在直接报错; 浅克隆先 `git fetch --unshallow --filter=blob:none origin` (build_number 用 `git rev-list --count`); Sparkle 二进制工件需手动播种到 `~/Library/Caches/org.swift.swiftpm/artifacts/`。上游还有一条 CLI 发布线 (`make package`/`package-bottle`/`package-check`, 产 tar.gz + Homebrew formula), 本 fork 只走桌面 app 线 (`package_app.py`), 别混。

已清的存量债与遗留注意 (不要当成自己引入的回归):
- ~~`make check-source` FAIL (budget 30105)~~ 已清两次: `dev/tools/check_architecture.py:234` 的 `ENGINE_LINE_BUDGET` 先跟上游提到 30594 (1.6.2 回搬, runtime/engine 30592 行), 2026-11-22 A–D 上游修复集成再提至 **30605** (owner 批, 实际 +11)。预算注释自述 "budget only goes down, unless the owner raises it" ⇒ 再提额是 owner 决策。
- `dev/tests/` 与 `app/Tests/` 里的断言若硬编码了 `en` locale 的数字格式 (如 "1.2K"), 在本机 `zh_CN` 下必红 —— 断言要 locale 无关 (用 `Format.count(...)` 现算, 别写字面量)。

本机环境边界 (2026-11 实测, 改 `install/` `server/` `dev/tools/` 时会踩):
- bash: Homebrew bash 5.3 的 readline 插入 COMPREPLY 候选时**不再加引号** (3.2 会加) ⇒ `install/completions/splash.bash` 用 `compopt -o filenames` (bash 4+) 兜底, 3.2 走 compgen 技巧。改补全必须 3.2 与 5.3 都验 (pty 实测, 一次 TAB 要到文件且不拆词)。
- Python: 3.12–3.14 都在支持范围, 但 <3.14 在 HTTP/0.9 请求行后**仍读 header** (3.14 起跳过 ⇒ 服务端会阻塞到客户端超时) ⇒ 相关测试按 `sys.version_info < (3, 14)` 分支。
- `make -p` 回显整个环境, shell 的 `_` 存的是本次会话**自己编码**的路径字节 (中文仓库路径是 GB18030 系 mojibake) ⇒ 解析 make 数据库要 `errors="replace"`。

## 架构 (五层, 依赖只能向下)

`make architecture-check` 强制 (dev/Makefile 被主 Makefile `Makefile:423` include; 例外清单只减不增):

1. **frontend** — `server/` (OpenAI/Anthropic HTTP API + chat 页), `splash` CLI, `install/` (launcher + 模型安装), `app/` (SwiftUI 桌面壳)。只经 wire protocol 触达引擎, 禁止直接 import 下层。
2. **engine** — `runtime/engine/`: 调度、内存准入/驱逐、可复用请求状态、KV 磁盘 tier。`Engine.cpp` 总调度, `Cache.cpp` 持久前缀缓存, `MemoryLedger.cpp` 内存台账, `Protocol.cpp` native wire。例外: engine 组装 (`Bootstrap`, `NativeArguments`, `RuntimeResources`, `StreamedMemoryPlan`) 是唯一允许构造具体 model 的部分。
3. **model** — `runtime/model/`: 架构、权重格式、vision。`Runtime.cpp` (188K, 本仓最大) 是命令编码中枢: 一个 decode cycle = 编 draft → 目标 verify rows → 采样/acceptance → 产出; DFlash 草稿 + flat proposal chain, `VerifyBudget` 按置信度自适应每条 lane 的 verify rows; `ExpertStore`/`KvBlockCache`/`SlotFile` 管 MoE 专家与 KV 存储。
4. **ops** — `runtime/ops/`: 算子 + kernel 选择 (`LinearGguf`, `PagedAttention`, `Sampling`, `DraftSelector`, `AneFfn`)。
5. **kernels** — `runtime/metal/` (ABI 在 `metal/abi/*.h`, host 与 `.metal` 共享 struct 并以 `static_assert` 锁字节布局; kernel 在 `metal/kernels/{prefill,decode,shared}/`) + `runtime/ane/` (Neural Engine prefill split, 私有 AppleNeuralEngine framework)。

`server/` 内部: `server.py` 独占 HTTP 与启动 (唯一 route table); **每个 API 一个 dialect 模块** 持有其完整契约 (`dialects/openai.py` / `anthropic.py` / `responses.py` / `scoring.py`), dialect 之间禁互相 import; `serve_options.py` 只许 import 标准库 (launcher 在 `.venv` 存在前解析参数); server 以 `python -m server.server` 运行。生产禁用 stdlib steady clock 计时, runtime 一律用 `runtime/AwakeClock.hpp`。**quoted-token 安全不变量 (1.6.2)**: 消息渲染前必过 `prompt_tokenizer.quote()` —— 客户端字符串拼出 tokenizer added token 字面量时被哨兵引用, 渲染后 `unquoted()` 还原; `frontend.py` 与 `dialects/scoring.py` 的 quote→render→unquoted 顺序不能拆, 契约测试 `dev/tests/server/test_quoted_tokens.py`。

`app/` = SwiftUI 6.2 / macOS 26.4+ (依赖 Sparkle 2.10.1 + SwiftTerm 1.20.0): `Server.swift`/`Runtime.swift` 拉起 `splash serve` 子进程, `WebPage.swift` 渲染聊天页, `Localization.swift` 是汉化查表。

## 文档地图 (先读这里, 别啃代码)

`docs/README.md` 是索引: [internals](docs/internals.md) 讲边界/内核/内存规则/磁盘 tier/native protocol (架构权威, 2752 行), [validate](docs/validate.md) 讲各闸门与本地基准 (G4/G8/G9 等门槛定义在这), [package](docs/package.md) 讲发布归档/app 签名公证/更新, [server](docs/server.md) + [api](docs/api.md) + [models](docs/models.md) + [quants](docs/quants.md) 讲使用面, [performance](docs/performance.md) 讲测量方法。构建前置: Apple Silicon + macOS 26.4+ + Xcode 26+ + Python 3.12–3.14 + 带 `uint4b_format` 的 Metal 4 编译器。

## 上游同步

上游 = incoai/splash (1.6.1 起要求 GPU family ≥9, 本机 M2 Max = family 8)。本 fork 已含上游 1.6.1 merge (`49737356`) + 1.6.2 runtime 回搬 (`c2683cf`, +9.9% MoE / +15.7% dense decode)。同步上游时: 本地分支 `apple7-m1-kernels` / `m1-local` 与 `build-m1` 常年有等价提交 (合并多半是纯冲突), 且 `runtime/` 里的 Apple7/8 专用改写必须逐条挑着搬 —— 详见下方禁改项。

上游 1.7.0 (tag, 2026-11-17) 的**不搬面**终判已定 (2026-11-20, **别重做这份分析**): **不搬** draft tree 整包 / prompt lookup / int8 GDN —— 官方 1.46× decode 全在 family ≥9 实测, 本机 family 8 无对应数据, 且 fork 平链 A/B 已否决 lookup (MoE 热中位 66.13 vs 71.45)。**可搬面已于 2026-11-22 落地 (随 m1.6)**: quoted-token 安全修复 (`server/tokenization.py` 1.6.2 版, frontend/scoring/constraints 同步带测试) + #772 interrupted syscall (`runtime/InterruptedCall.hpp` 包 `CacheDirectory.cpp` 6 处裸 syscall) + clean-stop KV 卫生 (`Cache.hpp` `closePersistentTier` + `Supervision.hpp` `kDrain{2'000}` + `RuntimeResources.mm` 排空 + `SlotFile::seal`) + hole-punch SSD 记账 (`SlotFile.cpp` `stored()` 失败逐 slot 补账); 其余两项经核实**不适用**: NaN 恢复在 int8 StateCodec 里 (fork 无此物), `--verify-rows all` 是上游 1.7.0 自己的树回归修复 (fork 已是 1.6.2 语义)。1.7.1–1.7.4 终判已定 (2026-11-30, **别重做**): **不搬** —— 1.7.1 并发状态机 (`request_fields.SAMPLING_NUMBERS` + frontend/metrics 同批, fork 无 `--max-concurrent-requests` 引擎能力); 1.7.2 Inkling-2-Mini 工具调用 (json-kind/strict tools, fork 引擎不认该模型); 1.7.3 图像修复 fork 已单搬 (`6a17cc66`); 1.7.4 缓存重写 (sliding-window, 官方数字 family≥9) + `--shutdown-timeout` 三件套 (backend 请求生命周期状态机 fork 全缺: `_JobState.started/draining/drained` 0 命中, 单搬 engine 零收益且外部 kill 失效, server 侧 drain 越档 → backlog: server 侧最小 drain host-only) + `CapacityError` (wire v17) + tokenization 缓存重写 (引文安全文件, 收益数字属 M5)。1.7.0 的 3 条新文案 key **经核实不适用**: 全绑 fork 缺失特性 (`--cached-states` / Exact 状态格式 / `needs="experts"` 移除后的 dense verify-rows), 439 key 不动。上游 1.6.2 的 2 个 server 修复已于 m1.10 回搬 (tool_schema 约束语法空白重组 + `CHAT_GENERATION_FIELDS` Messages 方言透传), 见版本历史。1.7.6 (2026-12-04, tag `847c53d8`) 的 Qwen4Exp 第二档 (40 层 / hidden 2048) 与 causal DFlash2 draft 已于 m1.11 回搬 (Apple7/8 重编; 上游预编 app 要求 GPU family ≥9)。合并面已实测: 57 个冲突文件全被 fork 改过, 0 个纯上游补丁型 ⇒ `runtime/` 的 Apple7/8 改写必须逐条挑。

## Fork 特有不变量 (改前必读)

- **禁改**: `runtime/ops/DraftAttention.{cpp,hpp}`、`runtime/metal/kernels/decode/draft.metal`、`runtime/model/DFlashDraft.cpp` — 上游 1.6.2 删掉了 Apple7/8 依赖的 reorder, 照搬会让 tok/cycle 4→1 (3.3× 慢)。
- **汉化管线 (439 key)**: SwiftUI 字面量 key=英文原文 → `app/Resources/zh-Hans.lproj/Localizable.strings`; 显示点/三元经 `Localization.swift` 的 `L(...)`, 插值 `L("模板 {0}", 参数)`; webview 经 `WebPage.swift` 注入 `window.__splashL10n` (`documentStart`), `transcript.js`/`markdown.js` 用 `t()` 取词, `transcript.html` lang=zh-Hans; `package_app.py:copy_resources` 拷 `app/Resources/zh-Hans.lproj` 进 bundle。
- **禁译项**: 模型名、agent 产品名、**引擎日志解析词** (`Server.swift:736` 的正则 `Started|Done|Cancelled|Error` 匹配服务端日志行, 字面量不能翻, 否则解析失配; 同名的 UI 文案照翻不误 —— "Cancelled"→"已取消"、"Ended"→"已结束" 在 `Localizable.strings` 里)、拼进 API wire 的 prompt (`Chats.swift`)。
- **禁用自动升级**: 无 "Check for Updates…" 菜单, `Updates` 类仅存 `start()` (`SUPublicEDKey` 守卫; `check()`/`canCheck` 死代码已删), `package_app.py:info_plist` 只写 `SUEnableAutomaticChecks=False` + `SUAllowsAutomaticUpdates=False` (不写 `SUFeedURL`)。用户手动升。
- **正确性门槛**: 改 runtime 后比对 greedy (temperature 0) 输出是否与改动前逐字节一致; MoE 目标因 verify budget 自适应, 对比需带 `--verify-rows all`, 否则 greedy 输出会随 run 漂移。落地命令: `make release-check BASELINE=<改动前的 build 检出>` (或 `python3 dev/tests/smoke_real.py --model <MODEL> --verify-rows all`, greedy 自重复比对逻辑在 `dev/tests/smoke_real.py` 的 repeats 段)。改 `runtime/engine/` 还要看行数预算 (`dev/tools/check_architecture.py:234`), 否则 `make check-source` 直接红。
- **app 改动门槛**: `swift test --package-path app` 必须全绿; 改 SwiftUI 文案须同时更新 `Localizable.strings` 并确认 key 数 (m1.5 = 439, 孤儿与缺口都为 0), 改 `Transcript/` 下的 html/js 须走 `window.__splashL10n` 的 `t()` 取词而非硬编码。

## 工程规则 (CONTRIBUTING.md)

- clean & general: 一条规则覆盖所有 case, 禁特例/flag/hack; 新机制取代旧机制时删掉旧机制。
- 固定规则 + 实测反馈优先; 只有 A/B 打赢简单 baseline 才引入 estimator。
- 测试断言行为而非实现; 注释给规则 + 理由 + 一个数字, 引用不出 repo 外。

## 版本历史

`1.6.1-m1.1` M2 支持 (family 8 放行) → `m1.2` 汉化初版 → `m1.3` 汉化全量 + 禁升级 → `m1.4` launchOptions 加速 (SSD 前缀缓存 40× TTFT) → `m1.5` 汉化收口 (439 key 审计零孤儿零缺口 + tokens 译文 + 测试 locale 无关化 + Updates 死代码清理) → 2026-11-21 存量债清: 原生测试套件补齐到 1.6.2 语义 + 预算解红 + 4 个环境性红修掉, `build-m1` 与 tag `1.6.1-m1.5` 已推 `jjy1000/splash` → `m1.6` (2026-11-22) 上游可搬面集成 (quoted-token 安全修复 + 3 项 correctness, 见「上游同步」; 验证台账: python 1665 全绿 / engine-cpu 全绿 / metal 8 关 / check-source 30605·30605), build 1777, **dmg-only 未提交**。dmg 全部保留在 `dist/` (m1.2/m1.3/m1.4 **没有 git 提交**, 只有 dmg 可回溯; m1.6 同状态待提交补 tag)。 → `m1.7` (2026-11-25 复位事故修复: family<9 默认关 ANE + AneFfn drain, CFBundleVersion 1777, dmg-only) → `m1.8` (2026-11-27, CFBundleVersion 1778, dmg-only, 不含次日合入的 1.7.3 图片修复) → `m1.9` (2026-11-28) 上游 1.7.3 #842 window tails 回搬 (Cache::releaseTails · KvCache::tailPins · CacheWindowPolicy.floorPages, engine 预算 30621→30720), 门: engine-cache / test-engine-cpu / check-source / verify-build-identity / http smoke (MoE --verify-rows all) 全绿, build 1779; 已替换 `/Applications/Splash.app` (备份 `/Applications/Splash.app.bak-1777-20261128`), 提交 + tag `1.6.1-m1.9`。 → `m1.10` (2026-11-30) 上游 1.6.2 两个 server 修复回搬 (b24c5879 漏网): ① tool_schema 约束语法空白重组 — think 规则吸收 WS (`think: TEXT {close} WS`), start/call/answer 不再无条件前导 WS, 修 #730 无 reasoning 时前导空白烧光 token 返回空 JSON (Qwen3.8-27B 16-token 限制全烧空白, 64 限制浪费 38); ② `request_fields.CHAT_GENERATION_FIELDS` + Anthropic/Responses 方言透传 — Messages 不再丢 presence/frequency/repetition_penalty 与 min_p, 四条生成路由同口径 400。纯 Python 零 runtime 改动, 引擎与 m1.9 逐字节同 (`src-52d7f126…`)。门: check-source 30720/30720 / python 1668 全绿 / app 218 / http smoke PASS (MoE `--verify-rows all`)。build 1780, dmg `Splash-1.6.1-m1.10.dmg` (147.7M); 已替换 `/Applications/Splash.app` (备份 `/Applications/Splash.app.bak-1779-20261130`, 该 m1.9 旧备份已不存在), 提交 `a0b82426`+`36da2f6d` 及本记录, tag `1.6.1-m1.10`, 推 `jjy`。 → `m1.11` (2026-12-05) 上游 1.7.6 (tag, 2026-12-04, `847c53d8`) Qwen4Exp 第二档回搬 (Qwen4-35B-A3B: 40 层 / hidden 2048 / hyperRank 256 / pleHeadDimension 128, causal DFlash2 draft) + 修 `runtime/model/GgufImage.cpp` 融合 `*_down_inject.weight` 双格式加载缺口 (llama.cpp 融合 vs 分离格式, `hyperImage` 接 `b.sources`; `quantizedOrQ8_0`/`floatRows` 增 Source 切片重载); engine 预设 30720→30741 (owner 批, `StreamedMemoryPlan` growHotTarget +21)。门: check-source 30741/30741 / Budk9 model-check rc=0 / draft-attention native 单测 FAIL 为 HEAD 亦复现的 pre-existing (非本次回归) / greedy 逐字节比对留用户手动 (模型测试)。build 1784, dmg `Splash-1.6.1-m1.11.dmg` (154,789,162 B); 已替换 `/Applications/Splash.app` (备份 `/Applications/Splash.app.bak-1783-20261205`), 提交 `cd2e5d64` 及本记录, tag `1.6.1-m1.11`, 推 `jjy`。 → `m1.12` (2026-12-05) 修 Budk9 g8 稀疏 attention 的 Apple7/8 register (sgf) kernel 实例化缺失: `cd2e5d64` 只补了 MPP 版 g8, family<9 走 register tile (kernel 名带 `_sgf`), warmup 第 0 步即抛 `missing Metal function: prefill_attention_q8_sparse_sgf_kv2_g8`; 补 6 个 sgf g8 变体 (prefill q8/bf16 + verify q8/bf16 + located verify q8/bf16, reduce 与 g8 已有共用)。门: metallib strings 6/6 命中 / paged-attention-plan CPU PASS / qwen4-kernels GPU PASS / check-source 30741·30741; 推理实测留用户手动。build 1787, dmg `Splash-1.6.1-m1.12.dmg`; 已替换 `/Applications/Splash.app` (备份 `.bak-1784-20261205`), 提交 `e0c431d3` 及本记录, tag `1.6.1-m1.12`, 推 `jjy`。

相关记忆: [[splash-fork-speed-tuning]] · [[upstream-1-7-0-integration-verdict]] · [[splash-fork-debt-cleanup-m1.5]]
