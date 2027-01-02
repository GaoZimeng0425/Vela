---
version: alpha
name: 墨玻璃
description: Vela 的界面——一块玻璃浮在桌面上,琥珀色只留给声音与「需要你」的时刻。
colors:
  primary: "#FFFFFF"
  text-secondary: "rgba(255, 255, 255, 0.60)"
  text-tertiary: "rgba(255, 255, 255, 0.35)"
  fill: "rgba(255, 255, 255, 0.06)"
  fill-hover: "rgba(255, 255, 255, 0.08)"
  fill-active: "rgba(255, 255, 255, 0.14)"
  fill-emphasis: "rgba(255, 255, 255, 0.20)"
  amber: "#FFB340"
  green: "#30D159"
  red: "#FF453A"
  recording: "rgba(255, 115, 102, 0.85)"
  orange: "#FF9F0A"
  blue: "#8CC7FF"
  amber-tint: "rgba(255, 179, 64, 0.22)"
  green-tint: "rgba(48, 209, 89, 0.26)"
  blue-tint: "rgba(140, 199, 255, 0.22)"
  red-tint: "rgba(255, 69, 58, 0.22)"
  glass:
    shade-top: "rgba(0, 0, 0, 0.28)"
    shade-bottom: "rgba(0, 0, 0, 0.55)"
    highlight: "rgba(255, 255, 255, 0.16)"
    edge: "rgba(255, 255, 255, 0.10)"
  mobile:
    backdrop: "#000000"
  # 只给 Mac 的颜色(见「Colors」):系统语义色里没有的才写在这里,别的直接用系统的
  mac:
    glass-veil-light: "rgba(255, 255, 255, 0.50)"
    glass-veil-dark: "rgba(0, 0, 0, 0.60)"
    glass-raised-veil-dark: "rgba(0, 0, 0, 0.10)"
    amber-light: "#7D5000"
    amber-light-contrast: "#5C3A00"
    amber-dark-contrast: "#FFC870"
    amber-raised-dark: "#FFC870"
    amber-tint-dark: "rgba(255, 179, 64, 0.18)"
    green-tint-dark: "rgba(48, 209, 89, 0.20)"
    green-light: "#136429"
    green-light-contrast: "#0B4A1C"
    red-light: "#B3131B"
    red-light-contrast: "#8A0E14"
    red-dark: "#FF5C5C"
    red-dark-contrast: "#FF8A8A"
    orange-light: "#9A3D00"
    orange-light-contrast: "#6E2B00"
    blue-light: "#0A54B8"
    blue-light-contrast: "#063A82"
    # 回复里写成字的颜色(链接、代码上色):状态色只够图标要的 3 比 1,小字要 4.5
    red-ink-dark: "#FF9C9C"
    orange-ink-dark: "#FFB35C"
    blue-ink-dark: "#6CB6FF"
    viewer-ground: "#000000"
    viewer-scrim: "rgba(0, 0, 0, 0.60)"
    # 录音时的光(见「Motion & Micro-interaction」的「录音时的光」):五团光的颜色,从左到右靛、青、天蓝、玫红、珊瑚。只在画那片光时用,浓淡在画的时候给
    glow-indigo: "#6F7CFF"
    glow-teal: "#2BD9C8"
    glow-sky: "#3FA9F5"
    glow-rose: "#FF5E8A"
    glow-coral: "#FF7A4D"
typography:
  caption:
    fontFamily: -apple-system
    fontSize: 10px
    fontWeight: 400
  label:
    fontFamily: -apple-system
    fontSize: 11px
    fontWeight: 500
  mono-caption:
    fontFamily: SF Mono
    fontSize: 11px
    fontWeight: 400
  mono:
    fontFamily: SF Mono
    fontSize: 12px
    fontWeight: 400
  body:
    fontFamily: -apple-system
    fontSize: 13px
    fontWeight: 400
  body-strong:
    fontFamily: -apple-system
    fontSize: 13px
    fontWeight: 500
  lead:
    fontFamily: -apple-system
    fontSize: 16px
    fontWeight: 500
  title:
    fontFamily: -apple-system
    fontSize: 17px
    fontWeight: 600
  icon-xs:
    fontFamily: -apple-system
    fontSize: 10px
    fontWeight: 600
  icon-sm:
    fontFamily: -apple-system
    fontSize: 12px
    fontWeight: 600
  icon-md:
    fontFamily: -apple-system
    fontSize: 15px
    fontWeight: 500
  icon-lg:
    fontFamily: -apple-system
    fontSize: 18px
    fontWeight: 500
  # 手机专用的字号档(见「Mobile (Android)」):与上面一档对一档,起点是 Mac 那档 +3,两端各自可调;手机上文字档读作 sp、图标档读作 dp
  mobile-caption:
    fontFamily: sans-serif
    fontSize: 13px
    fontWeight: 400
  mobile-label:
    fontFamily: sans-serif
    fontSize: 14px
    fontWeight: 500
  mobile-mono-caption:
    fontFamily: monospace
    fontSize: 14px
    fontWeight: 400
  mobile-mono:
    fontFamily: monospace
    fontSize: 15px
    fontWeight: 400
  mobile-body:
    fontFamily: sans-serif
    fontSize: 16px
    fontWeight: 400
  mobile-body-strong:
    fontFamily: sans-serif
    fontSize: 16px
    fontWeight: 500
  mobile-lead:
    fontFamily: sans-serif
    fontSize: 19px
    fontWeight: 500
  mobile-title:
    fontFamily: sans-serif
    fontSize: 20px
    fontWeight: 600
  # 图标四档的 fontFamily 记的是导出矢量所用的字体(Material Symbols Rounded):运行时不按字体渲染,这一栏对图标的画法不起作用
  mobile-icon-xs:
    fontFamily: Material Symbols Rounded
    fontSize: 13px
    fontWeight: 600
  mobile-icon-sm:
    fontFamily: Material Symbols Rounded
    fontSize: 15px
    fontWeight: 600
  mobile-icon-md:
    fontFamily: Material Symbols Rounded
    fontSize: 18px
    fontWeight: 500
  mobile-icon-lg:
    fontFamily: Material Symbols Rounded
    fontSize: 21px
    fontWeight: 500
rounded:
  xs: 4px
  sm: 8px
  md: 12px
  lg: 16px
  xl: 24px
  window: 30px
  full: 9999px
spacing:
  xs: 4px
  sm: 8px
  md: 12px
  lg: 16px
  xl: 20px
  xxl: 24px
motion:
  state-change:
    duration: 200ms
    timingFunction: ease-in-out
  surface-fade:
    duration: 350ms
    timingFunction: ease-in
  micro-interaction:
    duration: 100ms
    timingFunction: ease-in-out
  travel:
    duration: 300ms
    timingFunction: cubic-bezier(.2, 0, 0, 1)
components:
  glass-card:
    backgroundColor: "{colors.glass.shade-top}"
    textColor: "{colors.primary}"
    rounded: "{rounded.window}"
  glass-panel:
    backgroundColor: "{colors.glass.shade-top}"
    textColor: "{colors.primary}"
    rounded: "{rounded.xl}"
  raised-panel:
    textColor: "{colors.primary}"
    rounded: "{rounded.xl}"
  menu:
    textColor: "{colors.primary}"
    rounded: "{rounded.xl}"
  menu-item:
    textColor: "{colors.primary}"
    typography: "{typography.body}"
    rounded: "{rounded.lg}"
  menu-item-highlighted:
    backgroundColor: "{colors.fill-hover}"
  menu-item-description:
    textColor: "{colors.primary}"
    typography: "{typography.caption}"
  bubble-user:
    backgroundColor: "{colors.fill-active}"
    textColor: "{colors.primary}"
    typography: "{typography.body}"
    rounded: "{rounded.lg}"
  bubble-assistant:
    backgroundColor: "{colors.fill}"
    textColor: "{colors.primary}"
    typography: "{typography.body}"
    rounded: "{rounded.lg}"
  input-mark:
    textColor: "{colors.text-secondary}"
    typography: "{typography.caption}"
  tool-row:
    textColor: "{colors.text-secondary}"
    typography: "{typography.body}"
  tool-step-detail:
    backgroundColor: "{colors.fill}"
    textColor: "{colors.primary}"
    typography: "{typography.mono-caption}"
    rounded: "{rounded.sm}"
  code-block:
    backgroundColor: "{colors.fill-hover}"
    textColor: "{colors.primary}"
    typography: "{typography.mono}"
    rounded: "{rounded.md}"
  chip:
    backgroundColor: "{colors.fill-hover}"
    textColor: "{colors.primary}"
    typography: "{typography.label}"
    rounded: "{rounded.full}"
  badge-pending:
    backgroundColor: "{colors.amber-tint}"
    textColor: "{colors.primary}"
    typography: "{typography.label}"
    rounded: "{rounded.full}"
  badge-running:
    backgroundColor: "{colors.blue-tint}"
    textColor: "{colors.primary}"
    typography: "{typography.label}"
    rounded: "{rounded.full}"
  badge-failed:
    backgroundColor: "{colors.red-tint}"
    textColor: "{colors.primary}"
    typography: "{typography.label}"
    rounded: "{rounded.full}"
  chip-auto:
    textColor: "{colors.primary}"
    typography: "{typography.label}"
    rounded: "{rounded.full}"
  chip-readonly:
    textColor: "{colors.primary}"
    typography: "{typography.label}"
    rounded: "{rounded.full}"
  voice-button-recording:
    backgroundColor: "{colors.recording}"
    textColor: "{colors.primary}"
  voice-button-transcribing:
    backgroundColor: "{colors.fill-active}"
    rounded: "{rounded.full}"
  button-release:
    backgroundColor: "{colors.green-tint}"
    textColor: "{colors.primary}"
    typography: "{typography.label}"
    rounded: "{rounded.md}"
  button-release-pressed:
    backgroundColor: "rgba(48, 209, 89, 0.17)"
    textColor: "rgba(255, 255, 255, 0.65)"
  button-refuse:
    backgroundColor: "{colors.fill-hover}"
    textColor: "{colors.primary}"
    typography: "{typography.label}"
    rounded: "{rounded.md}"
  button-refuse-pressed:
    backgroundColor: "rgba(255, 255, 255, 0.05)"
    textColor: "rgba(255, 255, 255, 0.65)"
  button-always:
    backgroundColor: "{colors.amber-tint}"
    textColor: "{colors.primary}"
    typography: "{typography.label}"
    rounded: "{rounded.md}"
  button-always-pressed:
    backgroundColor: "rgba(255, 179, 64, 0.14)"
    textColor: "rgba(255, 255, 255, 0.65)"
  button-send:
    backgroundColor: "{colors.fill-emphasis}"
    textColor: "{colors.primary}"
    typography: "{typography.body-strong}"
    rounded: "{rounded.full}"
  button-send-disabled:
    backgroundColor: "{colors.fill-hover}"
    textColor: "{colors.text-secondary}"
  icon-button:
    textColor: "{colors.text-secondary}"
    size: 28px
  status-dot-running:
    textColor: "{colors.orange}"
  status-dot-idle:
    textColor: "{colors.green}"
  capacity-bar:
    backgroundColor: "{colors.fill-active}"
    textColor: "{colors.text-secondary}"
    typography: "{typography.label}"
    rounded: "{rounded.full}"
    width: 56px
    height: 4px
  floating-line:
    textColor: "{colors.primary}"
    typography: "{typography.lead}"
  window-title:
    textColor: "{colors.primary}"
    typography: "{typography.title}"
  task-card:
    backgroundColor: "{colors.fill}"
    textColor: "{colors.primary}"
    typography: "{typography.body}"
    rounded: "{rounded.md}"
  skeleton:
    backgroundColor: "{colors.fill-hover}"
    rounded: "{rounded.xs}"
  empty-state:
    backgroundColor: "{colors.fill}"
    textColor: "{colors.text-secondary}"
    typography: "{typography.body}"
    rounded: "{rounded.lg}"
  mobile-page:
    backgroundColor: "{colors.mobile.backdrop}"
    textColor: "{colors.primary}"
