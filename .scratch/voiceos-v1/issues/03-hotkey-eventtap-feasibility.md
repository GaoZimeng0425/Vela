# 03 热键与 CGEventTap 可行性

Type: research
Status: resolved

## Question

Swift 下全局按键监听与拦截方案的事实性调研:

1. **CGEventTap**(active tap 可吞事件)vs Carbon `RegisterEventHotKey` vs `NSEvent.addGlobalMonitorForEvents`(只监听不能吞)——各自权限要求与能力边界;
2. **fn / Globe 键**:能否被 event tap 捕获甚至拦截?(fn 历史上是 modifier flag 而非 keycode;新版 macOS 对 fn/Globe 有 emoji 面板等系统占用)。原版 VoiceOS 用「按住 fn」做 Dictate、「按住 ⌃⌥」做 Agent、「fn+Space」做免提,说明有路——找到它走的具体机制(flagsChanged?IOHID?私有 API?);
3. **Secure Input**(密码框)对 tap 的影响与检测方式(原版 keyboard-listener 有 tap 延迟统计与自动重挂);
4. 据此推荐自建版的热键方案(不必然照抄原版键位,但「按住说话」的双键位 + 免提组合键这个交互骨架保留)。

产出:可行性结论(尤其 fn 键)+ 推荐热键方案清单 + 权限注意事项。

## Answer

> 调研方法:一手信源 = 本机 Xcode SDK 头文件(CGEventTypes.h / CGEvent.h / HIToolbox Events.h / Kernel IOLLEvent.h)+ 原版反编译产物 `research/main.decoded.js`(行号文内标注)+ rdev(Rust)源码;外部结论 = Apple 官方文档/论坛与 2024–2026 社区工程实践,逐条附信源。查不到可靠来源的明确标注「未查到」。

### TL;DR

- 三方案各司其职:**CGEventTap(active)是唯一能吞事件的**;Carbon `RegisterEventHotKey` 免 TCC 权限、Secure Input 免疫,但只能收注册过的组合键;`NSEvent.addGlobalMonitorForEvents` 只读且按键事件同样要辅助功能。自建版应 tap 为主、Carbon 兜底。
- **fn 键:有条件可行**。监听成熟可靠(flagsChanged + keycode 63/SecondaryFn,部分机器另有 keyDown 0xB3/179,双路监听去重);「吞掉 fn 并阻止 Globe 系统动作(表情面板等)」社区证据冲突、不可依赖,需配合系统设置「按下 🌐 键时→无操作」(或私有 `TISUpdateFnUsageType`)。原版 VoiceOS 正是这么实现的。
- Secure Input 会静默停止 keyboard tap 回调(检测:`IsSecureEventInputEnabled()`);Carbon 热键不受影响,可做兜底通道。

### 1. 三方案能力与权限对比

| | CGEventTap **active**(kCGEventTapOptionDefault) | CGEventTap ListenOnly | Carbon RegisterEventHotKey | NSEvent.addGlobalMonitorForEvents |
|---|---|---|---|---|
| 能力 | 全事件类型(keyDown/Up、flagsChanged、鼠标、滚轮);**回调返回 NULL 即吞掉事件**,也可改写后返回 | 同 active 的可见范围,只读 | 只收注册过的组合键按下/松开(kEventHotKeyPressed / kEventHotKeyReleased),看不到也拦不了其他按键 | 只读;Apple 文档明确 handler 不能修改或消费事件 |
| 权限 | **辅助功能**(Accessibility);注:Apple 未成文划分 active/listen-only 的权限(社区共识,见信源) | **输入监控**(Input Monitoring,kTCCServiceListenEvent,macOS 10.15 引入;官方探询 API `CGPreflightListenEventAccess`/`CGRequestListenEventAccess`) | **无 TCC 权限** | 按键类事件(keyDown 等)需**辅助功能**;纯鼠标事件不需要 |
| Secure Input 下 | keyboard 事件回调**停止派发**(tap 仍在、port 有效,只是不被调用) | 同左 | **不受影响**(实测) | 同样收不到按键 |
| fn 键 | 可监听(flagsChanged 63 + SecondaryFn;部分机器 keyDown 179) | 同左 | 不支持 fn(仅 ⌘⇧⌥⌃ + keycode 可注册) | 可观察到 flagsChanged 但无法拦截,无优势 |
| 主要坑 | 超时被禁用(kCGEventTapDisabledByTimeout/ByUserInput);ad-hoc 重签后**静默失效**;需独占 runloop 线程 | 同 tap | 必须主 runloop;**Sequoia(15)起注册必须含 ⌘ 或 ⌃**(仅 Shift/Option/无修饰不再允许) | 不吞键,能力天花板低 |

一手依据(SDK 头文件,本机 Xcode SDK 路径缩写 `$SDK` = `/Applications/Xcode.app/Contents/Developer/Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk`):

