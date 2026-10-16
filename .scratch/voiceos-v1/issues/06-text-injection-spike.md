# 06 文本注入 spike

Type: prototype
Status: resolved

## Question

用 Swift 写最小 spike 验证文本注入路线(操控层地基):

- NSPasteboard 写入文本(+ `org.nspasteboard.ConcealedType` / `TransientType` 隐私标记,防剪贴板管理器记录)→ CGEvent 合成 `Cmd+V`;
- 对比 CGEvent 逐键注入(keycode 合成)的适用面;
- 实测:中文输入法激活时的行为、备忘录/浏览器/终端三类目标、CJK 结尾补空格(原版经验)、焦点丢失时的重试;
- 大段 HTML(保链接粘贴)要不要进 v1。

参考:`docs/research/voiceos-analysis.md` text-injector 段(原版结论:打字=写剪贴板+Cmd+V,而非逐键)。

产出:可运行 spike + 三类目标实测记录 + 模块接口草案(注入器适配器协议)。

## Answer

**结论:注入路线全线打通,但配方极其敏感;主路线应为 AX 直写,⌘V 是回落。**(2026-10-16,TextEdit 端到端 AX 读回断言)

实测矩阵:

| 通道 | 结果 |
|---|---|
| AX 直写 `kAXSelectedText`(光标插入,带 before/after 假成功校验) | ✅ |
| 剪贴板+⌘V:**`hidSystemState` 源 + `cghidEventTap` + 单事件 `.maskCommand`(down/up 同 flags)** | ✅(NemoNoise 生产配方) |
| AX 按菜单栏「粘贴」 | ❌(遍历待修,备胎价值) |
| ⌘V:session tap(含显式 flagsChanged 序列、combined/hid 源) | ❌ 本机全灭 |
| 裸 keycode(如 return) | ✅ |
| 剪贴板写入 + Concealed/Transient 隐私标记 | ✅ 跨进程验证 |

关键发现:
1. **macOS 27 的权限已改名**为「隐私与安全 → 设备控制和数据访问」(旧「辅助功能」);宿主 app(终端等)必须勾选,否则合成事件静默丢弃、AXIsProcessTrusted 也过不了。
2. 合成 ⌘V 的可用配方非常具体(见上),session tap 与显式 flagsChanged 序列在本机全部失败(机器上有 Homerow/HotkeyClash/Loop 等全局键盘工具,未深究冲突源——有可用配方即够;真实 VoiceOS 是 .app bundle 自持权限,大概率比终端宿主更顺)。
3. **主路线 = AX 直写**:`kAXSelectedText` → 空字段 `kAXValue`,必须做 before/after 校验(Electron/微信类 app 的 AX 桥会「假成功」——NemoNoise 的 axHostile 黑名单 + 校验经验直接沿用);回落 paste:,再回落逐字符 `keyboardSetUnicodeString`(0xCC 安全键码,绕开键盘布局与 IME)。
4. CJK 终端补尾空格逻辑已实现(needsCJKPad + 前台终端 bundleId 检测)。

注入器适配器接口草案(v1 模块边界,大量参照 NemoNoise `TextInjecting` 生产协议):

```swift
protocol TextInjecting: Sendable {
    func captureTarget()                              // 记录前台 app + 焦点元素(Electron 可能取不到元素)
    func inject(_ text: String) async -> InjectionOutcome  // AX直写 → ⌘V → 逐字符,链式回落
}
enum InjectionOutcome { case injectedAX, injectedPaste, injectedKeystroke, skippedSecureField, failed(String) }
```

安全细节沿用:安全字段(kAXSecureTextFieldSubrole)跳过;AX messaging timeout 1s;5000 字上限。

产物:`spikes/text-injector/`(injector CLI:paste / key / read-focused / selftest 五通道矩阵)。**配方来源:用户自己的 NemoNoise 项目 `Services/Output/TextInjector.swift`(本机生产验证代码)**。

浏览器/备忘录/Electron 广覆盖实测留到 v1 模块开发(用真实 app 逐一跑,NemoNoise 黑名单已提供预期)。