---

## Overview

**参照物:玻璃仪表。** 一块玻璃浮在桌面上——系统是深色时像烟玻璃,是浅色时像磨砂的白玻璃——字与刻线像蚀刻在玻璃里,整块面板只有一盏琥珀色的指示灯,在等你放行的时候才亮;在听你说话时,输入卡片的底上亮起一片五色的光。像录音棚里的一台设备,不像网页,也不像手机 App。

用它的人是在这台 Mac 上干活的你:正在写东西、写代码、查资料的中途,按住热键说一句就能听写,或者把要动手的活派出去,人不用离开手头的应用。

Vela 是盖在用户正在用的窗口上面的仪表。它随时可能出现,所以必须安静:不抢前台应用的戏,不靠颜色喊人,靠明暗分层让人一眼看出哪里能点。只有两件事允许它亮起来——正在听你说话,正在等你放行。做完就退场。人离开 Mac 时,手机上是同一块仪表的遥控面板,照同一份规矩画(见「Mobile (Android)」)。

- **跟随系统**:Mac 上的界面跟着系统的深浅色走,开着的时候切换也当场变;不另做应用内的开关。
- **玻璃**:Mac 的窗口、卡片和浮在卡上面的那一层都是系统的 Liquid Glass,深色浅色都透得出桌面;上面再压一层均匀的中性色(窗口与卡片浅色压白、深色压黑;浮在上面的那一层只在深色下压一点黑),字才读得清。都不染色;只有录音时输入卡片底上那片五色的光是例外。
- **浓淡**:主次靠同一种颜色的浓淡(深色下是白,浅色下是黑),不靠色相。越重要的元素越实。
- **一点琥珀**:琥珀是「需要你」的隐喻,只属于声音与「需要你」:听写的声纹、思考时的星芒、「待放行」与「始终允许」。录音时输入卡片底上的那片光不归它管:五色的,照用户给的参考图定(见「录音时的光」)。
- **克制**:没有渐变色块,没有彩色底,没有装饰性的光——只留一个例外,录音时输入卡片底上那片五色的光(见「Motion & Micro-interaction」的「录音时的光」)。动效短,只交代状态变化;那片光是唯一一直在动的东西,它表示「正在听」。

## Colors

颜色只用来表示状态。用色越少,那一盏琥珀越显眼。

**同一个名字,两端各取各的值。** 文件头 `colors` 里的固定值是手机的(手机固定深色)。Mac 跟随系统,用系统的语义色;系统没有的才在 `colors.mac.*` 里开令牌。Mac 的界面代码只从 `Sources/StatusSurface/SurfaceColors.swift` 取色,不写死色值(有扫描测试守着),对应关系是:

| 名字 | Mac 上是什么 |
|---|---|
| {colors.primary}、{colors.text-secondary} | `.primary`、`.primary` 的八成;深色下放在浮起的一层上时是 86%(`secondaryTextOnGlass`)。系统的 `.secondary` 在浅色的玻璃上不到 3 比 1,只给点不了的控件 |
| {colors.red} | 深色下 {colors.mac.red-dark},浅色下 {colors.mac.red-light};系统开了「增强对比度」时是 {colors.mac.red-dark-contrast} 与 {colors.mac.red-light-contrast} |
| {colors.orange}、{colors.blue} | 深色下系统的橙、蓝,浅色下 {colors.mac.orange-light}、{colors.mac.blue-light};系统开了「增强对比度」时浅色下是 {colors.mac.orange-light-contrast}、{colors.mac.blue-light-contrast} |
| {colors.green} | 深色下系统的绿,浅色下 {colors.mac.green-light}(系统的绿在浅绿底上只有 1.2–1.4 比 1);系统开了「增强对比度」时浅色下是 {colors.mac.green-light-contrast} |
| {colors.amber} | 深色下同名令牌,浅色下 {colors.mac.amber-light};「始终允许」的图标可能落在浮起的一层上,深色下用亮一档的 {colors.mac.amber-raised-dark}(`amberOnGlass`);系统开了「增强对比度」时是 {colors.mac.amber-dark-contrast} 与 {colors.mac.amber-light-contrast} |
| {colors.fill}、{colors.fill-hover}、{colors.fill-active}、{colors.fill-emphasis} | 系统的四档填充色,从第四档到第一档 |
| {colors.glass.edge} | 系统的分隔线颜色 |
| {colors.amber-tint}、{colors.green-tint}、{colors.blue-tint}、{colors.red-tint} | 两种外观都用亮的那个颜色,拿深的铺底会发脏;深色下琥珀减到 18%({colors.mac.amber-tint-dark}),绿减到 20%({colors.mac.green-tint-dark}) |

**字不染色。** 状态的颜色只给图标、圆点和淡底,字用主色:系统的绿、橙写成字,在浅色底上只有 1.3–2.0 比 1。例外只有两处,都在回复里:链接是蓝的,代码块按语法上色(见「回复里的代码与链接」);用的是专给小字的一组(`SurfaceColors.Ink`),四种桌面上都够 4.5 比 1:浅色下是增强对比度的那几档({colors.mac.red-light-contrast}、{colors.mac.orange-light-contrast}、{colors.mac.green-light-contrast}、{colors.mac.blue-light-contrast}),深色下是 {colors.mac.red-ink-dark}、{colors.mac.orange-ink-dark}、系统的绿、{colors.mac.blue-ink-dark}。要读的字最低用到 {colors.text-secondary};第三级({colors.text-tertiary})在哪种底上都不到 3 比 1,Mac 上不用。

- **主色(primary)**:正文、图标、用户自己说的话。说明文字用 {colors.text-secondary};Mac 上输入框的占位字也是它:比打进去的字淡,在 Liquid Glass 上也够 4.5 比 1,窗口在前台、玻璃变亮时也够。
- **填充**:玻璃上再叠一层,按浓淡分档。{colors.fill} 是静止的一层(任务卡、点开一步的那一小块、手机上的助手气泡与工具行);{colors.fill-hover} 是可点或次一级的一层(代码块、命令块、胶囊、菜单里高亮的行),控件悬停时叠的也是这一层(见「控件的状态」);{colors.fill-active} 是要突出的一层(用户气泡);{colors.fill-emphasis} 只给当前最重要的操作(能点的发送按钮)。有色的胶囊(徽标、「始终允许」)不叠这几档,底是状态色的 22%(Mac 深色下琥珀是 18%;{colors.amber-tint}、{colors.blue-tint}、{colors.red-tint});「允许」是主操作,底略实(26%,Mac 深色下 20%;{colors.green-tint})。
- **琥珀(amber)**:听写时的声纹、思考时的星芒、「待放行」徽标、「始终允许」按钮、任务卡上的「等放行」。别的一律不用。
- **录音时的光的五种颜色**(只给 Mac 的输入卡片,{colors.mac.glow-indigo}、{colors.mac.glow-teal}、{colors.mac.glow-sky}、{colors.mac.glow-rose}、{colors.mac.glow-coral},在 `SurfaceColors.recordingGlow` 里从左到右排):靛、青、天蓝、玫红、珊瑚,两种外观同一组值,浓淡在画的时候给。它是全应用唯一一处紫、粉、蓝一起出现的地方:2026-12-29 用户看了第一版的单色琥珀,说「颜色也不好看,跟参考图差距太大」,照参考图改的。别处一律不用。
- **绿(green)**:放行,以及做成了——工具调用成功、任务完成、状态点空闲。
- **红(red)**:拒绝与出错。手机上录音中的语音按钮用更亮一些的 {colors.recording}。
- **橙(orange)**:正在进行(状态点)与自动放行档。
- **蓝(blue)**:只读规划档、任务卡上的「进行中」、回复里的链接、图表(见「图表」)。用得越少越好(录音时的光里的天蓝、靛是另一回事,见上)。

