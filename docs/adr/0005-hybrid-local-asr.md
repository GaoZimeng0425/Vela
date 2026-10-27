# ADR-0005:ASR = 本地混合(SpeechAnalyzer 实时上屏 + whisper.cpp 终稿重解码)

- 状态:已接受(2026-10-16,票 02);2026-10-20 修订(工单 03,见文末)
- 关联:调研 `.scratch/voiceos-v1/research/`(目录已于 ab0dd99 删除,见 git 历史)(ASR 候选矩阵)

## 背景

验收基准是**中英混合语音**。云端 code-switching 强的模型均不含中文或不可用;纯本地 whisper 中英混合可接受但流式延迟差;macOS 新 SpeechAnalyzer(Speech framework 新 API)支持 zh-CN 近实时流式但终稿准确率弱于大模型。

## 决策

本地混合两段式,藏在统一 `Transcriber` 适配器后:

1. **按住说话期间**:SpeechAnalyzer(zh-CN)流式识别,**实时上屏**部分结果(首字 ≤300ms 体验目标);
2. **松手**:whisper.cpp **large-v3-turbo** 对整段音频全量重解码,得到终稿,**替换**实时上屏的部分结果(终稿 ≤1s 目标)。

两段都不依赖网络;音频由统一录音管道供给两消费者。

## 后果

- 正面:离线可用、无 API 费、隐私;实时感与终稿质量兼得。
- 负面:同一句两套结果(终稿替换时视觉跳变)——接受,状态浮窗的听写形态按此设计;whisper.cpp 依赖(whisper CLI/lib)进构建。
- 风险敞口:中英混合准确率**无公开基准**,实现 ASR 模块时先做一次真人验证(词表:日常指令+专业词),不达标再议云端备选(只换实现,ADR-0001)。

## 修订(2026-10-20,工单 03):第一版只用系统识别,终稿段中立留位

- **第一版终稿 = 系统定稿直通**:松手后的终稿就是 SpeechAnalyzer 在会话结束时 finalize 出的定稿(`SystemFinalDraft`)。原计划的 whisper.cpp large-v3-turbo 重解码**不再作为第一版目标**——只有识别引擎 finalize 出错、终稿回落未定稿文本时才标「降级」,状态如实。
- **终稿段适配器中立化**:第二段协议由 `WhisperFinalizer` 更名 `FinalDraftTranscribing`,输入 = 整段录音 + 实时末值 + **系统定稿状态**(新增;直通实现据此标降级,重解码实现可无视)。以后的重解码后端(whisper.cpp、NemoNoise 的 SenseVoice/Paraformer 管道、云端)作为新实现换入,`HybridTranscriber` 编排与调用方不变(ADR-0001 换实现只动一个模块)。
- 依据:M2 真机基线(工单 04 冒烟)显示 SpeechAnalyzer zh-CN 中文句错率 0%、首字中位 ~45ms / 终稿中位 ~41ms,均优于目标;两段式里 whisper 段的增量价值未证,先不为它引入 C++ 依赖。转写线择优走工单 06(系统通用 vs 听写专用模块)。
- 实时段决策不变:SpeechAnalyzer(zh-CN)流式上屏。
