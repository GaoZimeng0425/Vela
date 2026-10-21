# 21: AudioIn 格式换算按请求帧数供给(大块丢帧)

**What to build:** AudioIn 的 `FormatConverter.convert` 改为按转换器每次请求的帧数切片供给 tap 块，整块用完报 `.noDataNow`,与 `e9f7718` 修好的 `PCM.SerialConverter`(Transcriber)同一写法。现状是一次把整块塞进 input block,超出转换器单次请求的部分被截掉：例如 48k 下 4800 帧的块只消费 4096 帧，输出 1365 帧而不是 1600 帧，约丢 15%。8192、9600 帧的块不丢，所以是否丢帧取决于块大小。

目前实时收音不走这里：听写和 Agent 用的是 `SpeechAnalyzerEngine` 自持的 tap 和 `PCM.SerialConverter`,`AppEnvironment.audio`(`AudioEngineSource`)已注入但没人消费。所以这是潜在缺陷，等 AudioIn 统一供流(引擎注释里的「I3 落地后改由 AudioIn 供流」)时就会变成真实的丢音。

**Blocked by:** None (can start immediately)

**Status:** resolved

- [x] 单测按比例断言帧数(区间收紧为 1_560...1_640,排除 1365;注释同步更正)：48k 立体声 4800 帧单块约 1600 帧，连续多块累计约等于块数 × 1600。现有 `converterDownmixesAndResamples48kStereoConstantTo16kMono` 的区间 `1_200...1_700` 会放过 1365,注释里说的「首块约 240 帧启动延迟」实际主要是截断造成的，要收紧
- [x] 至少覆盖一个大于 4096 帧、又不是 4096 整数倍的块(4800 单块收紧用例 + 5×4800 累计 8_000±2% 新用例)
- [x] 直通、降混、退化格式三条现有用例的语义不变(原样保留,全绿)
- [x] 可选项不做:合并涉及模块边界(AudioIn←Transcriber 反向依赖或抽共享 target),无消费者压力(AppEngineSource 暂无人用),留待 AudioIn 统一供流票再议(Transcriber 依赖 AudioIn,或抽出共享实现)。涉及模块边界，要做就先确认是否需要 ADR,不做就在 Comments 写明
- [x] 全量测试连跑 3 轮全绿(333 tests,三轮零失败)

2026-10-21 实现:`FormatConverter.convert` 的 input block 改为按转换器每次请求的帧数切片(`min(requested, 剩余)`),整块用完报 `.noDataNow`,新增 `Self.slice` 局部切片(与 `PCM.SerialConverter` 同构,AudioIn 不反向依赖 Transcriber)。红→绿:修前单块 1365(截断 15%),修后 1_600 上下、5 块累计 8_000±2%。