任务卡的六种状态徽标——已派、进行中、等放行、完成、失败、已停止——前五种才用色(琥珀、蓝、绿、红),颜色在淡底上,字是主色;「已停止」没有底,用说明文字的灰。

不要出现:紫色,暖棕或偏粉的底(唯一的例外是 Mac 录音时输入卡片底上那片五色的光,里面有靛与玫红);渐变色块(两处例外:设置里「界面预览」页的底板,那是用来衬托玻璃的假桌面;Mac 录音时输入卡片底上的那片光,它是散开的光,不是色块)。

## Typography

只用系统字体:文字用 SF Pro,代码、命令、工具名用等宽的 SF Mono。全应用只有六个字号,每一档配固定的字重;设置窗口各页与「界面预览」画廊也用这六档,不用系统的语义字体(`.callout`、`.footnote` 这些)。

- **caption(10)**:消息的时间、来源标记(语音)、「待处理 / 未处理」这类标记、箭头。它不该被读成正文。
- **label(11,中等字重)**:徽标、胶囊、看板与任务卡的列名、按钮上的字。
- **mono-caption(11,等宽)**:任务卡的类型、点开一步看到的命令与输出、手机上工具调用那一行。Mac 上工具调用那一行是一句人话,用 {typography.body}。
- **mono(12,等宽)**:命令块、代码块。
- **body(13)**:消息正文、说明、问话、输入框、空列表的提示——整个应用读得最多的字号。对话里的正文行与行之间多留 0.4 倍字号,一行约 21pt:中文字面满,系统默认的行距读着挤。
- **body-strong(13,中等字重)**:面板标题、浮窗里正在执行的那一条工具。
- **lead(16,中等字重)**:状态浮窗里那一句回复或提示。
- **title(17,半粗)**:窗口标题({components.window-title})。

图标的字号只用 {typography.icon-xs}、{typography.icon-sm}、{typography.icon-md}、{typography.icon-lg} 四档(10、12、15、18),按视觉重量选,不按字面大小硬套——同一个 18 号,声纹图标看起来就比齿轮大;字重跟着档走,确实要换的在档上再压一级。回复里的 markdown 标题用正文的倍数(一级两倍、二级一倍半),不另设字号。

## Layout

不是网格,是留白。Vela 的每个面都是一张圆角玻璃卡,内容离卡边留一圈固定宽度的空白,让人看得出「这是浮在上面的东西」。

- **卡的留白**:窗口级的大卡(对话窗口、任务面板)标题行右 20、左 45(让开左上角系统的关闭键)、顶 18(只有一行标题的顶 12,与关闭键同一条中线),列表左右 18,底 10–12(对话窗口的消息列表左右 30、底 16:正文没有气泡之后要靠留白才不挤,左缘与输入卡片里的字对齐,2026-12-31 用户嫌挤后改);浮在桌面上的小卡(状态浮窗、对话小卡)左右 22。
- **间距刻度**:4、8、12、16、20、24,即 {spacing.xs} 到 {spacing.xxl}。相关的元素挨着放(4–8),一组元素之间 12,区块之间 16–24。
- **界面的排布**:各个界面里哪块浮在哪块上面、对面留多少空,写在它的界面说明里(见「Components」末尾);这里只定通用的刻度和各类卡的留白。
- **不在前台也看得见的面板**:状态浮窗、指点工具栏与覆盖窗、任务面板(连同每件任务的小窗)、待办面板、对话小卡在 Vela 不在前台时照样显示。这是苹果规范「应用不在前台就收起所有面板」(`panels.md › Best practices`)的例外:那一条说的是与活动窗口或当前选区相关的补充控件,而 Vela 平时就不在前台,这几样是跨应用的状态显示,收起来就看不见听写反馈、放行与任务进度了。例外只有这几样;新加的面板照苹果的收起。

## Elevation & Depth

三层纵深,一层只有一种画法:玻璃面照下面这张方子;浮在玻璃面上的层也是 Liquid Glass,压得淡得多;再往上是填充。三层之间不靠颜色区分。

**玻璃面怎么画——全应用同一张方子**:

1. **Liquid Glass**:底是系统的 Liquid Glass(SwiftUI 的 `glassEffect`,常规样式),画在内容背后的一块空底上,不套在内容上——套上去系统会改字的颜色。不用厚材质:它在浅色下是一整片白,桌面透不出来(2026-12-24 用户定,ADR-0027 第 14 节)。
2. **压一层中性色**:浅色是 {colors.mac.glass-veil-light},深色是 {colors.mac.glass-veil-dark},整面一样浓,没有渐变。只为让字在任何桌面上读得清:深色不压,白桌面上的正文只有 3.2 比 1。改浓淡之前先上屏量白、中灰、黑、花四种桌面,没激活与在前台两种样子都量:窗口在前台时系统把玻璃画得更亮,深色下字更难读。
3. **边与光**:由系统的玻璃自己画。压的那一层比卡片四周各缩进 1pt,露出这圈光;不另描边,不画高光。

**系统开了「降低透明度」或「增强对比度」**:第 1、2 层的玻璃都换成不透明的窗口底色,不压中性色,描一圈系统二级文字那档灰的边。

手机上的零件见「Mobile (Android)」。

**三层**:

- **第 1 层·玻璃面**:对话窗口、任务面板、状态浮窗、指点工具栏、设置窗口。所有的卡片都是这一层——窗口级的大卡是 {components.glass-card},浮在桌面上的小卡是 {components.glass-panel}。
- **第 2 层·浮在玻璃上的层**({components.raised-panel}):浮在玻璃面上的第二张卡,如对话窗口的输入卡片、从它弹出的下拉单,和消息列表往上翻时浮出的「回到最新」那一粒胶囊。底是系统的 Liquid Glass(SwiftUI 的 `glassEffect`,常规样式):滚到它下面的内容糊着透上来,颜色跟着底下走,不会成为单独的一块深色。和第 1 层的差别是压得淡得多:浅色不压,深色只压 {colors.mac.glass-raised-veil-dark},四边同样缩进 1pt,所以比窗口的底亮一档,边上有自己的一圈光。深色的那一点是给在前台的窗口的,不压就读不清说明文字;再重就成了单独的一块深灰。不染色,边、受光与投影都由系统画,不再另画一份(2026-12-23 用户定)。下拉单与输入卡片是同一个模块:同一种玻璃、同一个圆角({rounded.xl});胶囊是同一种玻璃,圆角取 {rounded.full}。
- **第 3 层·玻璃上的填充**:气泡、代码块、任务卡。它们不是另起的一层,是玻璃上的一层填充({components.bubble-assistant}、{components.code-block})加一圈同样的细边。Mac 的工具行没有底,直接写在玻璃上。

**条底下的过渡**:顶栏、标题栏这类固定在滚动内容上面的条没有自己的底,也没有分割线:没有内容的地方就是窗口原来的玻璃,颜色一样。变的是内容自己——滚进条底下时一路变淡、同时糊开,越靠上越淡越糊:条的下沿处剩一半多,标题那一行的高度上隐约认得出有字,到窗口顶没了。过渡从窗口顶一直铺到条的下沿以下 {spacing.xxl};内容停在最上面时从过渡的末尾开始,第一行是完整的。对话窗口的顶栏与设置窗口的标题栏是同一种(2026-12-23 用户定)。

**滚动区的边缘**(2026-12-25 用户定,只写 Mac):滚动区放不下时,还有内容没露出来的那一边渐隐,不硬切,上下左右都一样。做法是遮内容自己,不盖玻璃、材质或颜色;滚动区的底、边框、圆角不跟着淡。滚到头的那一边完整显示,放得下时两边都没有;渐隐的长短随离那一头的距离从 0 长到 {spacing.xxl},全应用一个值(与条底下过渡伸出的那一截同一档),地方太矮时每边最多占三分之一。要读得清的东西不停在渐隐里:键盘选到、程序滚到的那一行自己让开;输入框里打字的那一行、光标与输入法组着的字,渐隐收到它们外面为止。指针指到的不滚。

例外:对话窗口的消息列表(顶上是上一段的过渡,底下垫在输入卡片的玻璃后面)与设置窗口各页的顶上(同一种过渡),同一条边不叠两种;系统的边栏列表照系统的。新加滚动区套 `scrollFade`,有测试守着(`ScrollFadeScanTests`)。

**投影**只用来把玻璃和身后分开,不用来表达重要性:窗口级的卡是黑 50%(浅色下 25%)、模糊 24、下移 10;浮在玻璃上的层的投影由系统的 Liquid Glass 自己画。

**要人确认的卡**(放行卡)也是这同一种玻璃,靠徽标、图标和一排按钮提醒人,不靠换底色。

## Shapes

圆角只有五档,全部用连续曲率(SwiftUI 的 `.continuous`),大卡尤其要柔和。

