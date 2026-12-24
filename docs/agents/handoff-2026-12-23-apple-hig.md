# 交接:把 Mac 界面对齐苹果规范

写于 2026-12-23 21:30。写这份的会话只做了核对和实测,没有改任何代码。行号以 develop 的 `b04b8e3` 为准,动手前按符号名重新找一遍。本文未跟踪(未提交),第 0 节第 5 步说了怎么带上。

**用户原话**(2026-12-23):「装,三样都放进项目, 听 apple-design-skill 的」(这份技能在仓库里叫 `apple-hig`);看过冲突清单后说「需要改, 给我一个 handoff 文档, 我交给干活的 session」。

他看过清单、说了「需要改」的是四件:固定深色、不在前台仍显示的面板、写死的系统色、第三级文字太淡。其中面板那件,我的建议是行为不改、写明例外(3.1),这一点他还没有明确同意。第 3、4 节里标「新发现」的是核对时才查出来的,他还没看过,汇报时单独列出来。

## 0. 按顺序先做

1. 读 `AGENTS.md`,加载技能 `vela-workflow`、`vela-ui`、`apple-hig`;写代码前再加载 `swiftui-specialist`、`axiom-macos`(在 ZCode 里还要 `ub-mode`)。读 `docs/adr/0027-design-language-and-design-md.md` 第 12 节。
2. `memory_search` 查「苹果规范」「玻璃 对比度」。
3. 看这几条分支合并了没有,它们改的是同一批文件:

   | 分支 | 撞在哪 |
   |---|---|
   | `feature/header-fade` | `GlassStyle.swift`(删掉 `FadingBarGlass`,换成新文件 `BarFade.swift`)、`ChatView.swift`、`SettingsWindow.swift`、`DESIGN.md`、ADR-0027、`docs/design/chat-window.md` |
   | `feature/approval-cover` | `ChatView.swift`、`ChatInputField.swift`、`TaskCardRow.swift`、新文件 `ApprovalCover.swift`、三份界面说明 |
   | `feature/auto-mode` | `GateCardParts.swift`、`GateCardPartsTests`、`PermissionViewsTests`、`docs/design/approval-card.md` |
   | `feature/mcp-oauth`、`feature/config-edges` | `Sources/Vela/Settings/` 下几页(合并后本文的设置页行号会变) |

   头两条还改了 `ChatWindowLayoutTests`、`ChatWindowSnapshotTests`、`ChatWindowFixture` 等测试。**第一批等 `header-fade` 和 `approval-cover` 都进了 develop 再开始改界面文件**;没等到之前,只能先做不撞车的:令牌生成器加 `mac` 组、新建颜色文件、量对比度的测试。别的会话正在那些 worktree 里干活,不要进去改。
4. 这件事是「组队」级(3 个以上文件、改公开接口)。分三批,各开一个 worktree、各自合并:第 2 节 → 第 3 节 → 第 4 节。
5. 第一批提交时把本文**移**(不是复制)进 worktree 的同一路径一起提交。主检出留着副本的话,合并可能被未跟踪文件挡住。

## 1. 实测数据

苹果的线(`accessibility.md › Vision`):17pt 及以下 4.5:1,18pt 及以上或粗体 3:1;默认达不到的,至少在系统「增强对比度」打开时达到。Vela 的字几乎全在 17pt 以下。

量法:透明窗口叠在纯色底窗上(白、sRGB 0.5 的中灰、黑),等 1 秒,截本进程自己的窗口读像素(macOS 27.3,一块屏,换算到 sRGB),按 WCAG 公式算。两次运行之间约差 0.2。每格是「白桌面 / 中灰桌面 / 黑桌面」。量的程序是临时的,已经删了;`feature/header-fade` 里的 `Tests/VelaTests/WindowSnapshot.swift` 是同一种截法,要重量就在它上面加。