- `$SDK/.../CoreGraphics/CGEventTypes.h` L415–420:Default=active filter、ListenOnly=passive listener;L436–449:回调「return NULL if the event is to be deleted」——**吞事件的官方定义**。
- 同文件 L130–131:`kCGEventTapDisabledByTimeout` / `kCGEventTapDisabledByUserInput`——tap 被系统禁用的两个信号,可 `CGEventTapEnable` 重挂。
- 同文件 L462–473 + `CGEvent.h` L378–396:`CGGetEventTapList` 返回 `CGEventTapInformation{min/avg/maxUsecLatency}`——**原版「tap 延迟统计」的数据源**。
- `CGEvent.h` L398–408:`CGPreflightListenEventAccess` / `CGRequestListenEventAccess` / `CGPreflightPostEventAccess` / `CGRequestPostEventAccess`,全部 `API_AVAILABLE(macos(10.15))`——权限探询/请求的官方 API。
- `$SDK/.../HIToolbox/Events.h` L280:`kVK_Function = 0x3F`(63)。`HIToolbox.tbd` 导出符号:`_RegisterEventHotKey`、`_IsSecureEventInputEnabled`、`_EnableSecureEventInput` 等(现代 SDK 已删 Carbon 声明头,符号仍在,Swift 可 `import Carbon.HIToolbox` 调用)。
- `$SDK/.../Kernel/IOKit/hidsystem/IOLLEvent.h` L246–248:`NX_SECONDARYFNMASK = 0x00800000`;`CGEventTypes.h` L92:`kCGEventFlagMaskSecondaryFn = NX_SECONDARYFNMASK`。本机 Swift 实测 `NSEvent.ModifierFlags.function.rawValue = 0x800000`,与 CG 同位。
- Carbon 热键松开事件:`kEventHotKeyReleased` 真实存在且可用(SO 用例见信源),即 Carbon 也能做「按住」判定;但它不能吞键、不能用 fn。

### 2. fn / Globe 键可行性

**结论:监听 = 可行(成熟路径);拦截 = 有条件可行(吞 tap 层事件可行,但阻止系统 Globe 动作必须配合系统设置;外接键盘可能无 fn,必须留 fallback 键位)。**

机制分解(每条有据):

1. **fn 不是普通键**:不产生常规 keyDown,而是 flagsChanged——keyCode 63(`kVK_Function`)+ `kCGEventFlagMaskSecondaryFn`(0x800000)位翻转,按下/松开各一次(SO 69889105;常量见上文 SDK 依据)。历史上它一直是 modifier flag 而非独立 keycode。
2. **部分新硬件/系统还会发独立 keyDown**:keycode 0xB3(179)的 keyDown/KeyUp 与 flagsChanged 并存(社区报告;原版行为证实,见下)。179 无官方定义(**未查到** Apple 对 0xB3 的成文说明)。
3. **原版 VoiceOS 的确切机制(实锤,`research/main.decoded.js`)**:
   - Rust keyboard-listener 为 rdev 风格 CGEventTap:rdev 源码中 `listen()` = ListenOnly tap、`grab()` = active tap(吞事件 = 把事件 type 置 `Null`),`CGKeyCode 63 → Key::Function`;
   - 原版键名映射 `Function → "fn"`、`"Unknown(179)" → "fn_fast"`(L2025–2026):**同一物理按压产生两路事件**,JS 端 `isFnKeyAlias` 等价处理,并用时间窗抑制「fn_fast companion pulse」防重复触发(L95806–95812);
   - IPC `fn_passthrough` 随 `register_hotkeys` 下发(L96503–96508):fn 注册为触发键时,按每模式设置决定 tap **放行还是吞掉** fn 事件——两种模式都实现了(具体哪个是出厂默认,因设置键名被混淆无法确证);
   - 默认键位:Dictate=按住 fn、Agent=按住 ⌃⌥、免提=fn+Space(L1743–1786);「按住 fn」判定 = flagsChanged down→up 区间。
   - 佐证其走的是 CGEventTap 而非 IOHID:整个 listener 与 Carbon 热键同进程,事件流含 keydown/keyup/flagsChanged 语义且可吞可放行。