- {rounded.xs}(4):Mac 上行内代码的底(一行字高的小块,8 就成药丸了)。
- {rounded.sm}(8):手机上小控件的默认圆角,Mac 上点开一步的那块浅底。
- {rounded.md}(12):任务卡、代码块、命令块。
- {rounded.lg}(16):消息气泡;下拉单里高亮的行(外壳的 24 减去内缩 8,与外壳同心)。
- {rounded.xl}(24):浮在桌面上的小卡(状态浮窗、任务浮窗、对话小卡)、浮在玻璃上的输入卡片,以及从它弹出的下拉单——外壳与输入卡片一致。
- {rounded.window}(30):窗口级的大卡(对话窗口、任务面板)。
- {rounded.full}:按钮、徽标、胶囊、语音按钮——凡是「一粒」的东西都是胶囊;卡底占满整行的按钮不是(见「卡底按钮」)。

## Motion & Micro-interaction

动效只用来交代状态变化:快,不弹跳,不循环(持续状态除外)。

- **看大图**:从原位放大 300ms,落回原位 240ms,原位没了直接淡出 200ms,翻页与双击缩放 280ms;缓动都是 cubic-bezier(.2, 0, 0, 1)。另开一档的理由:它是一张图跨越整扇窗口的位移,200ms 的状态切换太急,看不出图从哪儿来、回到哪儿去;起步快、收尾长的曲线让落点看得清。系统开了「减少动态效果」只淡入淡出、不做位移,动图只显示第一帧。
- **状态切换**({motion.state-change},200ms,缓入缓出):展开与收起(一轮的过程、一个工具组、一张任务卡、一步),以及浮窗里工具列表增减一行时的过渡。
- **开合只有一种做法**:箭头是同一个 `chevron.right`,展开时原地转 90 度,不换符号;它占一个 16pt 见方的固定格子。箭头、子行的淡入淡出、高度同一条曲线一起走,走到一半再点就从当下的位置接着走。同一排的字、徽标、按钮与它下面那一行,开合前、途中、之后横竖都不动;展开出来的内容只把下面的东西往下让,列表不跟着滚。小窗的高度与内容同步变。
- **走一段路**({motion.travel},300ms,cubic-bezier(.2, 0, 0, 1),起步快、收尾长,不弹跳):东西在窗口里挪一段看得见的距离时用,现在是对话窗口发出一句、点「回到最新」和点消息指示条(`docs/design/chat-window.md`「动效」)。另开一档的理由同「看大图」:200ms 的状态切换走不完一屏。
- **退场**({motion.surface-fade},350ms,缓入):状态浮窗空闲后淡出。缓动的意图:留在屏上的状态变化用对称曲线,离开屏上的元素加速。
- **语音按钮**:手机上从圆变成长条用弹簧(response 0.3,damping 0.8),这是唯一允许有一点弹性的地方。Mac 对话窗口的组合按钮不变宽,换状态只淡入淡出({motion.micro-interaction});录音中它自己不跳动,在录由卡片底上的光表示(下一条)。
- **录音时的光**(Mac 对话窗口的输入卡片,审批卡盖住它时是审批卡;2026-12-28 用户定,12-29 照他给的参考图从单色琥珀改成五色):录音中卡片的底上亮起一片五色的光——靛、青、天蓝、玫红、珊瑚五团从左到右挨着聚在卡片正中、彼此叠着融成一片,不铺到两端的边上(2026-12-30 用户看着真屏定:更靠近、更融合、居中一些,不需要铺满整张卡),竖着集中在下沿那一排按钮底下、往上散开到卡片一半多;字那一行没人说话时几乎不沾,说满了沾到一层淡彩。整片一起左右游:摆出去卡片宽的一成上下、一轮不到 8 秒;五团再各自小幅晃、上下浮一点、半径一涨一缩、明暗一喘一喘,互不同步,不跳、不闪——比这再慢再小就看不出在动。深色下几团叠到哪里就亮到哪里(发亮混合),像光;浅色下普通混合,像一层水彩。整片随音量亮起来、升上去:一出声几十毫秒内亮起来,停了以后三四百毫秒慢慢暗回去,没人说话时也留着淡淡的一层,看得出在听。开始录音淡入、停下淡出({motion.state-change})。每秒 30 帧,同扫光;它也守「循环的只在屏上走」。系统开了「减少动态效果」就不游动、也不随音量变,只留静静的一层(它表示的是状态,不是装饰),淡入淡出也省掉。画法是一小段着色器(在显卡上逐个像素算颜色的小程序;2026-12-30 用户定,从 Canvas 画渐变换过来,见 `RecordingGlow`):每团此刻在哪、多亮由 Swift 算好传给它,它自己不记状态;窗口不在屏上就一帧也不画。
- **持续状态用符号动画,不用布局动画**:听写时声纹的跳动、思考时星芒的脉动——都是 SF Symbols 自己的效果,不改变任何尺寸。状态浮窗里有测试盯着尺寸,加布局动画会让它失效。
- **扫光**:正在跑的那一步,动作的字上有一道亮从左扫到右,1.6 秒一遍(照 ZCode);骨架屏上扫的是同一道(见「Components」的「骨架屏」)。它是持续状态,可以循环;图标不动、不换成转圈,尺寸也不变。
- **循环的只在屏上走**:扫光、「进行中」的三个点,窗口关掉、收起、被别的窗口完全盖住就停,一次都不重画;露出来接着走。
- **控件的状态**({motion.micro-interaction},100ms,缓入缓出):控件悬停时叠上的那一层、按下的变淡、文字行字色的变化,都做个短淡入。小而局部的变化,比展开收起快一倍。
- **不动的**:置顶这类开关没有过渡;各界面里还有不动的地方(对话列表跟着流式回复走、浮窗出现),写在它们的界面说明里。
- **尊重系统的「减少动态效果」**:开着的时候,状态切换与退场不加动画(时长归零),走一段路的位移、缩放、滚动直接到位,悬停与按下的小反馈也不加,声纹、星芒这类表示持续状态的符号动画也停,只留静态的图标,「进行中」的三个点也不跳,工具行里正在跑的那一步不扫光、就是普通的字,骨架屏也不扫、只留静态的形状,语音按钮转写中的转圈换成静态的省略号;语音按钮的形变改成直接切换。手机语音按钮里随音量跳动的声纹条是音量表,不算在内,照旧;Mac 录音时的光整个停住,只留一层静态的五色光。

## Voice & Content Strategy

界面说话像仪表上的刻字:短、平、说结果。

- **语气**:平实、具体。不用感叹号,不用客套,不说自己有多努力。
- **动词短语**:按钮写它做成的事——「允许」「拒绝」「始终允许」「发送」「置顶」;不写「好的」「确定」。
- **术语只用一套**:CONTEXT.md 的词条就是界面用词。一件活叫「任务」;主 Agent 的一段回应叫「一轮」,从被叫醒到收尾叫「一次运行」,一次运行可以连着几轮;不拿「会话」「对话」指这两者。三档权限叫「只读规划 / 标准 / 自动放行」,选单里照这个次序(从紧到松)。
- **标点**:中文里的逗号、分号、冒号、括号用半角 `,;:()`,句号、顿号、引号用全角 `。、「」`;数字和单位之间空一格(「12 秒」「3 项」)。
- **空与错**:空列表说这里会出现什么(「还没有任务。主 Agent 派出的活会出现在这里。」;样子见「Components」的「空白页」);出错说出了什么(「出错:没有这个文件」);被拦下的动作说因为什么。
- **时间**:不到一分钟写秒(「12 秒」),再往上最多写两节(「1 分 12 秒」「2 时 3 分」);量不到的时候写「已处理」,不编。不满一秒的耗时写毫秒(「420 毫秒」),只在点开的工具行里写。

## Interaction

能做的事,一眼看得出在哪做;同一件事,在哪个界面都是同一种做法(2027-01-01 用户定,起因是待办用「⋯」改、定时却要点整行改,「没有任何提示啊」)。画新界面先照这一节;这里没写到的操作,先把规矩加进来再画,不在界面里自己发明一种。

**入口**

- **看得见**:每个操作都有一个看得见的入口。右键、双击、快捷键只是捷径,里面有的,看得见的地方也要有(苹果规范 `context-menus.md › Best practices`)。悬停提示不算入口:它只补充说明。
- **停上去才出的**:只许是看内容时顺手的小动作(复制这一类,见「消息的动作」),同一份在右键菜单里也有。编辑、暂停、删除这类改东西的操作一直显示。
- **一条东西的操作放哪**:
  - 面板和对话里,收进行尾常显的「⋯」(见「Components」的「更多菜单」)。次序是:编辑或改名,状态的切换(暂停、优先级),交给别处,隔一道线,删除在最后。
  - 设置窗口里,直接写成行尾的按钮:先是这一条自己的,再「编辑…」「删除…」。到那里就是去改东西的,藏进菜单要多点一次。
  - 等着你决定的(放行、问卡),按钮直接摆在卡上,不收进菜单。
- **点一行**:只用来看——展开、选中、读它的内容;不用来编辑,也不触发别的动作。点得到的行,停上去有变化(见「控件的状态」),能展开的带箭头;点不了的行没有任何反应。
- **行首的图标**:看图标就知道点了会怎样的才能点,如待办的圆圈是勾掉。只说状态的(定时的时钟、暂停)不能点。
- **添加**:入口在清单的末尾,一直显示;清单空着时也在。

**用词**

| 写法 | 什么时候用 |
|---|---|
| 添加 | 多出一条新的:「添加定时…」「添加一列…」。按钮上不写「新建」「加」 |
| 编辑 | 打开一张表单,改这一条的内容 |
| 改名 | 只改名字 |
| 更改 | 换掉一个值(端口、存着的密钥),不是一整条 |
| 删除 | 东西没了 |
| 移除 | 只从这张清单里拿掉,东西本身还在,或本来就只是一条记录(仓库、附件、始终允许的规则) |
| 清空 | 一个格子里的值不要了 |
| 撤销 | 只指反悔刚才那一步 |
| 取消 | 关掉弹窗,什么都不改 |
| 暂停 / 继续 | 先不做、接着做;东西留着 |
| 停止 | 正在跑的到此为止 |

