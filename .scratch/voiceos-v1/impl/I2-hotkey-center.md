# I2 HotkeyCenter 热键中心

Type: implement
Status: resolved
Blocked by: I0

## 任务

spec §4.2;ADR-0006。建 `Sources/HotkeyCenter/`:

- `HotkeyEvent`(dictateDown/Up、agentDown/Up、toggleHandsFree)+ `HotkeySourcing` 协议 + `AsyncStream` 输出。
- `CGEventTap` 自建:additive 观察模式(listenOnly)、tap watchdog(检测失效 ≤2s 重装,可用 `CGEventTapEnable` 轮询 + 重装计数暴露给测试)、**防自环**(忽略本 pid 发出的事件)。
- 双路去重:flagsChanged(keycode 63)与 keyDown(0xB3 与 179 两个码都听)300ms 窗口合并为一次按下;按下/松开配对。
- 三注册:fn(上述双路)、⌃⌥(flagsChanged 组合)、⌘⌥Space(keyDown,免提切换)。
- 需要权限:`AXIsProcessTrusted` 为 false 时事件流抛错并给出指引(不静默)。

## 验收

- 单测(重点):合成 CGEvent/逻辑层序列注入 `HotkeyEngine`(把纯逻辑从 tap 剥出来,tap 只收发):双路去重、按下/松开配对、⌃⌥ 与 ⌘⌥Space 判定、300ms 窗口边界、防自环过滤(pid 判断)。
- watchdog 单测:人为失效信号注入后重装调用计数 +1。
- 真机三键触发由人验(M1 集成票 HITL 清单)。

## 参考

spec §4.2;ADR-0006;逆向报告 fn 机制(docs/research/voiceos-analysis.md);spike 无现成实现,纯新写。
