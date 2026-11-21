# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## 项目身份 (fork)

**位置**: `/Users/jiangjianyan/jjy/普通开发项目文件夹/Splash/` (原 `Splash-main`, 2026-11-19 改名)。
**上游**: https://github.com/incoai/splash — 上游 1.6.1 起硬性要求 GPU family ≥9 (M3+), 本机是 M2 Max (family 8)。
**本 fork**: origin https://github.com/paperniuk/splash.git, 分支 `build-m1`, 降门槛让 Apple7/8 可跑。
装机 `/Applications/Splash.app` (bundle id `io.github.paperniuk.splash-m1`), 用户数据 `~/Library/Application Support/Splash/`。

## 常用命令

```bash
# 引擎 (C++20 + Metal, 改 runtime/ 才需要)
make -j4 all                                  # → build/splash + build/splash.metallib + build/host-step.metallib

# 检查 (无模型权重, 需受支持的 Mac)
make check                                    # = check-source + check-native-engine + check-python + check-app
make check-source                             # architecture-check + git diff --check
make architecture-check                       # 五层依赖检查 (见下), 单独跑
make test-engine test-engine-cpu test-engine-metal  # native 测试 (不需权重)
make test-sanitizers test-sanitizers-metal    # TSAN 构建在 build/metal-tsan

# 真模型回归 (先 make install MODEL=…)
make install test-real test-http-real MODEL=mlx-community/Qwen3.8-27B-4bit
make release-check BASELINE=<保留的 build 检出>   # 发布闸门: 要求工作树 clean; 跑 test-real/verify-models/test-http-real + test-performance-real (ABBA 顺序比本 build 与 BASELINE, 并比权重图像, 见 dev/benchmarks/backend_regression.py)

# 单个测试
build/engine-tests/<name>                     # native 测试二进制 (定义于 dev/native.mk, 源在 dev/tests/engine/)
swift test --package-path app                 # app 测试 (app/Tests)
swift test --package-path app --filter <TestName>   # app 单测 (swift-testing 过滤)
.venv/bin/python -m unittest dev.tests.tools.test_smoke_real   # python 单模块 (全量: make check-python)
# Python 测试就在被测物旁边: dev/tests/server, dev/tests/install, dev/tests/tools

# 打包 (版本号每次递增 m1.N → m1.N+1, 旧 dmg 不删)
make app                                      # = install-environment + all, 组装 Splash.app
python3 dev/tools/package_app.py dmg --version 1.6.1-m1.5 --macos-min 26.4

# Python lint: ruff, 配置在 dev/ruff.toml
```

打包坑: `dmg` 目标若 `dist/Splash-<version>.dmg` 已存在直接报错; 浅克隆先 `git fetch --unshallow --filter=blob:none origin` (build_number 用 `git rev-list --count`); Sparkle 二进制工件需手动播种到 `~/Library/Caches/org.swift.swiftpm/artifacts/`。上游还有一条 CLI 发布线 (`make package`/`package-bottle`/`package-check`, 产 tar.gz + Homebrew formula), 本 fork 只走桌面 app 线 (`package_app.py`), 别混。

已清的存量债与遗留注意 (不要当成自己引入的回归):
- ~~`make check-source` FAIL (budget 30105)~~ 已清: `dev/tools/check_architecture.py:229` 的 `ENGINE_LINE_BUDGET` 跟随上游提到 30594 (1.6.2 回搬后 runtime/engine 30592 行)。预算注释自述 "budget only goes down, unless the owner raises it" ⇒ 再提额是 owner 决策。
- `dev/tests/` 与 `app/Tests/` 里的断言若硬编码了 `en` locale 的数字格式 (如 "1.2K"), 在本机 `zh_CN` 下必红 —— 断言要 locale 无关 (用 `Format.count(...)` 现算, 别写字面量)。

## 架构 (五层, 依赖只能向下)

`make architecture-check` 强制 (dev/Makefile 被主 Makefile `Makefile:423` include; 例外清单只减不增):

1. **frontend** — `server/` (OpenAI/Anthropic HTTP API + chat 页), `splash` CLI, `install/` (launcher + 模型安装), `app/` (SwiftUI 桌面壳)。只经 wire protocol 触达引擎, 禁止直接 import 下层。
2. **engine** — `runtime/engine/`: 调度、内存准入/驱逐、可复用请求状态、KV 磁盘 tier。`Engine.cpp` 总调度, `Cache.cpp` 持久前缀缓存, `MemoryLedger.cpp` 内存台账, `Protocol.cpp` native wire。例外: engine 组装 (`Bootstrap`, `NativeArguments`, `RuntimeResources`, `StreamedMemoryPlan`) 是唯一允许构造具体 model 的部分。
3. **model** — `runtime/model/`: 架构、权重格式、vision。`Runtime.cpp` (188K, 本仓最大) 是命令编码中枢: 一个 decode cycle = 编 draft → 目标 verify rows → 采样/acceptance → 产出; DFlash 草稿 + flat proposal chain, `VerifyBudget` 按置信度自适应每条 lane 的 verify rows; `ExpertStore`/`KvBlockCache`/`SlotFile` 管 MoE 专家与 KV 存储。
4. **ops** — `runtime/ops/`: 算子 + kernel 选择 (`LinearGguf`, `PagedAttention`, `Sampling`, `DraftSelector`, `AneFfn`)。
5. **kernels** — `runtime/metal/` (ABI 在 `metal/abi/*.h`, host 与 `.metal` 共享 struct 并以 `static_assert` 锁字节布局; kernel 在 `metal/kernels/{prefill,decode,shared}/`) + `runtime/ane/` (Neural Engine prefill split, 私有 AppleNeuralEngine framework)。

