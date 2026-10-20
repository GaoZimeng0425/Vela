# 02 ASR 选型

Type: research
Status: resolved

## Question

自建 VoiceOS(单用户 macOS 语音代理,Swift/SwiftUI)的 ASR 选型。三条候选路线对比,给出有依据的推荐:

1. **macOS Speech framework**(SFSpeechRecognizer / 新版 SpeechAnalyzer API):on-device?实时流式能力与延迟?中英混合准确率?免费、无网络依赖;
2. **whisper.cpp 本地**:small/medium/large 在 Apple Silicon 上的实时因子与首字延迟,流式方案(drift/分段)成熟度;
3. **云端实时 ASR**:Deepgram nova-3(原版路线,WebSocket 实时)及其他候选(OpenAI Realtime / AssemblyAI 等)的延迟、准确率、价格。

约束:按住说话(push-to-talk)场景——按住即说、松手要完整转写,**首字延迟与最终准确率都重要**;验收基准为**中英混合**(普通话为主夹杂英文术语);单用户可接受 API key 付费;ASR 必须是可替换适配器模块,选型不锁死架构。

产出:对比表 + 推荐路线 + 延迟预算数字(首字 ms 级目标)。

## Answer

> 调研时间:2026-10-16。所有数字均给出信源;查不到可靠来源的项标注「未查到」。注意:Pipecat 横向基准、Argmax 基准均为**英文**数据集,**中英混合(code-switching)没有公开独立基准**,文中如实区分。

### 一、三条路线对比表

| 维度 | 路线 1:macOS Speech framework | 路线 2:whisper.cpp 本地 | 路线 3:云端实时 ASR |
|---|---|---|---|
| **首字延迟(按住期间部分转写)** | SpeechAnalyzer 官方未公布 ms 数(未查到官方数字);社区实测流式结束后约 **~100ms** 出终稿段,按住期间部分转写体感 <300ms 级 | 官方 `examples/stream` 为 500ms 步进滑窗,**实操滞后 0.5–2s**(small/medium) | Deepgram nova-3 中位 **TTFS 247ms**(Pipecat,英文);AssemblyAI U-3.5 Pro 282ms;OpenAI gpt-4o-transcribe **637ms**(最慢) |
| **松手→最终转写延迟** | ~100ms 级(社区实测;官方未给数) | 全量重解码:large-v3-turbo 在 Apple Silicon **14–18× 实时** → 15s 语音约 **0.8–1.1s**;large-v3 约 7–10× 实时 | Deepgram 终稿 ~250ms(英文基准)+ 网络 RTT;OpenAI 637ms+ |
| **最终准确率(英文基准)** | SpeechTranscriber WER **14.0**(earnings22,M4 mini),介于 whisper base.en(15.2)与 small.en(12.8)之间,速度 70× 实时(Argmax 基准) | large-v3-turbo 英文 WER **6.32%** vs large-v3 7.83%(HF Open ASR Leaderboard),是三条路线里最强档 | Deepgram nova-3 **1.62%** semantic WER;AssemblyAI U-3.5 Pro **1.22%**(Pipecat,英文,云端最优) |
| **中英混合准确率(验收基准)** | SpeechTranscriber 支持 zh-CN(zh-TW/粤语),**混合准确率未查到公开基准**;旧 SFSpeechRecognizer **单请求只支持单 locale,不支持中英混合**(社区实证) | **最有证据支撑的现成方案**:原生 whisper 即可用,~10h 数据微调后达 SEAME/ASRU2019 SOTA(arXiv:2311.17382);原生(未微调)的精确 WER 未查到 | **结构性短板**:Deepgram 的 code-switching 模型(nova-3 multi 与 2026-04 新 flux-general-multi,10 语言)**均不含中文**;zh-CN 只能走单语模型,句中英文术语易丢失/音译(竞品 Soniox 口径,无独立基准);AssemblyAI streaming 原生混合仅 6 个欧洲语种,中文 streaming 支持**未查到**(99 语言仅限预录音);OpenAI 57 语言含中文、语言约束不严格(对混合是双刃剑) |
| **成本** | **免费**,无账号 | **免费**,代价是 ~1.6GB 模型盘空间 + CPU/GPU 占用 | Deepgram nova-3 流式 **$0.0048/min**($0.29/hr,新号 $200 免费额度);OpenAI gpt-4o-transcribe **$0.006/min**、mini $0.003/min;AssemblyAI ~$0.27–0.45/hr(按会话小时计) |
| **离线性** | 完全离线(语言资产需预下载,`AssetInstallationRequest`) | 完全离线(模型文件本地) | 需网络 + API key;原版还需服务端代理签发 token,自建版要自己加代理或直连 key |
| **流式成熟度** | **高**:官方原生流式 API(SpeechTranscriber live + SpeechDetector 做 VAD),Swift 一等公民 | **低–中**:官方 stream 示例自称 naive(能量阈值 VAD,`-vth ~0.6`),部分转写有幻觉/重复/拼接漂移问题,需自研分段;PTT 场景可用「按住期间部分转写 + 松手全量终稿」规避 | **高**:生产级 WebSocket 流式,端点检测/标点/ITN 齐备,是各厂商主战场 |
| **集成成本(Swift)** | 低(系统框架,零第三方依赖;macOS 26+ 才有 SpeechAnalyzer) | 中(whisper.cpp 无官方 Swift 绑定,走 CLI 进程或 C 绑定 + 模型分发/下载) | 低–中(URLSession WebSocket,但多家中文流式支持要逐家核实) |

