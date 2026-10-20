# 02 ASR 移植方案调研(NemoNoise 考古 + 生态 + 引擎现状)

Type: research
调研时间:2026-10-20(后台代理,方法见文末信源)。**归档注(主线程)**:报告完成后工单 03 落地(终稿段更名 `FinalDraftTranscribing`、默认直通 `SystemFinalDraft`),文中涉及该缝的引用已同步更新,其余保持代理原文。

## ① 结论先行

**推荐排序(移植进 Vela `Transcribing` 适配器):**

| 排序 | 路线 | 一句话理由 |
|---|---|---|
| **1** | **移植 NemoNoise 的 sherpa-onnx 管道,双段改双引擎:实时段 = Paraformer streaming 中英双语,终稿段 = SenseVoice(或 Qwen3-ASR)整段重解码** | 中英混合是 Paraformer-bilingual 的训练目标本身;全部 Swift 集成零件(含 xcframework、C-API wrapper、模型下载器)在 NemoNoise 已写好且经生产验证,契约与 Vela 几乎一一对应,2–3 人日可跑通 |
| **1-CML** | **CoreML 纯 Swift 栈(本地库补充考古后新增,终稿段并列首选):终稿 = Qwen3-ASR 0.6B/1.7B CoreML-INT8(HF 现成转换,tinycast 生产在用),零件参考 tinycast 四件套或 FluidAudio SwiftPM 包** | 零 C++/onnxruntime、SwiftPM 原生、可上 ANE;Qwen3 = 30 语言 + 22 方言 + prompt 式热词(工单 07 对口);模型经 HF API + LFS 校验和分发。实时段仍需流式方案(Paraformer 或 Apple)。AGPL/license 注意事项见 §⑦ | 
| **2** | **低成本过渡:保留 SpeechAnalyzer 实时段,在终稿段缝(`FinalDraftTranscribing`,工单 03 已留位)装 SenseVoice 终稿(SherpaFinalizer)** | 0.5–1 人日,终稿混合质量立涨(待自测),实时段风险为零;与 1-CML 二选一(同一道缝,先到先用) |
| 2.5 | **对照实验(与路线 1/2 并行):实时段换 Apple `DictationTranscriber`(听写专用模块,preset `.phrase`/`.progressiveShortDictation`)+ `SFSpeechLanguageModel` 定制词表** | SDK 27 一手源确认 API 存在;这是工单 06(模块择优)与工单 07(热词)的官方免费通道,半天到 1 天可出结论 |
| **3** | whisper.cpp large-v3-turbo 终稿(10-16 文档原主推) | 引擎仍强,但相比 SenseVoice:模型 1.6GB vs 228MB、无真热词、中文标点/ITN 弱、Swift 无官方绑定(bindings 只有 go/java/js/ruby),集成成本反而最高 |
| 4 | 云端实时 | 10-16 已排除(混合结构性短板),维持 |

关键判断:**延迟不是问题,混合准确率才是**。10-20 冒烟显示 SpeechAnalyzer 首字中位 45ms、终稿中位 41ms(远优于 ≤300ms/≤1s 预算),但英文/混合句错率 22%–100%。所以移植的重心是换识别内核,不是换流式架构;Vela 的 `HybridTranscriber` 两段式编排可以原样保留。

## ② NemoNoise 源码考古(一手)

仓库:`~/Documents/Learn/macos/NemoNoise/`。架构 = `AudioSource → ASREngine → [PostProcessor] → Sink`(`docs/architecture.md:3`)。

### 2.1 引擎与运行时:是 sherpa-onnx C API,不是 FunASR/子进程

- 运行时 = **sherpa-onnx C API 静态链接**:`NemoNoise/Resources/sherpa-onnx.xcframework/macos-arm64_x86_64/` 内 `libsherpa-onnx.a`(20.4MB)+ `libonnxruntime.a`(65MB),单 macos-arm64_x86_64 切片,**二进制直接提交进仓**。集成方式 = bridging header(`Resources/SherpaOnnx-Bridging-Header.h`,pbxproj:402)+ `HEADER_SEARCH_PATHS`(pbxproj:373)。无 SwiftPM、无子进程。自带 c-api.h 含 Qwen3-ASR 配置(c-api.h:998–1021),说明构建快照是 2026 年版(≥Qwen3 支持);上游最新 release v1.13.8(2026-09-10,gh api)。
- 四个引擎(`Services/ASR/ASREngineFactory.swift:22-58`,用户可选):**SenseVoice(默认) / Paraformer streaming / Qwen3-ASR 0.6B / Apple Speech(兜底)**。