| 底 | 外观 | `.primary` | `.secondary` | `.tertiary` |
|---|---|---|---|---|
| **现状·卡顶**(`.ultraThinMaterial` + 黑 28%) | 深 | **3.1** / 6.3 / 14.3 | **2.2 / 3.9** / 7.5 | **1.5 / 2.1 / 2.8** |
| **现状·卡底**(同上 + 黑 55%) | 深 | 5.5 / 9.5 / 15.2 | **3.5** / 5.5 / 7.8 | **1.9 / 2.5 / 2.8** |
| `.ultraThickMaterial` | 深 | 5.1 / 7.2 / 10.3 | **3.3 / 4.4** / 5.8 | 1.9 / 2.2 / 2.6 |
| `.ultraThickMaterial` + 黑 35% | 深 | 7.7 / 10.1 / 12.8 | 4.6 / 5.7 / 6.9 | 2.3 / 2.6 / 2.8 |
| `.ultraThickMaterial` | 浅 | 11.0 / 10.5 / 9.5 | **3.0 / 2.9 / 2.9** | 1.6 / 1.6 / 1.6 |
| 不透明的窗口底色 | 深 | 11.6 | 6.4 | 2.7 |
| 不透明的窗口底色 | 浅 | 12.5 | **3.1** | 1.7 |

读出来的四件事:

- **现状比清单里写的更严重**:白桌面上,卡顶连正文都不到 4.5。
- **`.tertiary` 在哪种底上都不够**,换材质救不了,只能不用它写要读的字。
- **浅色下系统的 `.secondary` 只有 3.0 左右**,这是系统自己的取值。苹果允许这样,前提是打开「增强对比度」后够。
- **系统的绿、橙写成字,在浅色底上只有 1.3–2.0,红 2.0–3.1**。所以把写死的色值换成 `Color.green` 不算完,见 2.4。

没量到的:系统「增强对比度」「降低透明度」打开后的样子。给窗口设 `.accessibilityHighContrastAqua` 这类外观名试过,SwiftUI 的颜色没有变化,这条路测不了。

## 2. 第一批:跟随系统深浅色(用户说要改的三件,一次做完)

固定深色、系统色、第三级文字这三件缠在一起:只去掉深色锁、不换颜色,会变成白字配浅底。不要拆开合并。

### 2.1 现状 → 改后

| | 现状 | 改后 | 依据 |
|---|---|---|---|
| 外观 | 对话窗口、任务面板、状态浮窗、指点工具栏固定深色 | 全部跟随系统;不加应用内开关 | `dark-mode.md › Best practices` |
| 玻璃底 | `.ultraThinMaterial` + 黑 28%→55% | `.ultraThickMaterial`;深色叠黑 35%→45%,浅色不叠 | 第 1 节实测(45% 是外推,没量) |
| 字 | 白 100 / 60 / 35%,或系统三级 | `.primary`、`.secondary`;`.tertiary` 只给不必读的标记 | `accessibility.md › Vision` |
| 状态色 | 写死的 `#30D159`、`#FF453A`、`#FF9F0A`、`#8CC7FF` | 系统的 `.green`、`.red`、`.orange`、`.blue`;颜色给图标和底,字用 `.primary` | `color.md › System colors` |
| 白阶底、细边 | 白 6 / 8 / 14 / 20%,描边白 10% | `NSColor` 的系统填充色四档、`separatorColor` | 同上 |
| 辅助设置 | 没有任何处理 | 打开「增强对比度」或「降低透明度」时,玻璃换成不透明的窗口底色、边加重 | `accessibility.md`、`dark-mode.md` |

写死色值的代价已经看得到:苹果现在的深色红是 `#ff4245`、橙是 `#ff9230`,Vela 写死的是旧值。

### 2.2 去掉深色锁

`ChatWindowController.swift:99`、`TaskPanelController.swift:168`(`darkAqua`);`ChatView.swift:53`、`TaskPanelViews.swift:63`、`StatusPanelController.swift:286`、`PointingToolbar.swift:216`、`StateGallery.swift:71`(`.environment(\.colorScheme, .dark)`);`GlassStyle.swift:7` 的注释。「界面预览」页改成深浅各看得到一份。

写死的白:`ChatView.swift:83`(帆形 logo → `.primary`)、`ChatView.swift:750`(三个点)。`VoiceInputButton.swift:82` 的白色声纹条压在录音色上,两种外观都成立,可以不动。指点覆盖窗的笔迹是黑白双描边,画在任意桌面上,也不动。

