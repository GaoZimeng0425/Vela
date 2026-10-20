# 23: DictationTranscriber 对照实验(工单 06 的 B' 切片;调研 02-asr-porting-plan §④)

**What to build:** `SpeechAnalyzerEngine` 增加转写模块种类轴:`generic`(`SpeechTranscriber` + volatileResults/fastResults,现状)与 `dictation`(`DictationTranscriber`,显式 options:`shortForm` + `punctuation` + `volatileResults` + `frequentFinalization`)。`--selftest asr-baseline` 注册双模块、同语料出对照数字;`VELA_TRANSCRIBER_MODULE=generic|dictation` 环境变量供实机切换(默认 generic,不改代码)。数字与结论回填本票,作为工单 06(模块择优,运行时配置化)的依据。

**Blocked by:** None (can start immediately)

**Status:** resolved

- [x] 引擎模块轴:两分支构造,locale 支持检查按各自模块查询(TranscriberModuleKind 进 PublicAPI;ModuleHandle 私有枚举收口)
- [x] 语义不变:零输入会话有界收尾在 dictation 模块下与 generic 一致(单测 3 例:零输入/短按保音频/默认 generic)
- [x] 跑分器双模块注册;冒烟语料跑出对照表(数字见 Comments)
- [x] `VELA_TRANSCRIBER_MODULE` 环境变量实机切换(默认 generic;评审抓出首次接线静默失败,已补并 grep 验证)
- [x] 全量测试连跑 3 轮全绿(332 tests,三轮零失败)
- [x] 结论写 Comments(冒烟口径:未改善且总体更差;延迟均达标;06 建议默认留 generic,真人语料复核)

## Comments

2026-10-20 背景:调研(`.scratch/voiceos-v1/research/02-asr-porting-plan.md` §④)从 macOS 27 SDK swiftinterface 核实 `DictationTranscriber` 存在(preset + ContentHint + `SFSpeechLanguageModel` 定制词表 + `frequentFinalization`),接口与 `SpeechTranscriber` 同构(`SpeechModule` 族、`results` 异步流、`SpeechModuleResult` 扩展提供 `isFinal`)。冒烟基线(04 号)显示 SpeechAnalyzer zh-CN 英文/混合句错率 22%–100%——本实验回答「换听写专用模块能否救混合」。

2026-10-20 实现 + 冒烟对照结果:

**对照数字(say 冒烟语料 6 条,TTS 音非真人,单轮;口径 = MixedTextMetric)**

| 模块 | 字错率均值 | 首字中位 | 终稿中位 |
|---|---|---|---|
| SpeechTranscriber(通用) | 32.6% | 41ms | 49ms |
| DictationTranscriber(听写专用) | **41.1%** | 83ms | 81ms |

逐条:听写模块在 04-en 有改善(100%→71.4%,仍不可用),但 06-mix 崩坏(0%→55.6%,「在Mac当PPT的输出」),05-mix 也更差(62.5%→75%);01/02 中文两模块打平。首字延迟翻倍但远低于 300ms 预算,终稿同样达标。

**结论**:冒烟口径下,听写专用模块**没有**救中英混合,总体字错率反而更高——两者都是 zh-CN locale,英文与混合都要过中文模型的耳朵,换 preset/options 改变不了这个结构性约束。**对工单 06 的建议:默认模块维持 generic**(更快、冒烟不更差);dictation 分支保留(代码即对照,真人语料到货后 `--selftest asr-baseline` 一键复核),若 05 真人语料翻案再改默认。混合问题的解药仍在换内核(调研 02-asr-porting-plan 的移植路线),不在 Apple 两模块之间。

实现备注:`apply(text:range:isFinal:)` 泛化后两模块共用槽位逻辑;results 消费抽 `consume(extract:)` 泛型循环;评审修正:env 接线首次替换静默失败(python replace 未命中无报错)由双轴评审抓出补上——**装配类改动必须 grep 验证落盘**。