### 二、推荐路线:本地混合(路线 1 + 路线 2 组合)

**架构:按住期间用 SpeechAnalyzer(zh-CN)出实时部分转写上屏;松手后用 whisper.cpp large-v3-turbo 对完整音频缓冲做一次全量终稿,终稿为权威文本送 LLM。**

理由(按重要性排序):

1. **中英混合是验收基准,而云端在此有结构性短板。** Deepgram 原生 code-switching 模型(nova-3 multi、flux-general-multi)均不含中文;AssemblyAI streaming 的原生混合只有 6 个欧洲语种。单语 zh 模型对句中英文术语(类名、API 名、产品名)易音译或丢失。whisper 是多语言统一模型,是三条路线里对混合输入最有证据支撑的现成方案(微调后 SOTA,原生即可用)。
2. **PTT 场景天然规避了 whisper.cpp 流式不成熟的问题。** 按住说话意味着松手时手里有完整音频缓冲,不需要真正的在线流式 ASR;「部分转写 + 松手终稿」两遍解码即可,首字上屏由 SpeechAnalyzer 免费负责。
3. **延迟达标且有量化依据。** turbo 在 Apple Silicon 14–18× 实时,15s 语音终稿 <1.1s;SpeechAnalyzer 部分转写百 ms 级。零网络依赖,无 RTT 抖动。
4. **免费 + 完全离线**,符合单用户本地代理的隐私与零运维属性;无 key 泄露面(原版正因为 token 签发才需要服务端代理)。

**决策门槛(建议落地顺序)**:先实现 SpeechAnalyzer 适配器(最省事、免费);同时自建 20–30 句典型中英混合验收句,分别跑 SpeechAnalyzer(zh-CN)、whisper.cpp turbo、Deepgram nova-3 zh-CN,算 CER/WER 择优。若 SpeechAnalyzer 自家终稿已过验收,可省掉 whisper.cpp(少 1.6GB 模型);若不过,whisper.cpp turbo 终稿兜底。

### 三、延迟预算(首字 ms 级目标)

| 预算项 | 目标 | 依据 |
|---|---|---|
| 按下 → 首个部分转写上屏 | **≤300ms** | SpeechAnalyzer 社区实测段级 ~100ms;whisper stream 模式 500ms 步进不满足此预算,故首字交给 SpeechAnalyzer |
| 松手 → 最终完整转写 | **≤1000ms**(15s 语音;10s 约 600–700ms) | turbo RTF≈0.06–0.08(14–18× 实时) |
| 松手 → LLM 开始收到文本 | ~1.0–1.2s | 上项 + 组装开销 |
| 对照:云端 Deepgram | 终稿 ~250ms(英文基准)+ 网络 RTT | 若走云端,此项可压到 ~400ms,但混合准确率风险自担 |

### 四、备选路线

- **备选 A(云端回退):Deepgram nova-3 zh-CN streaming**——若本地 CPU 占用不可接受或混合准确率反直觉地更好(未经独立验证)。$0.0048/min、英文基准 TTFS 247ms 全场最快、$200 免费额度够单用户长期用。注意:必须逐字自测中英混合;nova-3 zh-CN 于 2026-03-31 才上线,无公开中文 WER。
- **备选 B:OpenAI gpt-4o-transcribe(Realtime `intent=transcription` WS)**——57 语言含中文、对混合语言宽容(语言约束不严格),适合「松手后批量终稿」而非实时上屏:$0.006/min,但 Pipecat 实测 TTFS 637ms、semantic WER 3.06%,延迟与准确率均劣于 Deepgram/AssemblyAI,**不建议做实时主路线**。
- **不推荐**:AssemblyAI streaming(中文流式支持未查到)、SFSpeechRecognizer 旧 API 单独承担混合转写(单 locale 限制)。

