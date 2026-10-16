# ADR-0005:ASR = 本地混合(SpeechAnalyzer 实时上屏 + whisper.cpp 终稿重解码)

- 状态:已接受(2026-10-16,票 02)
- 关联:调研 `.scratch/voiceos-v1/research/`(ASR 候选矩阵)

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
