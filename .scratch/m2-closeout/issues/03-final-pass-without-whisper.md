# 03: 终稿去 whisper 化

**What to build:** 松手后的听写终稿就是系统识别在会话结束时 finalize 出的定稿,状态如实:只有识别引擎出错、回落到未定稿文本时才标「降级」。终稿第二段改成中立命名的可替换适配器,第一版装直通实现,给以后的方案(whisper、NemoNoise、云端)留位。

**Blocked by:** None (can start immediately)

**Status:** resolved

- [x] 第二段适配器去掉 whisper 命名,协议形状不变(整段录音 + 实时末值 → 终稿;新增第三入参「系统定稿状态」——降级与否只有终稿段实现自己知道,直通据此标、重解码可无视)
- [x] 默认装配直通实现:终稿 = 系统定稿,不标降级(SystemFinalDraft)
- [x] 识别引擎 finalize 出错时如实标降级(finalizeResults 返回 finalized/degraded,细节仍在 lastEngineError)
- [x] 空录音仍短路为空终稿
- [x] `--selftest` 不再报「whisper 未接入 / 降级」(本机 `swift run Vela --selftest` 实跑核过输出)
- [x] ADR-0005 修订:第一版只用 macOS 自带识别,第二段适配器留位(修订节含 04 号冒烟依据)
- [x] 混合转写单测覆盖以上语义(SystemFinalDraft 两态 + 引擎定稿失败贯通 lastFinal + 空录音不进终稿段)
- [x] 全量测试连跑 3 轮全绿(329 tests,三轮零失败)

2026-10-20 实现:
- `WhisperFinalizer.swift` → `FinalDraft.swift`:`FinalDraftTranscribing`(中立协议)、`SystemFinalDraft`(直通,降级 = 系统定稿失败)、`ClosureFinalDraft`(测试/组装注入);`StubWhisperFinalizer` 删除——直通就是新现实,不再是桩。`FinalTranscript.degraded` 语义改写为「引擎定稿失败回落未定稿文本」。
- `SpeechAnalyzerEngine.finalizeResults` 从「只记 lastEngineError」改为返回 `SystemFinalization`,`RealtimeSessionResult` 带出;`HybridTranscriber` 透传给终稿段。零输入/未激活会话 = finalized(空录音在上游短路,不会误标降级)。
- 装配与输出口径同步:AppEnvironment、`--selftest`(finalizer/SystemFinalDraft(系统定稿直通),degraded 行改为引擎定稿失败口径)、`--selftest asr-baseline` 模块标签改「SpeechAnalyzer(通用)+系统定稿直通」。
- 06 号票影响:基线跑分器的模块标签已随之更新,后续对比数字口径不变(终稿文本同源,变的只是 degraded 标记)。