4. **拦截的真实边界**:
   - 吞掉发往应用的 fn 事件:active tap 返回 NULL 即可。zeldaFlow 实践:session 抑制 tap 返回 nil「before HIToolbox sees it」,表情面板不弹出;Keyboop 亦声称吞 Globe 事件成功。
   - 但 OpenWhispr 结论相反:系统 Globe 动作在 tap 层之下触发,拦不住(lexicon issue #6 记录了这对冲突证据)。Apple 无官方文档 → **不能假设拦得住**。
   - 稳妥路径:引导用户把「系统设置 → 键盘 → 按下 🌐 键时」设为「无操作」(官方选项:更改输入源 / 显示表情与符号 / 开始听写 / 无操作);或用私有 `TISUpdateFnUsageType` 自动设置(OpenWhispr/Keyboop 在用;社区警告崩溃后可能让 Globe 键永久失效)。
   - 「按两次 fn 开始听写」系统设置与「双击 fn」手势直接冲突,启用 fn 手势需要求用户关闭该选项。
   - 外接非 Apple 键盘可能根本没有 fn 键(lexicon 实测 Logitech 无)→ 必须提供 fallback(同类产品 Wispr Flow 用 ⌃⌥)。
   - Karabiner 层面的旁证:fn/Globe 作为**输出**键受限(Karabiner-Elemente #3940),合成 fn 事件不可靠——只影响「程序注入 fn」,不影响监听。

### 3. Secure Input:影响与检测

- **现象**:任一进程启用 Secure Input(密码框、锁定态密码管理器等)后,keyboard event tap「保持安装且 enabled、mach port 有效,但回调不再被调用」(Ghostty #14232 实测,含 CleanMyKeyboard 交叉验证)。系统快捷键(⌘Space)与 Shottr 的 Carbon 热键**继续工作**——Carbon 通道不受影响。
- **检测**:`IsSecureEventInputEnabled()`(HIToolbox 导出,符号已在本机 SDK tbd 验证)。定位肇事进程:私有 `kCGSSessionSecureInputPID`(10.14 有报错 PID 的 bug,OpenRadar 48953777)或 `sudo lsof /dev/console`(Keyboard Maestro 的做法)。
- **原版处理**:listener 检测上报 JS;JS 侧只屏蔽「含普通键」的快捷键(`isShortcutBlockedBySecureInput`,L69369–69377),纯修饰键(fn、⌃⌥)快捷键不屏蔽——设计含义:修饰键/flagsChanged 通道在 Secure Input 下仍被原版认为可用(此点为原版行为推断,**未查到** Apple 官方确认)。
- **tap 自动重挂**:处理 `kCGEventTapDisabledByTimeout`(`CGEventTapEnable` 重新启用)+ 回调心跳超时重装(原版:heartbeat checker、listener 崩溃 1s 后重启且录音中保留按键状态,L95400–95411、L96440–96467)。

### 4. 推荐热键方案(自建版,Swift 单 helper 进程)

交互骨架保留:两个「按住说话」键位 + 免提组合键。

| 槽位 | 推荐默认 | 机制 | 说明 |
|---|---|---|---|
| 按住说话 A | **fn(按住)** | session 级 active CGEventTap:**双路监听** flagsChanged(63 + SecondaryFn)与 keyDown(0xB3/179),按住 ≥300ms 开录,松开结束 | fn 事件默认**放行不吞**(保住 Globe/亮度键原生行为),安装时引导「按下 🌐 键时→无操作」并检测该设置;双路事件做伴随脉冲去重(抄原版) |
| 按住说话 B(兜底/外接键盘) | **⌃⌥(按住)** | 同一 tap,修饰键组合 | 非 Apple 键盘无 fn 的 fallback;与原版 Agent 键位一致 |
| 免提组合键 | **⌘⌥Space** 或 fn+Space | tap 匹配 + Carbon `RegisterEventHotKey` **双注册** | Carbon 侧含 ⌘/⌃ 天然满足 Sequoia 15+「须含非 Shift/Option 修饰」新规;Secure Input 时 Carbon 通道兜底 |
| 双击手势(可选) | 双击 fn 进免提 | tap 计时窗口(≥500ms) | 需关闭系统「按两次 fn 听写」;zeldaFlow 经验:窗口太窄(0.25/0.35s)几乎无法触发,放宽到 0.3/0.6s |

工程必备(原版同款,缺一不可):

- **tap watchdog**:处理 `kCGEventTapDisabledByTimeout` 重启用;事件流心跳超时则销毁重装;`CGGetEventTapList` 上报延迟做可观测性。
- **stuck-key 检查**:定时器(原版 5s 超时)重置 pressedKeys,防「按键卡住」假触发(L95453–95457)。
- **Secure Input 轮询**(`IsSecureEventInputEnabled`)+ UI 提示 + 免提组合键切 Carbon 兜底。
- **合成事件自环防护**:自己注入的 ⌘V 打标记(tap 侧忽略),否则注入会触发自己的 tap(zeldaFlow 用固定 source 标记;原版注入器与 listener 分进程,同样需要)。
- **签名注意**:ad-hoc 重签会**静默杀死** active tap(多个独立来源)→ dev 阶段固定签名身份;启动时 `AXIsProcessTrustedWithOptions` 主动弹辅助功能授权。
- **权限清单**:用户只需授一项**辅助功能**(监听+注入都覆盖);注入 ⌘V 属合成事件,如遇问题用 `CGPreflightPostEventAccess` 预检。输入监控(Input Monitoring)只在纯 ListenOnly 方案下才需要,自建版不采用。

### 5. 信源

一手(本机 SDK 与仓库内):

- `$SDK/System/Library/Frameworks/CoreGraphics.framework/Versions/A/Headers/CGEventTypes.h`、`CGEvent.h`(tap 选项、NULL 吞事件、DisabledByTimeout、CGGetEventTapList、CGPreflight/Request*Access)
- `$SDK/System/Library/Frameworks/Carbon.framework/Versions/A/Frameworks/HIToolbox.framework/Versions/A/Headers/Events.h`(kVK_Function=0x3F)及 `HIToolbox.tbd`(RegisterEventHotKey / IsSecureEventInputEnabled 导出符号)
- `$SDK/System/Library/Frameworks/Kernel.framework/Versions/A/Headers/IOKit/hidsystem/IOLLEvent.h`(NX_SECONDARYFNMASK=0x008000)
- `research/main.decoded.js`(原版机制,L1743–1786/2025–2026/69350–69378/95642–95662/95806–95812/96440–96508)
- rdev 源码 https://github.com/Narsil/rdev(`listen`/`grab` 的 tap 实现、FUNCTION=63)

外部:

- Apple 支持:fn 键与「按下 🌐 键时」选项 https://support.apple.com/en-us/102439
- Apple 文档:NSEvent.addGlobalMonitorForEvents https://developer.apple.com/documentation/appkit/nsevent/addglobalmonitorforevents(matching:handler:)
- Apple 开发者论坛 #763878(Sequoia 热键须含非 Shift/Option 修饰)https://developer.apple.com/forums/thread/763878
- SO:How to detect fn key press in Swift https://stackoverflow.com/questions/69889105/how-to-detect-fn-key-press-in-swift
- SO:Input Monitoring 背后的 API(10.15)https://stackoverflow.com/questions/58670785/which-api-is-behind-the-privacy-feature-input-monitoring-in-the-security-syste
- SO:keyDown 不进全局 monitor(需辅助功能)https://stackoverflow.com/questions/79757466/keydown-events-in-swift-not-registering-when-using-addglobalmonitorforevents
- SO:kEventHotKeyReleased 用例 https://stackoverflow.com/questions/1603030/how-to-monitor-global-modifier-key-state-in-any-application
- Ghostty 讨论 #14232(Secure Input 断 tap、Carbon 免疫)https://github.com/ghostty-org/ghostty/discussions/14232
- lexicon issue #6(fn 捕获调研:emoji 拦截冲突证据、TISUpdateFnUsageType、外接键盘无 fn)https://github.com/jparker2006/lexicon/issues/6
- zeldaFlow ADR-0003(fn 抑制 tap 按住说话:吞事件实践、watchdog、合成标记、ad-hoc 签名杀 tap)https://github.com/zeldaLabs/zeldaFlow/blob/main/docs/adr/0003-fn-key-hotkey-via-suppressing-event-tap.md
- OpenRadar 48953777(kCGSSessionSecureInputPID 报错 PID)https://github.com/lionheart/openradar-mirror/issues/21098
- 《Assistive Application Programming Guide for macOS》(10.14 起 active tap 需授权;镜像 PDF)https://forum.latenightsw.com/uploads/short-url/bx3PJs6gEcu6quDvl8GHgzJeRG2.pdf
- SentinelOne:Catalina 输入监控 TCC https://www.sentinelone.com/blog/7-big-security-surprises-coming-to-macos-10-15-catalina
- Eternalstorms:Sequoia 禁 Option/Shift-only 快捷键 https://blog.eternalstorms.at/2024/09/23/keyboard-shortcuts-using-option-and-or-shift-modifiers-only-no-longer-allowed-on-macos-sequoia
- sindresorhus/KeyboardShortcuts#176(同上佐证)https://github.com/sindresorhus/KeyboardShortcuts/issues/176
- nick-liu.com:Tahoe 合成事件/TCC 三桶(Accessibility、PostEvent、ListenEvent)https://nick-liu.com/posts/tahoe-hotkey-dead-end
- danielrafel:CGEvent tap 与签名的静默失效竞态 https://danielrafel.me/til/2026/02/19/cgevent-taps-and-code-signing-the-silent-disable-race
- Karabiner-Elements #3940(fn/Globe 作为输出键受限)https://github.com/pqrs-org/Karabiner-Elements/issues/3940

未查到(如实标注):

- Apple 对 active vs listen-only tap 权限划分的成文规定(仅有社区共识 + 10.15 探询 API 的存在佐证);
- Secure Input 期间 flagsChanged/修饰键事件是否仍派发给 tap 的官方说明(仅原版行为推断);
- keycode 0xB3/179 的官方定义(仅社区报告与原版行为佐证)。