- **省略号**:点了之后还要再填、再选、再确认才做得成的,末尾加「…」(苹果规范 `menus.md › Labels`、`buttons.md`):「编辑…」「删除…」。点了立刻做成的不加。弹窗里最后那个按钮不加。
- 按钮写动作,不写「好的」「确定」(见「Voice & Content Strategy」)。

**删除与找不回来的事**

- **能撤销的,点了就删**,当场给「撤销」(待办的撤销条),不再问一遍。
- **不能撤销的,先确认**:标题写清是哪一个(「删除定时项「喝水」?」),下面一句写后果——还有谁在用它、里面的东西去哪;没有后果就不写。按钮写动作本身(「删除」),旁边是「取消」。Mac 上用系统的确认框,不自己画。
- **一次去掉好几个的**(「全部移除…」)总要确认。
- 删除写成系统的删除样式(`role: .destructive`);在菜单里排最后,前面隔一道线。内置的、从来删不了的不出这一项;只是眼下删不了的(只剩一列)才灰着。

**填表**

- 添加与编辑是同一张弹窗,挂在点它的那扇窗上;右下「取消」「保存」,回车是保存,Esc 是取消。添加后不能改的格子(名字)写明为什么。
- 还不能保存时,「保存」点不了,并写出差在哪;保存失败,原因留在弹窗里,填的东西不丢。
- 开关与单选改了立刻生效,不另给「保存」;要几格一起填好才成立的才用弹窗。
- 平时不抢键盘的面板,弹出表单时 Vela 到前台,好让人打字;关掉表单,面板照旧不抢。

**做完之后**

- **做成了**:界面自己变(那一行换了状态、多出一条、不见了),不另弹「成功」。看不出变化的(复制)才在原处交代一下:图标换成对勾。
- **没做成**:原因写在刚才点的那个东西旁边,说出了什么、怎么办;不弹窗,不只写「失败」。
- **要等的**:在按钮旁转圈,按钮先点不了;取内容的用骨架屏(见「Components」)。
- **现在不能改的**:控件变灰,并在旁边写为什么、去哪处理。

**人人都用得了**

- 只有图标的按钮都有悬停提示,写按了会怎样(「取消置顶」),不写图标是什么;读屏念同样的话,一张清单里好几个同样按钮的,带上是哪一条(「「喝水」的更多操作」)。
- 状态不只靠颜色:同时换图标或写字。
- 点得到的范围不小于「图标按钮」那一条的下限。

手机上同样照这一节。没有悬停和右键,长按也只是捷径,不能是唯一的入口。手机上要确认的事不另弹框,就地点两下:第一下按钮换成红色的「真的X」(真的停止、真的删除),两秒没再点变回去。

## Components

这一节只放能复用的原子组件:通用的,加上语音按钮、权限档选择器这类本领域特有的。某个界面由哪些组件拼成、各块怎么摆,不写在这里,按界面另有一份说明(见本节末尾)。

- **玻璃卡({components.glass-card}、{components.glass-panel})**:所有窗口与浮窗的底。同一张方子,只差圆角。
- **浮层({components.raised-panel})**:浮在玻璃面上的第二张卡,底是系统的 Liquid Glass,比窗口的底亮一档(见「Elevation & Depth」第 2 层)。
- **下拉单({components.menu}、{components.menu-item})**:样子照 ZCode 的模式菜单。它从输入卡片弹出,与它是同一个模块:同一张玻璃、同一个圆角({rounded.xl})。各种下拉单共用一个外壳,只差内容:浮在输入卡片顶边上方 {spacing.sm},左缘对齐卡片;外壳内缩 {spacing.sm},行高亮的圆角 {rounded.lg} 与外壳同心;行里的字与输入卡片里的控件左缘对齐;放不下就在里面滚。每行是图标、名称、一句说明({components.menu-item-description},与名称同为一级色,主次靠字号分:说明文字的颜色压在高亮的行上,深色下不到 4.5 比 1);选中的行右侧打勾;悬停与上下键的高亮是同一行({components.menu-item-highlighted})。有的下拉单头尾各有一块不滚的(模型那张:顶上一行搜索框,底下是思考强度的条),只有中间的行放不下才滚。
- **看大图**:全应用点图放大只用这一个(2026-12-25 用户从他的另一个应用里要过来的)。
  - **盖在哪**:盖住整扇窗口连同标题栏,圆角与窗口一致({rounded.window});阴影不变。开着时拖动是平移图,不挪窗口。固定深色:底是 {colors.mac.viewer-ground},压在图上的页码、图注、按钮垫一层 {colors.mac.viewer-scrim},两种外观一样;透明的图垫一层系统的窗口底色。
  - **开合**:图从原位长到适合窗口,收回落回原位;原位滚出屏幕、已经不在了,或换了对话,直接淡出。缩略图是裁过的,起降途中图保持比例,只是露出的范围变;起降的圆角是 {rounded.md}。开着时原位那张藏起来。
  - **翻页**:左右键或双指横扫,一次手势最多一张,到头不动;多于一张时顶部居中写「3 / 11」。
  - **缩放**:捏合,或双击在「适合窗口」与「放大」之间切换(放大 = 至少铺满窗口且不小于 2 倍);捏合上限 6 倍,细长的图要超过 6 倍才铺得满的,上限就是铺满的倍数。放大后拖动或双指滚动平移,拖不出图的边界,图注一行收起。
  - **关闭**:Esc、点图以外的黑底、左上角关闭键(点击区 28pt)。点缩略图时手快成了双击,多出来的几下不算数。开着时不带 ⌘ / ⌃ / ⌥ 的单键都归它,⌘V、⌘X、⌘Z、⇧⌘Z 也不碰底下的草稿。窗口不在前台时 Esc 照旧归打断,回到前台再归大图。
  - **图注**:文件名;原文件还在时右边出「在访达中显示」。
  - **取不到图**:写「图没加载出来,点一下重试」;取到之前先显示已有的缩略图并转圈。动图照样会动。
  - **让位**:来审批时立刻收起,有审批在等时点图不开。
- **附件块**:一个待发或已发的文件。图片是缩略图,别的是系统的文件图标加文件名(截中间,悬停看全路径);底是 {colors.fill} 加一圈细边,圆角 {rounded.md}。待发的在右上角带一个移除键(点击区 20pt)。还没到手的是同样大小的占位块:转圈(减少动态效果时换省略号)加「正在接收…」,移除键是放弃等待。
- **拖放提示**:能收的东西拖到窗口上时,整张玻璃卡叠 {colors.fill-emphasis}、沿边一圈虚线,中间一粒胶囊说松开会发生什么;不接鼠标,离开即撤。
- **消息气泡**:用户说的话用 {components.bubble-user},靠右。回复在 Mac 上没有底也没有边,直接写在玻璃上、占满整行(2026-12-31 用户定);手机上用 {components.bubble-assistant}。靠这个区分,不靠头像。消息下面有一行小字({components.input-mark}):用户的靠右,从左到右是「待处理」这类标记、「语音」「手机」这类来源、时间,用「·」隔开、不另起一行;回复的靠左,是「已打断」(只有被打断的半句才有)、时间;跑完的一轮,最后那条回复的时间后面再叠一粒本轮用量(见「本轮用量」)。来源标签行(定时、Webhook、任务结果)的时间接在标题后面;工具行、任务卡、提示行不写时间。正在写的回复先空着这一行,写完时间出来,不另占地方。
- **消息的时间**:今天「14:32」,昨天「昨天 14:32」,今年更早「12月22日 14:32」,往年「2025年12月22日 14:32」;24 小时制,过了零点自己改。用户的话是收下的时刻,回复是写完的时刻;读不到就不写。
- **消息的动作**:挂在消息下面那一行、平时不出的一排小按钮——鼠标停在那条消息上才出,列表里最后一条写完的常显;正在写的回复不出。按钮是行内规格的图标按钮(挤在文字行里的 20×20,见「图标按钮」),挨着那一行、与它竖向居中,放在空着的那一侧(回复在时间之后,用户的话在标记与时间之前),不占那一行的高,出与不出相邻的内容都不挪。点了立即做完的动作用图标变成对勾交代(约 1 秒后换回),读屏念结果。同一组动作在整条消息的右键菜单里也有一份,菜单是系统的;只用键盘或读屏的人走它(键盘聚焦到按钮上才亮这一路还没做,见 ADR-0059 实施记录)。动作不止复制一枚时,复制后面再出一粒「⋯」(同一规格的行内图标按钮,{components.icon-button}),点了出系统的菜单,里面是右键那一份去掉复制(复制就在它旁边,不放两份);不进键盘焦点。哪条消息给哪些动作,写在那个界面的说明里。
- **回复里的代码与链接**(Mac,2026-12-31 用户要求「圆角行内代码、代码高亮、蓝色链接和网站图标」):
  - **行内代码**:等宽、比正文小一号,底是 {colors.fill-hover}、圆角 {rounded.xs},比字左右各宽 3、与前后的字让开;折行的一行一块。
  - **代码块**:写明语言的上色——关键字与标签红,类型名与键蓝,字符串绿,数字橙(「字不染色」里说的专给小字的一组),注释是说明文字的灰;改动对照加的行绿、删的行红。没写语言、认不出的不上色。
  - **链接**:同一组里的蓝,没有下划线;系统开了「不以颜色区分」时补上。常用网站(GitHub、npm、维基百科、知乎这些)前面有一枚 12pt 的单色图标,与字同色、换行时不分开。图标随应用带着,不联网取;只按链接真正去的主机认,字面写着 GitHub、实际去别处的没有图标。别的网站不放通用图标。
