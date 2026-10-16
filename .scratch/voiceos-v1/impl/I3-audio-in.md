# I3 AudioIn 录音管道

Type: implement
Status: resolved
Blocked by: I0

## 任务

spec §4.3。建 `Sources/AudioIn/`:

- `AudioSourcing` 协议:`start()` / `stop() -> 整段 PCM`。
- `AudioEngineSource` 实现:AVAudioEngine inputNode 单会话;16kHz/Float32 单声道(供 ASR;SpeechAnalyzer 与 whisper 都吃这个采样率);按住开始录、松手停,返回整段 `AVAudioPCMBuffer` 拼接。
- 中断处理:AVAudioSession(或 macOS 等价通知)其他 app 抢占输入时的通知转发(事件流),不崩溃;会话可重入(start/stop ≥ 数百次)。
- 环形尾缓冲不做(v1 不需要)。

## 验收

- 单测:注入 mock inputNode(预生成 PCM 回调)验证 start→数据→stop 返回完整拼接、重入 100 次、空按(立即松开)返回空段不抛错。
- `swift test` 过;真机由 M1 集成票人验(30 分钟按压稳定性)。

## 参考

spec §4.3;ADR-0005(两消费者依赖此管道)。