### 2.3 颜色放哪

手机和 Mac 共用 `DESIGN.md` 头部的 `colors`,**原有的值一个都不改**(ADR-0027 第 12 节)。做法:

- 能用系统语义色的直接用系统的,不开令牌。
- 只有系统没有的才开令牌:琥珀的浅色值与增强对比度的值、深色玻璃的两档叠色。`DESIGN.md` 头部加一组 `colors.mac.*`(名字是我起的),写法仿照 `colors.mobile.*`,组下面只能再有一层名字(`colors.mac.glass-shade-top`,不能写成 `colors.mac.glass.shade-top`,生成器会拒绝)。生成器现在只认得 `mobile` 这个专用组,要在 `Tests/VelaTests/DesignTokensGenerator.swift` 与 `DesignTokensKotlinGenerator.swift` 加上 `mac`:只进 Swift、不进 Kotlin。
- 新建一个手写文件(建议 `Sources/StatusSurface/SurfaceColors.swift`),把现在 `DesignTokens.Colors` 里 Mac 用到的每一个都对到系统色或令牌:正文、说明、绿、红、橙、蓝、琥珀、录音色、四种淡底、四档填充、玻璃叠色、高光、细边。界面代码只从这里取。淡底用同一个颜色降不透明度,沿用现在的 22% 与 26%。深浅两值用 `NSColor(name:dynamicProvider:)` 合成一个。四档填充建议按次序对 `quaternarySystemFill`、`tertiarySystemFill`、`secondarySystemFill`、`systemFill`,实际浓淡没量,看图定。
- 琥珀在深色下仍是 `#FFB340`。浅色下它只有 1.1–1.6:1,起步用 `#7D5000`(浅色玻璃上算得 4.5–5.6:1),只给图标;淡底用原来的 `#FFB340` 降不透明度,不用褐色铺底——用户以前否过暖棕的底色。截图给他过目。
- 玻璃顶边的白色高光只在深色下画。投影(黑 50%)在浅色下多半太重,看图减。

### 2.4 状态色怎么用

规则一条,深浅通用:**字用 `.primary`,颜色只给图标、圆点和淡底。** 要改的地方:

- 放行卡按钮:`GateCardParts.swift:145-159`
- 「待放行」徽标:`CaptionSurface.swift:281-287`
- 任务卡状态徽标:`TaskCardRow.swift:154-168`;失败原因 `:131`(整段字改主色,前面加一个红色图标)
- 权限档选择器:`PermissionOptionsMenu.swift:43-45`
- 工具行出错的说明:`ChatView.swift:879`
- 设置页:`PermissionsSettingsPage.swift:22,43-44`、`ModelSettingsPage.swift:100`、`ProviderEditor.swift:148,209`、`AgentConfigSettingsPage.swift:158,212`、`SettingsEditor.swift:32`、`TriggersSettingsPage.swift:124,138`、`PhoneSettingsPage.swift:26,74,86`

设置窗口本来就没锁深色,却用着深色的色值,所以**系统是浅色时,这几页现在就看不清**(`PhoneSettingsPage.swift:74` 是 60% 的白字)。用户的 Mac 现在固定深色,他自己遇不到。

### 2.5 第三级文字

改成 `.secondary`:`ChatView.swift:142,784,789,819,827`、`TaskCardRow.swift:94,122,228,238,243`、`TaskPanelViews.swift:80,145`、`ComposerMenuList.swift:24`、`CaptionSurface.swift:150,241`。逐处判断:纯装饰、不读也不丢信息的可以留。

`TaskCardRow.swift:228` 的步骤行平时是 `.tertiary`、悬停亮到 `.secondary`;平时提到 `.secondary` 之后,悬停要跟着提到 `.primary`,不然悬停就没有变化了。`DESIGN.md`「控件的状态」里「平时几乎隐去的行只亮到说明文字的灰」那句一起改。

「始终允许会记住什么」那行(`GateCardParts.swift:80-82`)是放行前必须看清的,从 `.secondary` 提到 `.primary`。

### 2.6 要改的测试与文档

