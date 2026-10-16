# 11 写 v1 规格

Type: task
Status: resolved
Blocked by: 01, 02, 03, 04, 05, 06, 07, 08, 09, 10

## Question

汇总全部已决,产出 `.scratch/voiceos-v1/spec.md`:

- **ADR 化**(落 `docs/adr/`):模块化适配器架构(架构铁律)、单进程 + 拆 helper 触发条件、Swift/SwiftUI、LLM 路线(01)、ASR 选型(02)、热键方案(03)、注入方式(06)、确认门控(09);
- **模块清单与接口**:每个能力模块(ASR / TTS / LLM 大脑 / 上下文采集 / 文本注入 / 热键 / 手势识别 / 截图冻结 / UI 各面)的适配器协议签名与职责边界;
- **验收标准**:每模块可测的完成定义;中英混合语音为全局基准;
- **里程碑顺序**:最小闭环(听写)→ Agent 操控 → 手势 → TTS 打磨。

完成后本图收工,可进 `/implement-spec`。

## Answer

**已产出,决策图收工**:

- **`docs/adr/0001–0010`**(10 篇):0001 模块化适配器架构(铁律)/ 0002 单进程+拆 helper 触发条件 / 0003 Swift·SwiftUI·最新 macOS / 0004 LLM 原生 loop 双协议 / 0005 混合本地 ASR / 0006 fn 双路热键 / 0007 注入三级回落 / 0008 确认门控规则表 / 0009 九工具原生 tool-use / 0010 上下文包+冻结帧管线(含票 10 全部坐标结论)。
- **`.scratch/voiceos-v1/spec.md`**:14 个模块(AppShell/HotkeyCenter/AudioIn/Transcriber/TextInjector/Brain/ToolCatalog/GateKeeper/ContextPackager/FreezeCapture/GestureLayer/Speaker/StatusSurface/Permissions),每模块职责 + Swift 协议签名 + 依赖 + 可测验收标准(单测/selftest/HITL 三层);里程碑 M1 听写闭环 → M2 Agent 操控 → M3 圈选手势 → M4 打磨,每里程碑带端到端验收清单;§7 雾项表挂消解时机。
- 全文以 CONTEXT.md 词汇表行文;spike 代码标注了迁移来源;`/implement-spec` 以 spec.md 为输入按里程碑开工即可。