- **本轮用量**:跑完的一轮,最后那条回复下面那一行、时间之后隔 {spacing.sm} 叠一粒文字「输入 86K · 输出 3K」(照 DSH 的轮页脚),亮法同「消息的动作」——停上去才出,最后一条写完的常显,点开着明细时也亮;这一轮没有用量就不出。说明文字的灰、字号同那一行、数字等宽,悬停与点开着时提到主色;点击区 20pt 高,不占那一行的高,不进键盘焦点。点开一张明细:浮层({components.raised-panel},与输入卡片的下拉单同一张玻璃同一个圆角),浮在那一粒下面、左缘对齐,下面放不下就翻到上面;里面是几行「说明 + 值」(说明 {components.input-mark} 那一档的灰,值一级色正文),依次是模型与思考强度、输入(括号里缓存占比)、输出(括号里思考)、用时与调用次数(重试过再接「重试 N 次」)、约占上下文几成,没有的不列。再点一下、点列表里别处、Esc、窗口不再是 key 时收起。
- **工具行与工具组({components.tool-row})**:对话里主 Agent 的工具行、任务卡与任务小窗里的步骤行是同一套,一步一行,照 ZCode(2026-12-24 用户定)。
  - **写什么**:工具图标 + 动作 + 这一步的说明。说明依次取模型写的描述、真实命令或目标(应用名、文件名、要打的字),都没有才用工具名;放不下截断、悬停看全。有命令可写的,不许只剩动作。
  - **结果由行首的动作自己说**:在跑「正在执行」,成了「已执行」,出错「执行失败」,没跑就被拦下「未执行」。别的工具同一规律:「正在打开应用」「已打开应用」「打开应用失败」「未执行 打开应用」;认不出的工具(MCP)是「已调用 server / 工具」。失败 = 工具报错、超时、命令的退出码不是 0;未执行 = 命令太长、用户拒绝、挂钩拦下、同样的调用重复这些没跑就被拦的。只读的查找命令(rg、grep 这类)退出 1 又没有任何输出是「已执行」,行尾写「无结果」;判不准的一律算失败。
  - **颜色与图标**:动作是说明文字的灰、中等字重,说明再淡一档(仍过 4.5 比 1)。图标是工具自己的 SF Symbol,在跑时不换;在跑的那一步动作扫光(见「Motion & Micro-interaction」)。行尾只给执行失败与未执行留一个红叉;成了的不打勾,字不染色,结果不重复写。读屏念的也是这一句。
  - **耗时**:从调用下达到结果落地。走完了、满 1 秒的写在行尾(「12 秒」),不满 1 秒的不写——查看类的调用多是几百毫秒,行行都写是噪音;读不到时刻的不写。
  - **点开**:第一行写耗时(不满 1 秒的写毫秒)与这一步的用量(没回报的不写),右边是「复制命令」「复制输出」两枚行内图标按钮(别的工具写「复制参数」;还在跑的没有输出那一枚)。下面一小块浅底({components.tool-step-detail}),依次是它当时说的那句话(有才写)、真实命令、输出;失败的原因也在这里看。描述只是模型的说法,审批卡上问的始终是真实命令。
  - **工具组**:连着的工具不分类别并成一组(两行起),中间的文字、任务卡、提示行断组;默认收起,展开是逐条的行,左边一条 1pt 的细线对着组头图标的中线。还会接着长的组,组头写最近一步;不再长了才换成统计。
  - **统计**:「已查阅 3 项,已执行 2 命令」,还在跑的不写「已」。跑命令与操作电脑算「执行」,看屏幕、读图、查应用、找控件、翻记录、读技能算「查阅」。没跑就被拦下的不算进去,另写「1 条未执行」。
  - 超过 16 步先显示最近 16 步,上面一行「前面还有 N 步」,点了全展开。
  - 点得到的高度不小于 20pt;点得开的行悬停时字提到主色。
  - 做法参照 ZCode 的 `docs/ui/tool-display-rendering.md`(描述当标题、连续工具合组、组头随闭合换写法)与 DSH 的 `conversation-nodes/README.md`(说明从哪个参数取)。手机上的工具行与步骤行还是「动作名 + 说明」的旧写法。
- **控件的状态**:凡是自绘的控件(胶囊按钮、卡底按钮、选择按钮、语音按钮、发送按钮、图标按钮),悬停时在原来的底上再叠一层 {colors.fill-hover};没有底的图标按钮、列表里可选的行悬停时才出这一层底(行是圆角 {rounded.md} 的方块,选中着时一直有)。按下时整颗变淡(不透明度 0.65)。点不了的不响应悬停。悬停与按下的变化有个短淡入({motion.micro-interaction})。没有底的整行按钮(各种组头、列表里可点的行)无底可叠,悬停时字从说明文字的灰提到主色;点得到的高度不小于 20pt。「正选中着」的(指点工具栏里装填的工具、置顶)不只靠明暗:图标换成实心的,读屏也念得出。
- **胶囊按钮**:一粒胶囊里的一个动作,字是主色。悬停与按下见「控件的状态」。
- **卡底按钮**(2026-12-31 用户定):放行卡与问卡底下的一排,圆角方块({rounded.md},小一号的卡 {rounded.sm}),等宽、合起来占满整行;一行放不下时最后一个换到下一行独占一行,次序不变,不截字。字都是主色,颜色给图标和淡底:允许({components.button-release})是绿图标淡绿底,拒绝({components.button-refuse})是主色图标加填充底,始终允许({components.button-always})是琥珀图标琥珀淡底;按下时整体变淡(不透明度 0.65;{components.button-release-pressed} 这类 pressed 条目,是把这个不透明度算进颜色之后的结果)。手机上的仍是胶囊。
- **拖拽图标**(Mac,2026-12-31 用户定):三条横线,说明文字的灰,悬停提到主色;按住拖动整张卡,双击回到原处。只有不能整张按住拖的小卡才需要它,现在只有状态浮窗。
- **徽标**:一粒胶囊里的一个词,字是主色,颜色在淡底上。「待放行」(前面多一个琥珀色的举手图标)是 {components.badge-pending},任务卡上的「进行中」是 {components.badge-running}、「失败」是 {components.badge-failed}。模型下拉单里标出能看图的模型的「视觉」不是徽标:{components.chip} 的底,字用说明文字的灰——它说的是这个模型有什么,不是状态。
- **思考强度的条**(Mac 模型下拉单;布局照 ZCode 的模型单子,2026-12-30 用户给了参考图,颜色不抄、仍是玻璃上的一层填充):一条两头全圆的槽,高 {spacing.xxl}(24),底是 {colors.fill};从左头到圆钮那一段填到 {colors.fill-active};圆钮 28(比槽高 4,压在槽上看得出是一粒),两种外观都是白的({colors.primary},同系统的滑块圆钮),带一层投影。档位(低、高、最大)各占一头与正中:拖动时圆钮跟手、越到哪一档就当场换成那一档,松手吸附到最近的一档;点槽直接跳到那一档;换了档单子不收。它上面一行写「思考强度」(说明文字的灰)与当前的档(主色)。
- **选择按钮**(Mac):点开一张下拉单、挑一样的胶囊,权限档与模型都用它。字号 `label`,从左到右:图标、当前选的(主色)、次要的一截(说明文字的灰,可以没有)、向下的箭头;与同一排的按钮等高(30pt),下拉单开着时保持悬停的样子。按给它的宽度自己收:放得下就写全,放不下先省次要的一截,再放不下只剩图标与箭头,不截断、不出省略号。收起来的,悬停提示与读屏照样写全。
- **权限档选择器**:一个标准的下拉选择器(select),不是徽标——Mac 上是一粒选择按钮,写当前档的图标与名字。颜色只给图标:标准档不抢眼,图标是说明文字的灰({components.chip});自动放行档的图标是橙的({components.chip-auto}),只读规划档的是蓝的({components.chip-readonly})——离开了标准档就用颜色提醒。「颜色只给图标」是 Mac 的规则;手机的胶囊没有图标,颜色给字(见「Mobile (Android)」的「状态的字色」)。
- **语音按钮**:一粒胶囊,空闲时是填充底(手机的输入条里还没有字时,它是当前最主要的动作,实心白底、图标用页面底色;有了字让给发送,退回白阶底),录音中是 {components.voice-button-recording},里面十二根白色的声纹条随音量跳动(压在录音色上,深浅两种外观都是白的);转写中是 {components.voice-button-transcribing},点不了。这是手机的画法;Mac 对话窗口的输入卡片里用下面的组合按钮,审批卡卡头上那一粒是圆的:录音中是停止图标、转写中转圈,底都是 {components.voice-button-transcribing} 那一档,在录由卡片底上的光表示(「录音时的光」)。
- **话筒与发送的组合按钮**(Mac 对话窗口):一粒胶囊,左格话筒、右格发送(「发送」二字加回车符 ↵),中间一道 1pt 的细分隔(系统分隔线色),整粒的宽在所有状态下都不变,旁边的东西不挪。平时两格各自响应悬停与按下;右格没得发时照发送按钮点不了的样子,能发时底提到最实的一档。输入框空着而有一轮在跑时,右格换成「停止」加停止图标,底是最实的一档;刚发出还没开始、按了停止还没收完尾时右格转圈,点不了。录音中整粒是一粒停止按钮:底提到 {components.voice-button-transcribing} 那一档,正中一个停止图标(主色),按钮自己不跳动,在录由卡片底上的光表示(「录音时的光」);点哪儿都是停止。识别中左格仍是话筒、右格转圈(减少动态效果时是静态省略号),整粒点不了。
- **发送按钮({components.button-send})**(Mac 对话窗口里是组合按钮的右格):有字可发时底提到最实的一档;没字时是 {components.button-send-disabled}:底退回 {colors.fill-hover}、字变灰(Mac 上比说明文字更淡),点不了。
- **骨架屏({components.skeleton})**:内容还在取的时候,先摆出它大概的样子(2026-12-31 用户定)。
  - **次序**:还在取 → 骨架屏;取完有东西 → 换成内容;取完确实一条都没有 → 空白页;没取到 → 说出了什么(见「空与错」)。没取完之前不说「还没有」,也不写 0。
  - **样子**:照要出来的东西的形状与位置摆——一行字是一条(高 10、圆角 {rounded.xs}、占一行 16 的高,几条长短参差),卡与气泡是同样圆角的一整块;底是 {colors.fill-hover},上面扫光({colors.fill-active})。只摆三两件,不摆满一屏;不写字,读屏念「正在取…」「正在读…」。
  - **慢了才出**:200 毫秒内取到的不出,免得闪一下;取到了直接换,不叠化。
  - **不用它的地方**:等一个动作做完的(识别、拉取仓库、获取模型、更新插件)仍在按钮旁转圈;已经有占位的(附件块、看大图时先摆的缩略图)照旧;立刻读得到的(待办)没有这一步。
  - Mac 上是 `Skeleton`,新的加载都用它,不另写一份。
