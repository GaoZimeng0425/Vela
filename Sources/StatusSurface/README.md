# StatusSurface

状态浮窗。职责/接口/验收见 `.scratch/voiceos-v1/spec.md` §4.13。

M1(I6):`StatusPanelController` —— nonactivating NSPanel 浮窗听写形态
(实时字幕、宽度稳定防跳闪、5s 淡出、error 10s 自动回 idle、菜单文案映射)。
布局/几何(NSHostingView 自适应、主屏底部中央锚定)属 AppKit 运行时行为,单测不覆盖,
真机验收在 M1 集成票(HITL:浮窗下打字不断焦、双屏只在主屏、5s 淡出)。
