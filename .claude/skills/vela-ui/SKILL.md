---
name: vela-ui
description: Vela 的界面规范入口:苹果规范与 DESIGN.md 谁优先、设计令牌、各界面说明。改 Mac 或 Android 的任何界面、颜色、字号、圆角、玻璃效果之前先加载。
---

# Vela 界面规范

从 `AGENTS.md` 原文搬来(2026-12-23)。

- **Mac 界面上,苹果规范优先于 `DESIGN.md`(2026-12-23 用户定,ADR-0027 第 12 节)**:改 Mac 界面时同时加载技能 `apple-hig`,按它的表打开这次用得上的页,不凭记忆。两边说法相反时照苹果的做,并在同一次改动里把 `DESIGN.md` 改成一致;苹果没说的,照 `DESIGN.md`。只管这次要动的那一块,不顺手返工别处;还剩的已知冲突(浮窗常驻、浅色下说明文字偏淡)列在 ADR-0027 第 12 节,各自单独立项,不夹在别的改动里做。Mac 界面跟随系统深浅色,颜色只从 `SurfaceColors` 取(ADR-0027 第 13 节);手机固定深色。手机端照 `DESIGN.md`;颜色、圆角、间距的令牌两端共用,为对齐苹果规范要换数值时,原令牌不动、手机继续用,给 Mac 另开一个新名字的令牌(字号两端本来就分开,直接改 Mac 那档)。
- **Vela 自己的风格写在仓库根的 `DESIGN.md`(2026-12-16 用户定,ADR-0027)**:它只写原则和能复用的原子组件——视觉参照、颜色、字号、圆角、玻璃的做法、组件、要做与不要做(2026-12-17 用户定收成这样,ADR-0027 第 9 节);格式是 Google Labs 开源的 DESIGN.md(正文讲意图,YAML 令牌给数值)。某个界面由哪些组件拼成、各块怎么摆,写在 `docs/design/` 里按界面分的说明中(对话窗口、状态浮窗、放行卡、任务卡;`DESIGN.md`「Components」末尾有清单);实现细节(为什么不用系统控件、实测得到的限制)写在对应代码的注释里,不进这两处文档。改任何界面之前先读它;对话窗口、状态浮窗、放行卡、任务卡、指点工具栏这几处的说明也一起读(任务看板、设置窗口没有单独的说明);新元素从它的刻度里取值,要加新档先改它并写明理由;发现代码与它不一致就对齐代码,这次不对齐就在票里写明原因。改了玻璃上的东西,要在亮、暗两种桌面上上屏看过——它浮在用户的桌面上,桌面不受控。同一个视觉概念全应用只留一种做法,不要一处一种。`DESIGN.md` 文件头的令牌生成 Mac 的 `Sources/StatusSurface/DesignTokens.swift` 与 Android 的 `android/app/src/main/kotlin/com/gaozimeng/vela/android/ui/theme/DesignTokens.kt`(都不要手改):改了文档里的数值就跑 `VELA_WRITE_DESIGN_TOKENS=1 swift test --filter DesignTokensTests`,两份一起重新生成,不重新生成那条测试会红(两份都比对)。界面代码里不写死字号、圆角、白阶(`system(size:)`、`cornerRadius:`、`Color.white.opacity`),一律从 `DesignTokens` 里取,要加新的一档先给 `DESIGN.md` 加令牌;写了扫描测试(`Tests/VelaTests/DesignLiteralScanTests.swift`)会红,报出文件与行号(ADR-0029)。检查命令 `npx @google/design.md lint DESIGN.md` 不进合并门禁,动了 DESIGN.md 在评审时手动跑一次(它不懂半透明底的合成,对半透明底报的对比度警告都是误报,可以忽略;别的警告要处理)。