### 2.2 流式 vs 整段:三种模式并存

`ASREngine` 协议 = `feedChunk()/finish()/reset()/markBoundary()` + `isStreaming`/`emitsPunctuation`(`Services/ASR/ASREngine.swift:3-33`)。

| 引擎 | 模式 | 部分结果怎么出 | 终稿怎么出 |
|---|---|---|---|
| **ParaformerStreamingEngine** | 真流式 | `SherpaOnlineRecognizer.feed()` 每块回当前 partial 文本;endpoint 检测(rule1=2.4s/rule2=1.2s/rule3=20s,`SherpaOnnxWrapper.swift:150-153`)(`ParaformerStreamingEngine.swift:24-31`) | `finalize()`:**补 500ms 静音垫**再 InputFinished——否则流式 decoder 吐不出最后 1–2 个字(`SherpaOnnxWrapper.swift:182-201`,注释详述右上下文问题) |
| **SherpaASREngine(SenseVoice)** | 整段+伪流式 | 累积整段 buffer,**每新增 ≥1s 音频就全量重解码**出 partial(`SherpaASREngine.swift:26-45`);`use_itn=1` 自带标点(emitsPunctuation=true) | `finish()` 全量解码一次(`:47-59`) |
| **Qwen3ASREngine** | 纯整段 | 只累音,partial 恒空(`Qwen3ASREngine.swift:37-41`);注释明确「**LLM-style 解码,not real-time**——用户松手等结果」(`:3-7`) | `finish()` 一次解码(`:43-55`) |
| **VADSegmentingEngine** | 装饰器 | 把整段引擎包成伪流式:Silero VAD 512 采样(32ms)窗 → 分段 → 每段经 inner 引擎解码,段级 isFinal(`VADSegmentingEngine.swift:21-66`) | flush 尾段(`:59-66`) |

**延迟埋点**:有(运行时 LogService 打 `init duration` 与每次 `Decode duration`),但**文档/仓库内没有留存任何书面延迟数字**——未查到,需在 Vela 侧自测(见 §6)。

### 2.3 模型文件(HF csukuangfj / GitHub asr-models 发行包,运行时下载)

`Services/ModelManagement/ModelManager.swift:56-120`,装到 `~/Library/Application Support/NemoNoise/models/`(`:136-139`)。本机实装:punctuation(294,372,519 字节 ≈ 281MB,descriptor 标「~70MB」**是错的/过时**)+ silero-vad(644KB);其余三个未下载。

| 模型 | 文件 | 体积 | 说明 |
|---|---|---|---|
| SenseVoiceSmall int8 | model.int8.onnx + tokens.txt | 下载 ~230MB(官方页 int8 ~228MB) | zh/en/ja/ko/yue 五语,use_itn=1 自带标点 |
| Paraformer streaming 双语 | encoder.int8.onnx(165MB)+ decoder.int8.onnx(72MB)+ tokens | 下载 ~240MB | zh+en 真流式;HF 仓库 license=apache-2.0 |
| CT-Transformer 标点 | model.onnx | **实测 281MB** | zh+en 双语,给 Paraformer 补标点 |
| Qwen3-ASR 0.6B int8 | conv_frontend + encoder + decoder + tokenizer | 下载 ~940MB,解压 ~1.5GB | `sherpa-onnx-qwen3-asr-0.6B-int8-2026-03-25.tar.bz2`(k2-fsa asr-models release) |
| Silero VAD | silero_vad.onnx | 640KB | 32ms 窗 VAD |

### 2.4 热词、标点、中英混合(工单 07 直接相关)

