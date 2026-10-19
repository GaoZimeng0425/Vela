# I4 Transcriber 混合转写

Type: implement
Status: resolved
Blocked by: I0, I3(协议上依赖 AudioIn 的 PCM 类型)

## 任务

spec §4.4;ADR-0005。建 `Sources/Transcriber/`:

- `Transcribing` 协议:`begin() -> AsyncStream<PartialTranscript>` + `endAndFinalize() -> String`(终稿语义 = 替换全部部分结果)。
- `HybridTranscriber`:两段式。
  - 实时段:**SpeechAnalyzer**(Speech 框架新 API,SDK 在本机 Xcode MacOSX27;先读 SDK 头/文档确认真实类名与用法,再写)zh-CN 流式 → 部分结果吐流;
  - 终稿段:whisper.cpp large-v3-turbo 对整段 PCM 重解码。**依赖接入独立子任务**:优先 whisper.cpp 官方 SPM(可编译但构建慢);若官方 SPM 不可用/编译不过,允许落 `WhisperFinalizer` 协议 + 接口桩实现(返回实时段末值并标 ` degraded`),并在票面记录——**不许静默假装是 whisper**。
- 词表 selftest:`--selftest asr` 读预录 wav(资源文件)过两段,输出首字延迟/终稿延迟/文本。
- 采样率/格式换算放本模块,不让消费者关心。

## 验收

- 单测:注入假 PCM(小 wav)与 mock 后端,验证替换语义、流取消、空音频不抛错;WhisperFinalizer 桩(若启用)单测验证降级标记。
- 真人混合基准 30 句由人在 M1 集成票跑(词表见 spec §4.4)。

## 参考

spec §4.4;ADR-0005;SDK: `/Applications/Xcode.app/.../MacOSX27.0.sdk/System/Library/Frameworks/Speech.framework`(先查 SpeechAnalyzer/SpeechTranscriber 真实接口)。
