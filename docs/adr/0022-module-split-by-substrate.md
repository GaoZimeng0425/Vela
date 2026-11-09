# 模块按基座拆分:CUA 执行基座独立、Provider 独立,工具层只留薄壳

2026-11-08(ZCode 对齐会话)。背景:协议缝早已切好——手线工具全走协议注入(`EventSynthesizing`/`TextTyping`/`ElementResolving`),LLM 客户端吃 `LanguageModel`,工具统一走 AgentCore 的 `ToolSpec/AgentTool`,具体实现只在组合根(AppEnvironment)接线;但包边界没跟上:手线执行机制散在 Tools、TextInjector、ScreenContext 三处,且 Tools 与 TextInjector 各持一套同配方(ADR-0007,hidSystemState + cghidEventTap)、互不知晓的 CGEvent 发布机制。三仓审计(docs/research/computer-use-three-libs-analysis.md,已随票 A-1 进 develop)的四小票(A 输入安全/B 观察/C 旧账/D 工具面)恰好以这些文件为家。本 ADR 定边界与顺序,实施走 Ruflo 组队流。

## 决策

1. **拆分标准 = 自带基座**:一块代码只有自带独立外部地基(网络 API / 进程管理 / 权限域 / 生命周期)才配独立模块;同基座的小工具(open_app/list_apps/quit_app 共用 NSWorkspace)不拆。「大型」不是标准,SwiftPM target 有真实构建图与样板成本。按此标准,未来图片生成(独立网络 API)、MCP 桥(自管进程,ADR-0018)各自成模块。
2. **分层:Agent → Tools(薄壳)→ CUA(执行基座)→ TextInjector / ScreenContext(注入/感知基座)**。四个手线工具壳(ClickTool / TypeTextTool / PressKeyTool / ScrollTool)与 ToolRegistry 留在 Tools 层;执行机制整体进 CUA(见 Consequences 迁移清单)。
3. **TextInjector 不并入 CUA**(用户拍板「共享可以」):听写流(DictationFlow 直连)与 agent 的 type_text 是同一注入通道的两个消费者,都是正路、无旁路。方向为 CUA 依赖 TextInjector;Session 继续直连;TextInjector 永不依赖 CUA。
4. **ScreenContext 保持独立感知基座**:CUA 与 Tools 都是它的消费者(AX 快照 / 点位解析 / 截图),不因 CUA 成立即被吸收。
5. **Provider 独立模块**:`LanguageModel`/`ModelRequest` 中立协议留在 AgentCore(ADR-0001/0004),各供应商 adapter 与 Prompt Cache 配置住 Provider 模块;cache 是线上协议细节,中立协议不感知。多供应商先「配置多、代码一」(OpenAI-compatible 靠 baseURL/model/key 覆盖一片),原生 adapter 等能力逼出再加,不预铺。Brain 里的 LLMBenchmark 挪去诊断位(可执行目标)。
6. **MCP 与未来大功能按同一规则挂载**:MCP 已有 ADR-0018(官方 swift-sdk、纯装饰器入 ToolRegistry、参数平投影、默认需放行),天然就是「统一 Tool Schema」的形状,实施时自成模块;Gate 经同一注册表自动覆盖,不开特权通道。
7. **时序(用户拍板;2026-11-08 按实况更新)**:A-1 统一效果词表(`2901d48`)与 A-2 action_sent 诚实化(`d2390d9`,含 CGEventPoster 不再恒返 true、失败出口补 rejected/uncertain、消化 A-1 评审 P2)均已合并 develop——A-2 在旧模块归属完成,较本 ADR 原计划(新家做)提前,不碍事:纯搬家票仍成立,文件带着新逻辑搬。**下一步 = 拆 CUA(纯搬家票)→ A-3(postToPid 档位)在 CUA 新家做 → B → C → D**。
8. **依赖方向铁律**:CUA 不依赖 Tools / Session / Brain;TextInjector / ScreenContext 不依赖 CUA;新模块只在组合根接线;Session 与 AgentCore 不认识任何新模块。
9. **命名已拍板(2026-11-09)**:执行基座模块正式名 = **ComputerUse**(全词,贴 TextInjector / ScreenContext 命名风格);Brain → **Provider**、Tools → **CommonTools**(改名随后续机械票执行,与拆分票分开)。