- `ChatStyleTests` **不会自己变红**:它读的是原来的 `Colors.Glass.shade*`,原令牌不动它就一直绿,但测的已经是 Mac 不再用的值。改成读新的叠色,断言的意图留着:中性、上浅下深、不压满、字读得清(叠黑不低于 25% / 50% 那两个下限是照旧材质定的,重定)。
- `DesignTokensTests`:加 `colors.mac.*` 进 Swift、不进 Kotlin 的断言。
- 六个测试文件的宿主视图固定了 `.dark`:`PermissionMenuTests`、`ChatWindowPinTests`、`ChatWindowLayoutTests`、`PermissionViewsTests`、`ChatStyleTests`、`GateCardPartsTests`。布局类的留着无妨,看颜色的要两种外观都跑。
- 新加一条扫描,放进 `DesignLiteralScanTests`:界面代码里不许再直接写 `DesignTokens.Colors.` 和 `Color.white`,`SurfaceColors.swift` 与 `VoiceInputButton.swift` 的声纹条除外。照现有扫描的办法认语法树,不按文本匹配,否则会误报指点覆盖窗和手机配对二维码里的 `NSColor.white`(那两处不用改)。
- 文档:`DESIGN.md` 的 Overview、Colors、「玻璃面怎么画」、按钮与徽标的组件说明;`docs/design/` 的 `chat-window.md:7`、`status-panel.md:7`、`pointing-toolbar.md:7` 写着「固定深色」;ADR-0027 加实施记录、更新第 12 节的冲突表。`CONTEXT.md:49` 写着「中性的深色玻璃」,同样要改。「Mobile (Android)」一节和手机照旧是深色。

### 2.7 验收

- 用第 1 节的量法重量新玻璃:深浅两种外观、三种桌面,`.primary` 都不低于 4.5;深色下 `.secondary` 不低于 4.5。
- 对话窗口、任务面板、状态浮窗(含放行卡)、设置窗口,深浅各截一张,亲眼看过。截图照 `ChatWindowSnapshotTests` 的办法:`VELA_CHAT_SHOTS=<目录> swift test --filter SnapshotTests`,它平时不跑,给了目录才开窗。现在只拍对话窗口(`header-fade` 合并后多一个设置窗口),只有白、黑两种底;深浅外观、任务面板和状态浮窗要自己补。
- 开着窗口切换系统深浅色,颜色当场跟着变。
- `git diff develop -- android/` 为空。

## 3. 第二批:窗口、面板与菜单

### 3.1 不在前台仍显示的面板(用户清单里的第四件)

苹果说应用不在前台时收起所有面板(`panels.md › Best practices`)。Vela 是后台助手,平时就不在前台,照字面做,听写反馈、放行、指点和任务看板都会看不见。

苹果给面板的定义是「与活动窗口或当前选区相关的补充控件」,Vela 这几样是跨应用的状态显示,不是这种东西。**我替他定的做法:行为不改,把例外写成规矩。** 在 `DESIGN.md` 和 ADR-0027 第 12 节写明:状态浮窗、指点工具栏与覆盖窗、任务面板不套用「不在前台就收起」,理由如上。上一次汇报里我建议过保留例外,他没有单独回应,只说「需要改」,所以这条要在汇报里放在最前面让他看到。

另一个做法是把任务面板改成普通窗口,没选:普通窗口被点到就会把 Vela 切到前台,干活的 Agent 正在操作的应用会被抢走(`TaskPanelController.swift:10,213-215`)。

### 3.2 新发现,建议一起改

| | 现状 | 改后 | 依据 |
|---|---|---|---|
| 设置窗口 | 最小化、缩放键可用 | 两个键变灰:`.windowMinimizeBehavior(.disabled)`,缩放同理用 `.windowResizeBehavior`(先确认不会连拖边改大小一起禁掉) | `settings.md › macOS` |
| 关闭键 | 对话窗口与任务面板藏掉系统的键,右上角自画一个 ✕(`ChatWindowController.swift:90-93`、`TaskPanelController.swift:160-162`) | 露出系统的关闭键,放左上角,删自画的 | `windows.md › Best practices` |
| 应用主菜单 | 只有自己加的「设置…」 | 加上对话窗口、任务面板开关与样式、重新开始对话 | `the-menu-bar.md` |
| 对话窗口的热键 | 拼在菜单标题里(`AppMenu.swift:69-78`) | 用 KeyboardShortcuts 包里的 `globalKeyboardShortcut(_:)` 显示在系统的键位列 | `menus.md` |
| 「重新开始对话」 | 主 Agent 忙时仍可点,点了才报错 | 忙时变灰 | `menus.md` |