- **热词:`UserLexicon`**(`Services/ASR/UserLexicon.swift:14-49`)存 `{term, weight}`;**只对 Qwen3 生效**——`biasStrings()` 逗号拼接进 `SherpaQwen3Recognizer` 的 `config.hotwords`(`SherpaOnnxWrapper.swift:272`,`Qwen3ASREngine.swift:28`)。weight 字段注释明说是「**为 deferred 的 Paraformer hotwords_score 阶段预留**」(`UserLexicon.swift:10-11`)——因为 **sherpa-onnx 的 Aho-Corasick 热词偏置只支持 transducer 模型,Paraformer 不支持**(官方文档原话 "Only transducer models support hotwords in sherpa-onnx",https://k2-fsa.github.io/sherpa/onnx/hotwords/index.html)。C-API 侧在线识别器确有 `hotwords_file/hotwords_score/hotwords_buf` 与每流热词 API(`c-api.h:361-379, 512-514`)——**对 streaming Zipformer 双语模型可用**(见 §4)。
- 标点:SenseVoice/Qwen3 自带(`emitsPunctuation=true`,注释警告再跑 CT-Transformer 会出「。。」双标点,`ASREngine.swift:5-12`);**Paraformer 流式需要 CT-Transformer 后处理**(281MB 额外模型)。PunctuationProcessor 在 `Services/PostProcessors/PunctuationProcessor.swift`。
- 中英混合:无专门代码——混合能力来自模型本身(Paraformer bilingual zh-en、SenseVoice 五语)。无混合测试语料/数字。

### 2.5 移植进 Vela 的具体路径

**契约对照**(Vela `Sources/Transcriber/PublicAPI.swift:13-19` + `HybridTranscriber.swift:45-48,106-129`;终稿段缝 = 工单 03 后的 `FinalDraft.swift`):

- NemoNoise `ASREngine.feedChunk/finish` ≈ Vela `RealtimeTranscribingEngine.beginSession/endSession`(partial 流);NemoNoise 整段 decode ≈ Vela `FinalDraftTranscribing.finalize(recording:realtimeTail:systemFinalization:)`(第一版已装 `SystemFinalDraft` 直通)。**映射是干净的,Vela 编排层零改动。**

**可直接搬(改少量依赖):**
1. `sherpa-onnx.xcframework`(85MB,整目录拷贝)+ bridging header + HEADER_SEARCH_PATHS 配置法;
2. `SherpaOnnxWrapper.swift` 全文件(去 `LogService` 换 Vela 日志;含离线/在线/Qwen3/标点四类 wrapper);
3. `ParaformerStreamingEngine.swift` / `SherpaASREngine.swift` 逻辑(作为新 `SherpaRealtimeEngine` 的内核);
4. `VADSegmentingEngine` + `SileroSpeechDetector` + `VADSegmenter`(若要 SenseVoice 伪流式实时段);
5. `ModelManager.swift`(换 baseDir 为 Vela 容器,描述符裁剪);
6. `UserLexicon.swift`(热词,工单 07)。

**要新写(契约适配层):**
- `SherpaRealtimeEngine: RealtimeTranscribingEngine`(把 feedChunk 循环接进 Vela 的 AudioIn 16k 流,partial → AsyncStream<PartialTranscript>,endSession 时 500ms 静音垫 + finalize),约 150–250 行;
- `SherpaFinalizer: FinalDraftTranscribing`(整段 PCM → SenseVoice/Qwen3 decode),约 80–120 行。

**工作量:路线 1(双引擎)约 2–3 人日跑通 + 1–2 人日基线;路线 2(仅终稿)0.5–1 人日。** 评估零成本:`ASRBaselineRunner` 已支持注册多模块同语料对比(`Sources/Transcriber/ASRBaselineRunner.swift:12-16, 55-74`),把新引擎注册成第二个 Module 即可复用 10-20 冒烟语料出同口径数字。

## ③ macOS 语音应用生态(腿 2)

| 应用 | 引擎 | 本地/云 | 混合/中文 | 开源 & license |
|---|---|---|---|---|
| **Wispr Flow** | 自研「context-aware personalized ASR」 | **云**(官方工程博客自述) | 产品级混合体验好(定位如此),无公开数字 | 闭源 |
| **superwhisper** | 本地 Whisper 多档模型(也有 API 档) | 本地为主 | 混合表现社区口碑一般,无基准 | 闭源,~$8.49/月或免费档 |
| **MacWhisper**(Goodsnooze/Jordi Bruin) | whisper.cpp;2026 年新增 **Parakeet 与 Qwen 模型选项** | 本地 | 未查到混合基准 | 闭源 |
| **VoiceInk** | whisper.cpp(另经 FluidAudio 提供 Parakeet 选项);有 **Personal Dictionary**(用户词表) | 本地 | 未查到混合基准 | **开源 GPL-3**,github.com/beingpax/VoiceInk,一次性 $29–39.99 |
| **Aiko** | 本地 Whisper(曾用 large-v2) | 本地 | 未查到 | 闭源(未查到开源仓库;开发者信息未能核实) |
| **mrmr** | 未查到引擎细节;语音代理 + 系统级听写(~60 语言) | 未查到 | 未查到 | 闭源(getmrmr.com,未找到 GitHub) |
| **Aqua Voice** | 自研 **Avalon** 模型 | 云 | 长句/技术词口碑好,无公开数字 | 闭源 |
| **Tactiq** | 会议转写(Chrome 扩展),非听写工具 | 云 | 未查到 | 闭源 |

生态结论:听写类应用的本地引擎事实标准是 **whisper.cpp**(superwhisper/VoiceInk/MacWhisper),云高端(Wispr/Aqua)走自研个性化 ASR;**2026 年新趋势是 Parakeet/Qwen 进入 Mac 听写应用**(MacWhisper、VoiceInk-FluidAudio)。没有任何主流 Mac 听写应用公开使用 Paraformer/SenseVoice——NemoNoise 是差异化路线,无现成生态参照,但也意味着无「别人踩过的坑」记录。开源可参照架构:**VoiceInk(GPL-3,whisper.cpp 集成 + Personal Dictionary 热词形态)**;sherpa-onnx 官方 `swift-api-examples/` 有 24 个 Swift 示例(含 `qwen3-asr.swift`、`moonshine-v2-asr.swift`、`decode-file-t-one-streaming.swift`,gh api 实查)。

## ④ 开源 ASR 引擎对比(2026-10,腿 3)

| 引擎/模型 | 流式 | Apple Silicon 速度 | 中英混合证据 | 热词 | Swift/macOS 集成 | License |
|---|---|---|---|---|---|---|
| **sherpa-onnx + Paraformer-streaming-zh-en** | **真流式**(chunk decoder + endpoint) | 未查到 M 系实测(桌面 CPU 级推理,CPU provider/2 线程,NemoNoise 实跑可用) | **训练目标即 zh+en 双语**;无公开混合 CER,需自测 | ❌(sherpa 热词仅 transducer) | **NemoNoise 已验证**(xcframework + C API);官方 Swift 示例 | 运行时 Apache-2.0;模型 HF apache-2.0;~240MB int8 |
| **sherpa-onnx + SenseVoiceSmall int8** | ❌(VAD 分段伪流式) | 官方 RTF 0.09–0.13(桌面 CPU,int8) | 五语统一模型 zh/en/ja/ko/yue;混合无独立公开基准 | ❌ | 同上,NemoNoise 已验证 | Apache-2.0;~228MB int8 |
| **sherpa-onnx + streaming Zipformer 双语 zh-en** | **真流式** | 未查到 | zh+en 双语训练(2023-02 模型,较老) | ✅ **唯一流式+热词组合**(hotwords_buf/每流 API,需 modified_beam_search + BPE) | 同上;swift-api-examples 有流式示例 | Apache-2.0;int8 ≈ 205MB(encoder 182 + decoder 13 + joiner 3 + state 6.4) |
| **sherpa-onnx + Qwen3-ASR 0.6B int8** | ❌(LLM 解码一次出) | **未查到**;NemoNoise 注释:「非实时,松手等结果」 | **官方:30 语言 + 22 中文方言,面向多语言/混合(阿里 2026-01-28 开源)** | ✅ **prompt 式热词(config.hotwords),NemoNoise 生产在用** | NemoNoise 已验证 | 模型随 k2-fsa 发行包;体积最大(~940MB 下载/1.5GB 解压) |
| **whisper.cpp(large-v3-turbo)** | 官方 stream 示例仍为 naive 滑窗(500ms 步进) | large-v3 ≈10× 实时(M5 Pro Metal),turbo 再快 3–5×;RTF ≈0.02–0.03 | 多语言统一模型;微调后 SEAME SOTA(10-16 已引);原生混合 CER 未查到 | ❌(仅 initial prompt 伪偏置) | **无官方 Swift binding**(bindings 仅 go/java/js/ruby,gh api 实查);需 `build-xcframework.sh` 自建 C API | MIT;turbo ~1.6GB |
| **WhisperKit / argmax-oss-swift** | 有实时 API(非流式滑窗) | Apple Silicon/ANE 深度优化(Argmax 前 ANE 工程师) | 同 Whisper 模型 | ❌ | **SwiftPM 一等公民**,MIT | MIT;模型同 Whisper |
| **mlx 生态(mlx-examples/whisper、parakeet-mlx、mlx-audio)** | 研究级(Lightning-SimulWhisper 等) | parakeet-mlx M2 上 **37× 实时** | Parakeet/Whisper 均英文为主;mlx-whisper 中文可用,混合未查到 | ❌ | Python 为主;Swift 侧靠 mlx-swift/`speech-swift` 社区包,成熟度低 | MIT(Apache/MIT 各项目) |
| **moonshine v2** | ✅ 原生流式设计(arXiv:2602.12241,滑窗注意力) | 边缘设备定位,tiny/base 档 | **英文 only**——直接排除 | ❌ | sherpa-onnx 支持(`moonshine-v2-asr.swift` 示例) | 仓库/权重 license 未核实 |
| **NVIDIA Parakeet TDT v3** | 研究流式(arXiv:2604.14493,ONNX Runtime 端侧) | 0.6B,v3 英文 SOTA 宣称;mlx 37× | **英文 only(v2/v3/Ultra 均无中文)**——排除 | NeMo 工具链有 contextual biasing,端侧未查到 | sherpa-onnx 可跑(v2 int8);CoreML/ANE 有社区指南 | NVIDIA 模型 license(未逐字核实) |

**Apple SpeechAnalyzer 听写 vs 通用模块(工单 06,一手源)**:macOS 27 SDK swiftinterface 确认 Speech 框架有**两个转写模块**:`SpeechTranscriber`(通用,10-16 已知)+ **`DictationTranscriber`**(`@available(anyAppleOS 26,*)`,swiftinterface:69-166):
- Preset:`.phrase`(短语无标点)/ `.shortDictation` / `.progressiveShortDictation`(渐进式约 1 分钟内)/ `.longDictation` / `.progressiveLongDictation` / `.timeIndexedLongDictation`(:74-79);
- `ContentHint`:`shortForm` / `farField` / `atypicalSpeech` / **`customizedLanguage(modelConfiguration: SFSpeechLanguageModel.Configuration)`(:95)= 官方定制词表/热词通道**;
- `TranscriptionOption`:`punctuation`/`emoji`/`etiquetteReplacements`;`ReportingOption`:`volatileResults`/`alternativeTranscriptions`/`frequentFinalization`(无 SpeechTranscriber 的 `fastResults`);
- 同样有 `results: AsyncSequence<Result>` 流式接口(:164-166),与 Vela 现有 `SpeechAnalyzerEngine` 的接法同构——**换模块只需改构造参数与 preset,半天级实验**。Apple 官方 Preset 文档:https://developer.apple.com/documentation/speech/dictationtranscriber/preset ;社区实测(日语听写项目 nobetsu):Dictation+frequentFinalization 中间结果 0.16–0.38s、定稿 0.42–0.86s(pochanglab.com,单项目口径,仅供参考)。

## ⑤ 对 10-16 选型文档(`issues/02-asr-selection.md`)的增量更新

1. **「SpeechAnalyzer 混合准确率未查到」→ 已有本地实证,不达标。** 2026-10-20 冒烟(语料+口径见 `ASRBaselineRunner.swift`):中文句错率 0%,**英文/混合句 22%–100%**(zh-CN 引擎特性);首字中位 45ms、终稿中位 41ms。→ 10-16 的延迟判断(百 ms 级)成立且余量巨大;准确率判断现在有了数据:必须换内核或加终稿重解码。
2. **10-16 完全未覆盖 sherpa-onnx 家族(当时只比了 Speech/whisper.cpp/云)。** 本机 NemoNoise 已把它做成生产级 macOS Swift 集成,Paraformer-streaming-zh-en 与 SenseVoice 是「中英混合 + 本地 + 免费」约束下证据结构最好的现成方案,且集成成本低于 whisper.cpp。
3. **whisper.cpp 集成成本被低估。** 10-16 写「中(C 绑定 + 模型分发)」;实查 master 分支无 Swift binding(bindings/ 仅 go/java/javascript/ruby),Swift 侧要走 `build-xcframework.sh` 自建 + 手写 C 桥(与 sherpa-onnx 同等工作量,但没有现成 wrapper 可抄)。另:whisper 中文标点/ITN 弱、无真热词,对工单 07 不利。
4. **Apple 侧新 API:DictationTranscriber**(10-16 只知道 SpeechTranscriber)。听写专用 preset + `frequentFinalization` + `SFSpeechLanguageModel` 定制词表,是工单 06/07 的零依赖实验路径(§4)。
5. **2025–2026 新秀入场但与验收基准错位**:Parakeet v3(英文 SOTA,无中文)、moonshine v2(原生流式,英文 only)、Qwen3-ASR-0.6B(**多语言+中文方言+混合定位,prompt 热词,sherpa-onnx 已支持**——是终稿段/热词的有力候选,代价是 1.5GB 与非实时解码)。
6. **热词格局澄清(工单 07)**:sherpa-onnx Aho-Corasick 偏置**仅 transducer**(Paraformer/SenseVoice 无份,官方文档明示);Qwen3-ASR prompt 式热词可用(NemoNoise 在用);Apple 走 SFSpeechLanguageModel;whisper 只有 initial prompt。**若热词优先级高,流式段唯一解是 streaming Zipformer 双语,或「Paraformer 流式 + Qwen3 终稿热词」组合。**
7. **云端路线结论不变**,不重述。

## ⑥ 各路线移植工作量与风险

| 路线 | 工作量 | 主要风险 |
|---|---|---|
| **A. Paraformer 流式实时段 + SenseVoice 终稿(推荐)** | 2–3 人日集成 + 1–2 人日基线 | ① 流式 partial **无标点**(需 281MB CT-Transformer 或接受部分结果裸文本、终稿才补);② 混合句质量只有「训练目标对口」的间接证据,**必须先用 ASRBaselineRunner 自测**(语料现成);③ 模型分发 ~470MB(240+228),首启下载体验;④ xcframework 85MB 进仓(或迁 LFS/按需下发);⑤ NemoNoise xcframework 快照偏旧(v≤1.13.8),升级需重编 |
| A' 变体:流式段换 **Zipformer 双语**(热词+流式) | +0.5 人日 | 2023 老模型,准确率大概率低于 Paraformer;热词增益需实测 |
| **B. SpeechAnalyzer 实时段 + SenseVoice 终稿** | 0.5–1 人日 | 只救终稿;按住期间 partial 仍是 zh-CN 口音英文;终稿与实时末值差异大时会「跳变」 |
| **B'. DictationTranscriber 对照实验** | 0.5–1 人日 | zh-CN 下混合改善无先验(未查到任何公开数据);SFSpeechLanguageModel 词表格式/效果待验证 |
| **C. whisper.cpp turbo 终稿** | 3–5 人日(自建 xcframework + C 桥 + 模型分发) | 1.6GB 分发;中文标点弱;无真热词;与 A 相比无混合优势证据 |
| D. Qwen3-ASR 做终稿(A 的加强件) | +1 人日 | 1.5GB + LLM 解码「非实时」(NemoNoise 注释)——**≤1s 终稿预算大概率超**,需实测;适合做「热词兜底第二终稿」或离线精修,不适合主终稿 |

**建议执行顺序**:先 B'(0.5 天,Apple 免费期权)→ 再 A 的最小切片 B(SenseVoice 终稿,1 天)→ 并行注册 A 全量进 ASRBaselineRunner,用同一冒烟语料出三模块对照表(数字出来后再定 A' / D 是否加码)。

