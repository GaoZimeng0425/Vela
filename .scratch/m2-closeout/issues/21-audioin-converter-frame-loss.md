# 21: AudioIn 格式换算按请求帧数供给(大块丢帧)

**What to build:** AudioIn 的 `FormatConverter.convert` 改为按转换器每次请求的帧数切片供给 tap 块，整块用完报 `.noDataNow`,与 `e9f7718` 修好的 `PCM.SerialConverter`(Transcriber)同一写法。现状是一次把整块塞进 input block,超出转换器单次请求的部分被截掉：例如 48k 下 4800 帧的块只消费 4096 帧，输出 1365 帧而不是 1600 帧，约丢 15%。8192、9600 帧的块不丢，所以是否丢帧取决于块大小。

目前实时收音不走这里：听写和 Agent 用的是 `SpeechAnalyzerEngine` 自持的 tap 和 `PCM.SerialConverter`,`AppEnvironment.audio`(`AudioEngineSource`)已注入但没人消费。所以这是潜在缺陷，等 AudioIn 统一供流(引擎注释里的「I3 落地后改由 AudioIn 供流」)时就会变成真实的丢音。

**Blocked by:** None (can start immediately)

**Status:** ready-for-agent

- [ ] 单测按比例断言帧数：48k 立体声 4800 帧单块约 1600 帧，连续多块累计约等于块数 × 1600。现有 `converterDownmixesAndResamples48kStereoConstantTo16kMono` 的区间 `1_200...1_700` 会放过 1365,注释里说的「首块约 240 帧启动延迟」实际主要是截断造成的，要收紧
- [ ] 至少覆盖一个大于 4096 帧、又不是 4096 整数倍的块(比如 4800、352.8k 下的 35280)
- [ ] 直通、降混、退化格式三条现有用例的语义不变
- [ ] 可选：两份转换器合并成一份(Transcriber 依赖 AudioIn,或抽出共享实现)。涉及模块边界，要做就先确认是否需要 ADR,不做就在 Comments 写明
- [ ] 全量测试连跑 3 轮全绿