## Consequences

- **迁移清单(拆 CUA 票 = 纯搬家,零行为变化)**:
  - 进 CUA:`Sources/Tools/CGEventPoster.swift` 整文件(`EventSynthesizing` + `TextTyping` 协议、`RealKeyboardTyping`、`CGEventPoster` 真实现)、`Sources/Tools/EscapeYieldingPoster.swift`。
  - 留 Tools:BuiltinTools.swift 四个手线薄壳、AppTools / RunScript / RunShortcut / Look、PublicAPI.swift(AgentTool + ToolRegistry)。
  - 不动:TextInjector、ScreenContext、AgentCore、Session、组合根接线(只改 import)。
  - Package.swift:+ComputerUse target(deps: AgentCore——搬家文件实查只 import AgentCore,TextTyping 协议随文件进 ComputerUse,薄壳与组合根 import ComputerUse);Tools / Vela / ToolsTests deps += ComputerUse。
- **两套并行 poster 的统一是行为敏感动作,不进搬家票**:Tools 的 `EventSynthesizing/CGEventPoster`(click/move/scroll/pressKeyChord/0xCC 直插)与 TextInjector 的 internal `EventPosting/RealEventPoster`(⌘V/逐字符/退格,配方常量注明「一个字符都不要改」)配方同源、互不知晓。搬进同一 CUA 模块后统一成一套事件基座,单独成票(可与票 A-2 顺车),配方常量原样保真。
- **四小票落位**:A-2 / A-3 → CUA(CGEventPoster 新家);B → ScreenContext + Session(AgentFlow.swift:380 提示词修一行可随任一票顺车);C → ScreenContext(SCKCapturer / PointResolver);D → Tools / ScreenContext。
- **纯搬家票验收**:swift build + swift test 绿;对模型与用户可见的行为零变化(钉住);依赖方向断言(CUA 不 import Tools/Session/Brain);CONTEXT.md 模块清单与 AGENTS.md 的「16 个模块」数字同步更新;本 ADR 随拆分票一并提交。
- 本 ADR 只定边界与顺序;CUA 内部动作 API 的形状(三态动作语义、动作后验证等审计借鉴项的落法)由实施会话的架构阶段定稿。

## 实施(2026-11-09)

拆分票按上文迁移清单执行(分支 feature/computer-use-module):CGEventPoster.swift 与 EscapeYieldingPoster.swift 整文件迁入 `Sources/ComputerUse/`,4 个产品文件与 6 个测试文件加 `import ComputerUse`,Package.swift 四处(product / Vela deps / Tools deps / ToolsTests deps),AGENTS.md「16 个模块」→「17 个模块」。零行为变化,poster 测试暂留 ToolsTests(经 Tools 面测试,后续票再随模块归位)。A-1/A-2/A-3、B、C、D 六票已在旧归属完成并合并,搬家携带其全部新逻辑。插队一张竞态修复票(feature/inject-tool-globals):A-3/C3 引入的进程级可换全局(PhysicalInput.counter / ScreenGeometry.displayUnion)与 Swift Testing 并行套件存在竞态、门禁随机失败,改为工具参数注入(ClickTool 的 screens/physical、ScrollTool 的 screens,默认真实现)并删除可换盒——结构性根除。

改名票(分支 feature/module-renames,2026-11-09):Brain → Provider、Tools → CommonTools(目录、Package.swift product/target/testTarget、全部 import 与 @testable import、测试目录 BrainTests→ProviderTests 与 ToolsTests→CommonToolsTests)。纯改名,模块数不变(17)。
