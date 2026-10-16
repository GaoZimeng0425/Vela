# ADR-0003:Swift + SwiftUI,只支持最新 macOS

- 状态:已接受(2026-10-16)
- 关联票:地图 Notes(环境基线;用户拍板「Q4 使用 Swift SwiftUI」)

## 背景

单用户自用项目,作者机器 = 最新 macOS(27)+ arm64。可用的新 API(SpeechAnalyzer、ScreenCaptureKit 全家桶、新 SwiftUI MenuBarExtra)能省大量自研。

## 决策

- 语言/UI:**Swift 6 + SwiftUI**,AppKit(NSPanel/NSWindow/NSEvent)只用于 SwiftUI 覆盖不到的窗口与事件面。
- 最低版本 = **作者当前 macOS 大版本**,不写向后兼容分支;`#available` 一律不用。
- 并发:Swift 6 strict concurrency(spikes 已按此风格写,actor 隔离 LLM 流式与工具执行)。

## 后果

- 正面:SpeechAnalyzer(ASR 实时)、SCScreenshotManager 等直接可用;无版本地雷。
- 负面:系统大版本升级时可能出现破坏性变更——接受(升级时集中修)。