### 信源清单(一手优先)

**本地源码/SDK**:`~/Documents/Learn/macos/NemoNoise/NemoNoise/Services/ASR/*`(ASREngine.swift:3-33、SherpaASREngine.swift:26-59、ParaformerStreamingEngine.swift:24-44、Qwen3ASREngine.swift:3-55、SherpaOnnxWrapper.swift:13-366、ASREngineFactory.swift:22-58、UserLexicon.swift:10-48、VADSegmentingEngine.swift:21-88);`ModelManagement/ModelManager.swift:56-139`;`Resources/sherpa-onnx.xcframework/.../c-api.h:361-379,498-514,998-1021`;`docs/architecture.md`;Vela `Sources/Transcriber/`(PublicAPI.swift:13-19、HybridTranscriber.swift:45-129、SpeechAnalyzerEngine.swift:169-175、FinalDraft.swift、ASRBaselineRunner.swift:12-74);MacOSX27.0 SDK `Speech.swiftmodule/arm64e-apple-macos.swiftinterface:69-166`(DictationTranscriber)。
**官方/一手网络**:[sherpa-onnx hotwords 文档](https://k2-fsa.github.io/sherpa/onnx/hotwords/index.html)(transducer-only);[SenseVoice 预训练页](https://k2-fsa.github.io/sherpa/onnx/sense-voice/pretrained.html)(228MB/RTF);[Paraformer-bilingual-zh-en HF](https://huggingface.co/csukuangfj/sherpa-onnx-streaming-paraformer-bilingual-zh-en/tree/main)(apache-2.0/165+72MB int8);[Zipformer-bilingual-zh-en HF](https://huggingface.co/csukuangfj/sherpa-onnx-streaming-zipformer-bilingual-zh-en-2023-02-20/tree/main);[sherpa-onnx releases](https://github.com/k2-fsa/sherpa-onnx/releases)(v1.13.8, 2026-09-10);[Qwen3-ASR 官方博客](https://qwen.ai/blog?id=qwen3asr)(30 语言+22 方言)及 [sherpa-onnx #3535](https://github.com/k2-fsa/sherpa-onnx/issues/3535)、[#3110](https://github.com/k2-fsa/sherpa-onnx/issues/3110);[Apple DictationTranscriber.Preset 文档](https://developer.apple.com/documentation/speech/dictationtranscriber/preset);whisper.cpp 仓库实查(bindings 无 Swift,gh api)。
**二手(仅定位/生态)**:[Wispr Flow 工程博客](https://wisprflow.ai/post/technical-challenges)(云+自研 ASR);[getvoibe: SuperWhisper vs VoiceInk](https://www.getvoibe.com/resources/superwhisper-vs-voiceink);[freevoicereader: 2026 Mac 听写](https://www.freevoicereader.com/blog/best-ai-dictation-mac-2026-macwhisper-vs-superwhisper);[macwhisper.com](https://www.macwhisper.com)(Parakeet/Qwen 选项);[VoiceInk GitHub](https://github.com/beingpax/VoiceInk)(GPL-3);[getmrmr.com/faq](https://getmrmr.com/faq);[usevoicy: Aqua vs Wispr](https://usevoicy.com/comparisons/aqua-voice-vs-wispr-flow);[promptquorum: Apple Silicon Whisper 基准](https://www.promptquorum.com/power-local-llm/local-whisper-stt-comparison-2026);[parakeet-mlx](https://github.com/senstella/parakeet-mlx)(M2 37×);[moonshine v2 论文 arXiv:2602.12241](https://arxiv.org/abs/2602.12241);[Parakeet 流式端侧 arXiv:2604.14493](https://arxiv.org/html/2604.14493v2);[openwhispr: Parakeet vs Whisper vs Nemotron](https://openwhispr.com/blog/parakeet-vs-whisper-vs-nemotron);[Forasoft: 2026 iOS 语音识别](https://www.forasoft.com/blog/article/speech-recognition-with-neural-networks-on-ios-1621);[nobetsu 日语听写实测](https://pochanglab.com/en/blog/nobetsu-japanese-dictation-ime-bypass)。

---

**待办事实核查(归档时保留)**:① NemoNoise 的 ModelManager 标点模型体积标注(~70MB)与实际(281MB)不一致,移植时应修正;② Paraformer/SenseVoice/Qwen3 在 M 系芯片的 RTF 无任何书面数字,移植后第一件事就是用 `--selftest asr-baseline` 多模块注册跑同语料补齐。

## ⑦ 本地开源库补充考古(2026-10-20 晚,用户指正后补)

初版报告只考古了 NemoNoise,漏了 `~/Documents/Learn/macos/` 下的其他克隆仓。全目录扫描 ASR 痕迹(whisper/sherpa/Speech 框架/转写关键词)后,真正有语音管线的开源库如下;其余命中(DynamicNotch、Atoll、vorssaint-utils、tungsten-edge、NemoNotch)只是音量/路由/麦克风监听,非 ASR。

| 仓库 | License | ASR 方案 | 对 Vela 的价值 |
|---|---|---|---|
| **tinycast**(abue-ammar/tinycast) | **AGPL-3.0** | **纯 CoreML + Swift,零第三方依赖**:Qwen3-ASR 0.6B/1.7B **CoreML-INT8**(HF `UniMocha/Qwen3-ASR-*-CoreML-INT8`)+ Parakeet Ultra/Redux CoreML(HF `FluidInference/*-coreml`);手写 BPE 分词器、Mel 频谱、KV-cache 解码循环(`DictationTensor/Mel/Tokenizer/QwenRecognizer`);采集走 AVCaptureAudioDataOutput,按住-松手**整段批处理**(15s/30s 窗口分块,无流式 partial);推理隔离在 Helper 子进程(`checkParent`);模型下载器走 HF tree API + LFS oid 校验和 + pin revision + 原子落盘 | **高**:证明 Qwen3-ASR 可以完全不碰 sherpa/onnxruntime/C++ 直接进 Swift 工程;四件套与下载器是现成参照;语言表含 zh/yue,`language` prompt 引导 |
| **osaurus**(osaurus-ai/osaurus) | **MIT** | **FluidAudio SwiftPM 包**(`FluidInference/FluidAudio`,0.14.x)管 Parakeet CoreML 模型下载与识别 | 中:**已核(2026-10-20 晚):Apache-2.0**,SwiftPM 包,CoreML/ANE——提供 SenseVoice/Paraformer(普通话)、Parakeet(25 欧洲语+日语)、`SlidingWindowAsrManager` 滑窗流式、Silero VAD、说话人分离、TTS、HF 模型自动下载 + ITN 后处理;**无单模型中英混合**(英文 Parakeet 与中文 SenseVoice/Paraformer 是不同模型)。**比 tinycast 更干净的 CoreML 集成路径**(无 AGPL、无自写四件套),但不含 Qwen3 |
| **FlowDown**(Lakr233/FlowDown) | AGPL-3.0 | `SFSpeechRecognizer`(Apple 旧 API,locale 单语) | 低:与我们现有引擎同族,无移植增量 |
| **NemoNoise**(用户自有) | — | sherpa-onnx C API(§② 已详查) | 主推荐路线的零件来源 |

**License 注意(重要)**:tinycast 与 FlowDown 均为 **AGPL-3.0**——Vela 目前单机自用不分发,义务不触发;但**直接拷贝其源文件会让 Vela 在未来开源/分发时染上 AGPL**。干净做法:tinycast 的 Tensor/Mel/Tokenizer/Recognizer 四件套**读思路自己写**(算法与架构不受版权保护,表达受),或改用 MIT 的 FluidAudio / 与 NemoNoise 同源的 sherpa 路线;模型仓 `UniMocha/*` 与 `FluidInference/*` 的模型 license 移植前另核。

**对推荐的影响**:终稿段多了一条与 sherpa 路线**并列的 CoreML 路线**(1-CML)——不引 C++ 依赖、热词走 Qwen3 prompt、模型分发体验好;代价是 Qwen3 非实时(LLM 解码,只适合终稿段,实测延迟待跑分)且无公开 M 系 RTF 数字( tinycast 产品在用 = 可用性背书,数字仍需 `--selftest asr-baseline` 自测)。实时段结论不变:Paraformer 流式(sherpa)或 Apple DictationTranscriber(B' 实验)。两条终稿路线在同一道 `FinalDraftTranscribing` 缝上二选一,可各自注册进跑分器同语料对比后再定。

**信源**:本地仓 `~/Documents/Learn/macos/`——tinycast:`Tinycast/Features/Dictation/{Helper/DictationTensor.swift, Helper/ParakeetRecognizer.swift, Helper/QwenRecognizer.swift, Helper/DictationTokenizer.swift, Helper/DictationMel.swift, Model/DictationModel.swift:80-100(仓库名/revision), Model/DictationLanguage.swift(含 zh/yue), Service/DictationModelDownloader.swift:17,75-100(HF API+校验和), Service/DictationCapture.swift(AVCapture 批采集)}`、README(AGPL/Swift 6/零依赖);osaurus:`Packages/OsaurusCore/Package.swift:305-458`、`Managers/Model/SpeechModelManager.swift`(FluidAudio);FlowDown:`Interface/RichEditor/SimpleSpeech/SimpleSpeechController+Task.swift:49-91`(SFSpeechRecognizer)。
