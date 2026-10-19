# I6 StatusSurface 状态浮窗(M1 听写形态)

Type: implement
Status: resolved
Blocked by: I0

## 任务

spec §4.13(仅 M1 所需子集);ADR 来源票 07。建 `Sources/StatusSurface/`:

- `SessionPhase` 状态机(M1 只需 `idle / dictating(partial: String) / error(String)`;枚举预留 thinking/executing/speaking case)。
- 状态浮窗 NSPanel:**nonactivating + floating + canJoinAllSpaces + fullScreenAuxiliary**,锚主屏底部中央;SwiftUI 内容(M1:实时字幕大字 + 混合中英文正确断行);显示/隐藏由 phase 驱动;会话结束 5s 淡出(Core Animation)。
- **绝不夺焦**:面板 `acceptsMouseEvents` 关闭(M1 无交互形态);单测断言 canBecomeKey=false。
- 菜单栏联动(M1):听写中菜单项文案变化。
- 终稿替换的部分结果重绘不能闪烁跳动(宽度稳定策略:取 partial 的 max 宽度)。

## 验收

- 单测:phase 状态机迁移表;淡出定时器;`canBecomeKey == false`。
- 真机:浮窗下打字不断焦、双屏只在主屏、5s 淡出——人在 M1 集成票验。

## 参考

spec §4.13;CONTEXT.md「状态浮窗」词条(单窗多态语义);spike `spikes/gesture-overlay/` 的 NSPanel 经验(screenSaver level 不可取,用 floating)。