`server/` 内部: `server.py` 独占 HTTP 与启动 (唯一 route table); **每个 API 一个 dialect 模块** 持有其完整契约 (`dialects/openai.py` / `anthropic.py` / `responses.py` / `scoring.py`), dialect 之间禁互相 import; `serve_options.py` 只许 import 标准库 (launcher 在 `.venv` 存在前解析参数); server 以 `python -m server.server` 运行。生产禁用 stdlib steady clock 计时, runtime 一律用 `runtime/AwakeClock.hpp`。

`app/` = SwiftUI 6.2 / macOS 26.4+ (依赖 Sparkle 2.10.1 + SwiftTerm 1.20.0): `Server.swift`/`Runtime.swift` 拉起 `splash serve` 子进程, `WebPage.swift` 渲染聊天页, `Localization.swift` 是汉化查表。

## 文档地图 (先读这里, 别啃代码)

`docs/README.md` 是索引: [internals](docs/internals.md) 讲边界/内核/内存规则/磁盘 tier/native protocol (架构权威, 2752 行), [validate](docs/validate.md) 讲各闸门与本地基准 (G4/G8/G9 等门槛定义在这), [package](docs/package.md) 讲发布归档/app 签名公证/更新, [server](docs/server.md) + [api](docs/api.md) + [models](docs/models.md) + [quants](docs/quants.md) 讲使用面, [performance](docs/performance.md) 讲测量方法。构建前置: Apple Silicon + macOS 26.4+ + Xcode 26+ + Python 3.12–3.14 + 带 `uint4b_format` 的 Metal 4 编译器。

## 上游同步

上游 = incoai/splash (1.6.1 起要求 GPU family ≥9, 本机 M2 Max = family 8)。本 fork 已含上游 1.6.1 merge (`49737356`) + 1.6.2 runtime 回搬 (`c2683cf`, +9.9% MoE / +15.7% dense decode)。同步上游时: 本地分支 `apple7-m1-kernels` / `m1-local` 与 `build-m1` 常年有等价提交 (合并多半是纯冲突), 且 `runtime/` 里的 Apple7/8 专用改写必须逐条挑着搬 —— 详见下方禁改项。

## Fork 特有不变量 (改前必读)

- **禁改**: `runtime/ops/DraftAttention.{cpp,hpp}`、`runtime/metal/kernels/decode/draft.metal`、`runtime/model/DFlashDraft.cpp` — 上游 1.6.2 删掉了 Apple7/8 依赖的 reorder, 照搬会让 tok/cycle 4→1 (3.3× 慢)。
- **汉化管线 (439 key)**: SwiftUI 字面量 key=英文原文 → `app/Resources/zh-Hans.lproj/Localizable.strings`; 显示点/三元经 `Localization.swift` 的 `L(...)`, 插值 `L("模板 {0}", 参数)`; webview 经 `WebPage.swift` 注入 `window.__splashL10n` (`documentStart`), `transcript.js`/`markdown.js` 用 `t()` 取词, `transcript.html` lang=zh-Hans; `package_app.py:copy_resources` 拷 `app/Resources/zh-Hans.lproj` 进 bundle。
- **禁译项**: 模型名、agent 产品名、**引擎日志解析词** (`Server.swift:736` 的正则 `Started|Done|Cancelled|Error` 匹配服务端日志行, 字面量不能翻, 否则解析失配; 同名的 UI 文案照翻不误 —— "Cancelled"→"已取消"、"Ended"→"已结束" 在 `Localizable.strings` 里)、拼进 API wire 的 prompt (`Chats.swift`)。
- **禁用自动升级**: 无 "Check for Updates…" 菜单, `Updates` 类仅存 `start()` (`SUPublicEDKey` 守卫; `check()`/`canCheck` 死代码已删), `package_app.py:info_plist` 只写 `SUEnableAutomaticChecks=False` + `SUAllowsAutomaticUpdates=False` (不写 `SUFeedURL`)。用户手动升。
- **正确性门槛**: 改 runtime 后比对 greedy (temperature 0) 输出是否与改动前逐字节一致; MoE 目标因 verify budget 自适应, 对比需带 `--verify-rows all`, 否则 greedy 输出会随 run 漂移。落地命令: `make release-check BASELINE=<改动前的 build 检出>` (或 `python3 dev/tests/smoke_real.py --model <MODEL> --verify-rows all`, greedy 自重复比对逻辑在 `dev/tests/smoke_real.py` 的 repeats 段)。改 `runtime/engine/` 还要看行数预算 (`dev/tools/check_architecture.py:229`), 否则 `make check-source` 直接红。
- **app 改动门槛**: `swift test --package-path app` 必须全绿; 改 SwiftUI 文案须同时更新 `Localizable.strings` 并确认 key 数 (m1.5 = 439, 孤儿与缺口都为 0), 改 `Transcript/` 下的 html/js 须走 `window.__splashL10n` 的 `t()` 取词而非硬编码。

## 工程规则 (CONTRIBUTING.md)

- clean & general: 一条规则覆盖所有 case, 禁特例/flag/hack; 新机制取代旧机制时删掉旧机制。
- 固定规则 + 实测反馈优先; 只有 A/B 打赢简单 baseline 才引入 estimator。
- 测试断言行为而非实现; 注释给规则 + 理由 + 一个数字, 引用不出 repo 外。

## 版本历史

`1.6.1-m1.1` M2 支持 (family 8 放行) → `m1.2` 汉化初版 → `m1.3` 汉化全量 + 禁升级 → `m1.4` launchOptions 加速 (SSD 前缀缓存 40× TTFT) → `m1.5` 汉化收口 (439 key 审计零孤儿零缺口 + tokens 译文 + 测试 locale 无关化 + Updates 死代码清理)。dmg 全部保留在 `dist/`。相关记忆: [[splash-m2-max-fork-build]]