关闭键单独一个提交:它改了用户定过的版面(关闭在右上角),大圆角卡片上系统键的位置也没试过,他不喜欢时要能单独撤回。

要先运行确认:系统自带的菜单是不是英文(`Info.plist` 里没有 `CFBundleDevelopmentRegion`,由 `scripts/build-app.sh` 生成);⌘W 能不能关对话窗口。

## 4. 第三批:读屏、键盘与点击区(全部新发现)

**先做**

1. 放行卡出现时读屏没有任何通知(`voiceover.md`)。进入待放行、出错时发 `AccessibilityNotification.Announcement`,不抢焦点。现在全仓只有命令弹窗会播报(`ComposerMenuModel.swift:335`)。
2. 浮窗上的「放行」挂着回车(`GateCardParts.swift:172`)。苹果不让破坏性动作当默认按钮(`buttons.md › Role`),放行的可能是任意命令。浮窗不接键盘,平时按不到;Vela 在前台时会不会误放行是推断,先试出来。建议去掉回车、保留 Esc 拒绝。ADR-0025 写着「回车是放行」,要同步改。
3. 任务卡停止键只有符号大小(`TaskCardRow.swift:107`),苹果的下限是 20×20(`accessibility.md › Mobility`)。只扩点击区,不撑高那一行。`DESIGN.md`「图标按钮」里的例外同时改掉。

**顺手做**

4. 文字行的点击区不足 20pt(推算):轮组头、工具组头、任务卡步骤行(`TaskCardRow.swift:204` 起的 `StepLine`)、模型限额的小箭头(`ProviderEditor.swift:121`)。
5. 读屏名称:任务卡只念任务号和状态,不念任务内容(`TaskCardRow.swift:68`);展开与收起没有报;工具行成败只靠图标;限额小箭头没有名字。
6. 指点工具栏装填着哪个只靠明暗(`PointingToolbar.swift:230-237`):加选中语义,图标换实心。
7. 对话输入框里 Tab 走不出去(`ChatInputField.swift:95`):命令弹窗没开时,Tab 与 ⇧Tab 移到上下一个控件。

## 5. 不做的

- **手机**:不在范围内,原有令牌不动。
- **主 Agent 运行时在输入卡片上加停止按钮**:苹果建议耗时操作能取消,现在有 Esc、点按热键和 /stop。这是加功能,不是改冲突,留给用户说。
- **「审批卡」与「放行卡」统一叫法**:`CONTEXT.md` 用前者,`DESIGN.md` 用后者。改名要用户点头。
- **「任务面板」改名**:苹果建议名字里不带「面板」,同样属于改名。
- **权限档下拉单换回系统菜单**:用户 2026-12-16 否过(ADR-0025)。
- **顶栏过渡换回系统自带的**:用户 2026-12-23 定的(ADR-0027 第 11 节),`feature/header-fade` 正在改。

## 6. 核过、符合的,不用重查

Liquid Glass 只用在输入卡片、下拉单和条上;字号最小 10pt、正文 13pt;减少动态效果已处理;置顶、关闭、语音、发送都有读屏名,置顶关闭 28pt;菜单栏图标是模板图,点开是菜单;⌘,与 ⌘Q;设置窗口标题随页变、记得上次的页;删除都有确认;命令弹窗与权限下拉单支持上下键、回车、Esc。

以上是读代码核的,没有开读屏上屏试。

## 7. 留给用户的

1. 打开系统的「增强对比度」「降低透明度」各看一眼(系统设置 → 辅助功能 → 显示)。这会改他整台 Mac 的样子,会话不替他开。
2. 浅色的琥珀、关闭键挪到左上角,看截图点头。
3. 3.1 的例外。