- **空白页({components.empty-state})**:一整页、一整张清单里什么都没有时,一张卡铺满内容区,卡的正中上面一枚图标、下面一句文案(2026-12-31 用户定)。
  - **大小**:默认宽、高都是内容区的 100%——内容区是标题栏、选择器、输入卡片这些固定的条以外的那一块,再减去那里清单自己的边距,卡边与上下的东西对齐。要定宽、定高的地方可以单独给(`width`、`height`,互不牵连),给了的那一边在内容区里居中,窗口更小时跟着收。
  - **居中**:图标与字在卡里横竖都居中,字多了折行、每行居中。不贴着顶排成一行字。
  - **卡**:玻璃上的一层填充({colors.fill})加一圈 {colors.glass.edge} 的细边,圆角 {rounded.lg},四周内距 {spacing.xxl}。
  - **图标与文案**:图标 {typography.icon-lg},取这一页本来的图标(任务面板是标题上那一枚),与文案隔 {spacing.md};文案 {typography.body},写这里会出现什么、怎么让它出现(见「空与错」)。两样都是说明文字的灰,不用状态色。
  - **只在确实空着时出**:正在取的先出骨架屏,取完了才判断空不空;连不上、没取到的不能说成空。
  - **不用它的地方**:本身已经在一张卡或一列里的小块(看板的空列、设置页的一组、下拉单、任务卡里的步骤),照旧一行说明文字,不在卡里再套卡。
  - Mac 上是 `EmptyStateCard`,新的空白页都用它,不另写一份。
- **图标按钮({components.icon-button})**:置顶、停止。关窗口不用它:窗口左上角是系统的关闭键,不自己画(苹果规范 `windows.md › Best practices`)。28pt 的点击区,图形 12–13,说明文字的灰;悬停时出一层圆底,悬停提示写清按了会怎样。挤在文字行里的(如任务卡收起行上的停止、模型限额的小箭头)点击区 20×20,正好是一行的高,不把那一行撑高;其中复制与「⋯」挨着 10pt 的小字,图形取 {typography.icon-xs}、字重降一级,看上去与旁边的汉字一样高(2026-12-31 用户嫌大);苹果规范给 macOS 的下限就是 20×20(`accessibility.md › Mobility`)。
- **更多菜单**:一粒「⋯」图标按钮,点了出系统的菜单,装一条、一列的次要操作(什么放进来、怎么排,见「Interaction」)。一直显示,在行尾;说明文字的灰,悬停出一层圆底;点击区 28pt,挤在文字行里的 20×20。悬停提示与读屏念「X 的更多操作」。Mac 上是 `MoreMenu`,新的都用它,不另写一份。
- **消息指示条**:长内容旁边的一列短横线,一条一个落点,点了跳过去。当前那条更长、用主色,其余短、用更淡一级的字色;线粗 2,两端圆。短、当前、指着三档长度取 {spacing.sm}、{spacing.md}、{spacing.lg}。指着时浮出那一处的开头,浮层是第 2 层的玻璃。出现在哪个界面、怎么压缩与露一段,写在那个界面的说明里。每条的点击高度是 12 到 6,低于图标按钮那条引的 20×20 下限:这是「一条一条、整列不超过六成」换来的例外,靠整列先浮出那句话、认准了再点补上。
- **状态点**:一粒 7pt 的圆点,正在处理时是 {components.status-dot-running},空闲时是 {components.status-dot-idle}。
- **容量条({components.capacity-bar})**:某个量在一段范围里占了多少,现在用于上下文占用与套餐额度(Mac 对话窗口顶栏)。宽 56(套餐额度的明细里与那一行同宽)、高 4、两头全圆,槽是 {colors.fill-active},填充是 {colors.text-secondary};有占用但很少时填充至少 4 宽。中性色,不随占用多少变绿、橙、红(它们在这里各有别的意思)。旁边的数字等宽({typography.label}),变化时不抖。进行中的操作不用它(那是做完就消失的进度)。Mac 上是系统的 Gauge 配自定的样式。
- **图表**:一段时间里的走势,现在只有用量(设置「用量」页与对话窗口顶栏点开的那张,同一份)。用系统的 Swift Charts,叠起来的几层是同一种蓝分深浅({colors.blue}、它的 45%),第三层用说明文字的灰的 35%——不借绿、橙、红、琥珀,它们各有别的意思。横的网格线只画峰值与一半两条;指着某一天出一条竖线和一块读数,读数放在离边远的那一侧,不盖竖线、不出图;底用不透明的窗口底色加一圈 {colors.glass.edge} 的细边、圆角 {rounded.sm}——底下是实色的图,玻璃透上来读不清字。图对读屏隐藏,同样的数字要在旁边用字写出来。
- **图标**:只用 SF Symbols;应用自己的标记是帆形 logo。图标字号从 {typography.icon-xs}、{typography.icon-sm}、{typography.icon-md}、{typography.icon-lg} 里选。

**界面说明**:某个界面由哪些组件拼成、各块怎么摆、哪里不动,按界面另有一份——
- 对话窗口 → `@docs/design/chat-window.md`
- 状态浮窗 → `@docs/design/status-panel.md`
- 放行卡 → `@docs/design/approval-card.md`
- 任务卡 → `@docs/design/task-card.md`
- 指点工具栏(与覆盖窗)→ `@docs/design/pointing-toolbar.md`
- 待办面板 → `@docs/design/todo-panel.md`
- 手机上的对话页 → `@docs/design/chat-window.md`「手机上的对话页」
- 手机上的放行卡 → `@docs/design/approval-card.md`「手机上的放行卡」
- 手机上的任务看板与任务卡 → `@docs/design/task-card.md`「手机上的任务看板与任务卡」

## Do's and Don'ts

- **要**保证玻璃最浅处(卡顶)的字在亮色的桌面上也读得清——它浮在用户的桌面上,桌面是不受控的。
- **要**用同一种颜色的浓淡分主次:越重要越实。
- **要**在深浅两种外观下都看过再算完;颜色从系统语义色取,不写死。
- **不要**给字染状态色:颜色给图标、圆点、淡底。
- **不要**给玻璃染色:不要暖色、粉色、紫色的卡底(唯一的例外是 Mac 录音时输入卡片底上那片五色的光)。
- **不要**在 Liquid Glass 上再叠颜色或描边;只有两个例外:压的那层中性色(`GlassCard`、`WindowGlass` 与 `RaisedGlassCard` 里画好了),和 Mac 录音时输入卡片底上那片五色的光(`RecordingGlow`,画在系统玻璃上面、卡里的内容下面)。界面代码里不写系统材质(`.ultraThickMaterial` 这一族),有测试守着。
- **不要**让滚动区把内容硬切在边上:没露完的那一边渐隐(见「滚动区的边缘」)。
- **不要**在条的下沿画分割线,也不要给条衬玻璃、材质或底色(会亮出一条灰带):条与内容之间靠内容自己变淡、糊开。
- **不要**把琥珀用在声音与「需要你」以外的地方。琥珀越多,它亮起时越没人看。
- **不要**在刻度之外新造圆角、字号、描边;不要用实心色块当按钮的底。
- **不要**在回复里加载图片(渲染即联网)。
- **不要**把操作只放在右键、双击或点整行里:看不见的入口等于没有。
- **不要**用「会话」「对话」指一轮或一次运行;用词以 CONTEXT.md 的词条为准。

## Mobile (Android)

人不在 Mac 前时,手机上的 Vela 看着它干活、替它放行(ADR-0036)。手机照这份文件画,不另起一套风格:同一种玻璃(固定深色的那一面)、同一盏琥珀、同一套用词。这一节只写上面的原则在手机上怎么兑现、哪些不适用;手机上各个界面怎么拼,写在各自的界面说明里。

**令牌两端共用**:文件头的令牌是两端唯一的出处。同一次生成产出 Mac 的 `Sources/StatusSurface/DesignTokens.swift` 与手机的 `android/app/src/main/kotlin/com/gaozimeng/vela/android/ui/theme/DesignTokens.kt`(纯 Kotlin 常量,Compose 主题在它上面包一层),都不要手改。只给手机的令牌带 `mobile` 记号,只进手机那份,现在有两样(反过来,`colors.mac.*` 只给 Mac,不进手机那份):字号档(`typography.mobile-*`,手机读的距离和习惯与 Mac 不同)和玻璃面身后的底色({colors.mobile.backdrop},Mac 身后是用户的桌面,用不着它)。再要一档只在手机上用的,同样先加进文件头并写明理由。界面代码只引用令牌,不写死数值。