### 五、信源

**Apple Speech**
- [SpeechAnalyzer 官方文档(Apple)](https://developer.apple.com/documentation/speech/speechanalyzer)
- [WWDC25 Session 277: Bring advanced speech-to-text to your app with SpeechAnalyzer](https://developer.apple.com/videos/play/wwdc2025/277)
- [addpipe: A Quick Look at Apple's SpeechAnalyzer API(首发 10 语言含 zh-CN/zh-TW/粤语)](https://blog.addpipe.com/apple-speechanalyzer-api)
- [Argmax: Apple SpeechAnalyzer 与 WhisperKit/Whisper 基准(M4 mini,WER 14.0 / 70× 实时)](https://www.argmaxinc.com/blog/apple-and-argmax)
- [SpeechTranscriber 流式 ~100ms 出终稿(社区实测,Medium)](https://medium.com/@itsuki.enjoy/swift-speechtranscriber-support-multi-language-without-manual-locale-switching-b626b547bd74)
- [SFSpeechRecognizer 单 locale 不支持中英混合(Reddit 实证)](https://www.reddit.com/r/macapps/comments/1vzp42h/need_advice_how_to_handle_realtime_englishchinese)
- [requiresOnDeviceRecognition(Apple 文档:on-device 可能精度更低)](https://developer.apple.com/documentation/speech/sfspeechrecognitionrequest/requiresondevicerecognition)

**whisper.cpp**
- [whisper.cpp examples/stream README(500ms 步进、能量 VAD、naive 定位)](https://github.com/ggml-org/whisper.cpp/blob/master/examples/stream/README.md)
- [PromptQuorum:Apple Silicon Whisper Metal 基准(large-v3 7–10×、turbo 14–18× 实时、流式滞后 0.5–2s)](https://www.promptquorum.com/local-llms/apple-silicon-whisper-metal-benchmark)
- [whisper.cpp vs faster-whisper 2026 对比(M3/M5 数据)](https://www.promptquorum.com/power-local-llm/local-whisper-stt-comparison-2026)
- [whispernotes:large-v3-turbo 5× faster on Mac(WER 6.32% vs 7.83%)](https://whispernotes.app/blog/introducing-whisper-large-v3-turbo)
- [arXiv:2311.17382:Whisper 适配中英 code-switch(SEAME/ASRU2019,微调后 SOTA)](https://arxiv.org/html/2311.17382v1)

**云端实时 ASR**
- [Pipecat STT Benchmark(24 模型 TTFS × semantic WER,英文数据集;Deepgram 247ms/1.62%、AssemblyAI 282ms/1.22%、OpenAI 637ms/3.06%)](https://www.pipecat.ai/benchmarks/speech-to-text)
- [Deepgram 定价页(nova-3 流式 $0.0048/min、$200 免费额度)](https://deepgram.com/pricing)
- [Deepgram changelog 2026-03-31:nova-3 新增 zh-CN 等语言](https://developers.deepgram.com/changelog/2026/3/31)
- [Deepgram Multilingual Codeswitching 文档(flux-general-multi 原生混合)](https://developers.deepgram.com/docs/multilingual-code-switching)
- [LiveKit 社区:Deepgram multi 模式不含中文的澄清](https://community.livekit.io/t/docs-clarify-which-languages-multi-mode-supports-for-deepgram-models/1850)
- [SiliconANGLE:Flux 多语言 10 语种上线(无中文)](https://siliconangle.com/2026/04/29/deepgram-expands-flux-10-languages-mid-call-switching-voice-agents)
- [OpenAI 官方定价(gpt-4o-transcribe $0.006/min、mini $0.003/min)](https://developers.openai.com/api/docs/pricing)
- [OpenAI Realtime Transcription 指南](https://developers.openai.com/api/docs/guides/realtime-transcription)
- [AssemblyAI streaming 模型选择文档(原生混合 6 语种,无中文)](https://www.assemblyai.com/docs/streaming/select-the-speech-model)
- [Soniox:为什么多数云端 ASR 在 code-switching 上失效](https://soniox.com/wiki/code-switching-speech-recognition)


---
**增量更新(2026-10-20)**:混合准确率已有本地实证(SpeechAnalyzer zh-CN 英文/混合句错率 22%–100%),sherpa-onnx 家族(NemoNoise 生产验证)成为新首选路线,whisper.cpp 集成成本上修,Apple 出 DictationTranscriber 听写专用模块。详见 [`research/02-asr-porting-plan.md`](../research/02-asr-porting-plan.md) §⑤。