**单位**:文件头的 px 就是 Mac 上的 pt;圆角、间距、描边、点击区,连同正文里写的 pt,在手机上都是 1pt 读作 1dp。字号例外,见下一条。

**字号**:手机有自己的字号档(`typography.mobile-*`),与 Mac 的档一档对一档、档名与用途相同,界面代码照样只引用档名。数值的起点是 Mac 那档 +3(正文 13 → 16,标题 17 → 20),两端各自可调,改一端不牵动另一端。文字的档读作 sp,跟着系统的字体大小设置缩放;图标的四档(`mobile-icon-*`)读作 dp,不随系统字体缩放(见「图标」)。只用系统字体:正文用系统默认的无衬线字体(中文随系统),代码与工具名用系统的等宽字体——SF Pro 与 SF Mono 只许用在苹果平台,手机不打包任何字体。

**玻璃面身后:纯黑**。Mac 上玻璃浮在用户的桌面上;手机的页面铺满全屏,玻璃面身后是纯黑({colors.mobile.backdrop},页面的底就是 {components.mobile-page})。黑上再叠压暗的渐变看不出来,所以手机上的层次不靠压暗,靠白阶与细边:浮层、气泡、工具行照样叠 {colors.fill} 到 {colors.fill-emphasis} 的白阶,带 {colors.glass.edge} 的细边。身后固定是黑,不用在亮、暗两种桌面上分别看。

**墨玻璃**:还是「Elevation & Depth」那三层。Mac 的玻璃面是系统的 Liquid Glass,手机上没有,用自己的零件——

1. **模糊**:浮在内容上的层(顶栏、输入条、放行卡与问卡、「现在」条)是毛玻璃:身后的内容糊开(半径 24dp),上面压一层页面底色({colors.mobile.backdrop},45%)再叠一层 {colors.fill}。Android 12 起用系统的模糊,Android 11 及以下用 Haze 的 RenderScript 实现(实验性,画面会晚一两帧)。顶栏通栏,朝着内容的下沿多出 {spacing.lg} 的渐隐;底下那一叠背后不垫整条底,各件自己带毛玻璃,空隙里看得见、点得到消息。三个手机应用同一套数(2027-01-02 用户定,取代 2026-12-25 的实底做法)。
2. **纵深、边与光**:叠色、{colors.glass.edge} 的细边、{colors.glass.highlight} 的顶边受光都照用,1pt 读作 1dp。玻璃最浅处的字照样要读得清,没有模糊的那一档也一样。
3. **固定深色**:不跟随系统的浅色模式,颜色用文件头 `colors` 的固定值,叠色是 {colors.glass.shade-top} 到 {colors.glass.shade-bottom}。第三级文字仍在用。状态栏与导航栏透明,内容铺到系统栏底下,系统栏的图标用浅色。

**状态的字色**:底固定是深的,状态的字照旧与图标同色。「Colors」的「字不染色」,连同「Components」里胶囊按钮、徽标、权限档选择器几条的「字是主色」「颜色只给图标」,都只管 Mac;那几个组件条目里的字色也是 Mac 的。手机上:允许的字是 {colors.green},始终允许与「待放行」是 {colors.amber},「已派」「进行中」是 {colors.blue},「完成」是 {colors.green},「失败」是 {colors.red},拒绝是 {colors.primary};权限档胶囊与面板里的档名,标准档是 {colors.primary},自动放行档是 {colors.orange},只读规划档是 {colors.blue}。

**回复正文与间距**:回复的 markdown 照 Mac 渲染 GFM(表格、删除线、引用的竖条、代码块),不加载图片。
- 表格细线分格、表头加粗,放不下先让单元格换行,每列压到两个点击区宽还放不下就表格自己横向滚,不撑宽气泡。
- 标题不按 Mac 的倍数(手机一行放不下几个两倍大的字):一、二级用 {typography.mobile-lead},其余用 {typography.mobile-body} 的字号,都加粗。
- http / https 的链接与裸网址能点,交给系统浏览器;主色加下划线。别的协议只当文字。裸网址还没写完主机名就碰上别的字母的(`https://faß.de`),整段不做链接,不截半截。主机名按浏览器的规则(UTS46 非过渡)算,显示的与交给浏览器的是同一串;认不出的不做链接。整段回复(连代码块)去掉方向控制符,它能把后面的主机名倒着排。链接的字面不是它自己的地址时,后面带出真实主机名(非英文字母写成 punycode):回复可能被屏幕内容或网页诱导着写链接,手机上没有悬停看地址,点之前得看得见去哪儿。
- 用户的话与写完的回复长按能选字,系统菜单里「复制」,先「全选」就是整条;代码块右上角另有「复制」。
- 跑完的一轮,最后那条回复下面那一行是「时间 · 输入 86K · 输出 3K」:用量与 Mac 的「本轮用量」是同一份数、同一种写法;手机没有悬停,直接写出来,字多了折行、「复制」照旧在行尾;不另做明细(ADR-0059 第五批)。
- 一问一答算一轮:问话(与定时、Webhook 这类来源标签)上面比别处多让 {spacing.xl},两轮之间远、一轮里面近;连着说的几句挨着,来源标签挨着它开的那一轮。
- 标题、表头、行内加粗都用 700:中文字体多半没有中等字重。同一行的表格单元格、列表的序号与正文,按首行基线对齐。

**次级页的页头**:从对话页进去的页(连接设备、任务看板、卡详情、会话、扫码)用同一副页头:左边是返回({components.icon-button}),中间是标题({components.window-title})与一行说明(说明文字的灰,{typography.caption};没有说明就不出这一行),右边可以放一个动作({components.icon-button});左右留 {spacing.lg},页头下面的字与卡都对着这条线。对话页是主页,顶栏是另一副(见 `docs/design/chat-window.md`)。

**触控**:画出来的样子照刻度,点得到的范围不小于 48dp(Android 的无障碍准则)。图形不到 48dp 的(图标按钮、胶囊按钮、权限档选择器)往外扩一圈透明的触控区,不把图形放大;相邻两个能点的东西之间至少留 {spacing.sm}。

**控件的状态**:手机没有悬停。按下照「控件的状态」:整颗变淡(不透明度 0.65),带 {motion.micro-interaction} 的短淡入;不用 Material 的水波纹——同一个「按下」全应用一种做法。点不了的不响应按下。

**动效**:位置、大小、开合用弹簧,能中途打断、从当下的位置折返。一共四档,界面代码只引用名字(`VelaTheme.kt`):小件(箭头、按钮进出、按钮就地变形)`velaSpatialFast`(阻尼 0.9、刚度 1400),卡片与列表、放行卡进出与从底部升起的那一叠、下拉单 `velaSpatial`(0.9、700),换页与一步全文的面板 `velaSpatialSlow`(0.9、300),淡入淡出 `velaEffects`(1、1600,不回弹)。浮出来的东西从点的那个位置长出来。跟着键盘走的那一段不做动画,与键盘同一帧。手势拖得动的东西跟着手指一比一走,里面能滚的内容与它是同一个手势(滚到头接着拖它,往回先把它推回位);只有手指带得动,惯性不算;放手接着手的速度走完,走到一半按得住;到头了越拖越沉、松手弹回,不撞墙。按下变淡、连接状态点这类仍用三档动效令牌,缓动是 CSS 同名曲线的标准定义,与 Mac 一致。系统开了「移除动画」时,照「Motion & Micro-interaction」里「减少动态效果」那一条处理。

**触感**:只有四种,都走系统的触感反馈(用户在系统里关了就不震),界面代码从 `Haptics` 取:`tick` 一下轻的(开始听、停止听、发出、要点两下的键点了第一下),`heavy` 一下重的(停止这一轮、停下任务、重新开始对话),`confirm` 与 `reject` 是系统的确认与拒绝,放行震前一种,拒绝与没答上震后一种(Android 11 起;更早的退回手感相近的)。

**图标**:SF Symbols 只许用在苹果平台,手机上全应用只用 Material Symbols 的 Rounded 一种样式(圆头收笔,最接近 SF Symbols),不混用别的图标。图标走矢量图这条路:按用到的档把 Material Symbols Rounded 导出成 Compose 的 ImageVector,字重在导出时按档定好,手机照旧不打包任何字体;androidx 自带的 Icons.Rounded 是旧的 Material Icons,不是这一套,也不要混用。大小从手机的四档图标令牌里选({typography.mobile-icon-xs} 到 {typography.mobile-icon-lg}),读作 dp、不随系统字体缩放——图标是控件的一部分,跟着字放大会把按钮和行高撑乱;字重跟着档走。应用的标记仍是帆形 logo,做成白色的矢量图。

**手机上不适用的**:

- **悬停与悬停提示**:图标按钮按了会怎样,写进它的无障碍说明里,读屏念得出来。
- **窗口级的大卡**:手机的页面铺满全屏,没有卡边,{rounded.window} 与窗口的投影不用;浮层、下拉单、气泡这些卡照各自的圆角与投影。手机的命令弹窗圆角仍是 {rounded.md}、说明仍是 {colors.text-secondary},没有跟着 Mac 的下拉单改(2026-12-23)。
- **置顶、菜单栏、全局热键、状态浮窗**:都是 Mac 桌面上的东西。
- **Liquid Glass 与连续曲率圆角(`.continuous`)**:SwiftUI 的零件;手机上用系统的模糊与 Compose 的普通圆角兑现,不为它们引库。
