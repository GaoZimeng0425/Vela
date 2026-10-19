# HotkeyCenter

热键中心。spec §4.2;ADR-0006;工单 `.scratch/vela-v1/impl/I2-hotkey-center.md`。

## 分层

```
CGEventTap(listenOnly) ──收──▶ TapInbox.translate ──▶ RawKeyEvent ──▶ HotkeyEngine(纯逻辑) ──▶ AsyncStream<HotkeyEvent>
        ▲                       截止 tick(nextDeadlineMs)──▶ RawKeyEvent.tick ──┘      │
        └── TapWatchdog(1s 轮询,失效 ≤2s 重装,计数可测)◀──────────────────────────────┘ 防自环(senderPID == ownPID 即丢)
```

- `PublicAPI.swift` — `HotkeyKind` / `HotkeyEvent` / `HotkeySourcing` 协议(I0 冻结;工单 08 增补点按 / 作废两类事件)。
- `RawEvents.swift` — `RawKeyEvent` / `RawEventFlags`:与 CoreGraphics 解耦的中性原始事件,
  位布局同 `CGEventFlags`;单测用合成序列注入 engine。
- `HotkeyEngine.swift` — 纯逻辑:fn 双路去重(flagsChanged 63 + keyDown 0xB3/0xA0,
  ≤300ms 窗口合并、按下/松开配对)、⌃⌥ 组合 agentDown/Up、⌘⌥Space → toggleHandsFree、
  防自环、autorepeat 过滤。**确认式按下**(工单 08):按下先待定,按住到阈值(默认 150ms)才发 Down;
  待定期出现普通键 = 别的软件的组合键,全程不发;确认后出现普通键 → 作废 Abort(之后不发 Up);
  阈值内松开 → 点按。引擎无时钟依赖,时间由事件时间戳与收发层喂入的 tick 推进。
- `TapWatchdog.swift` — tap 失效检测决策(Hooks 注入,重装计数暴露给测试)。
- `EventTapHotkeySource.swift` — `HotkeySourcing` 真实现:CGEventTap(session, listenOnly,
  additive 观察不拦截)+ 专用 runloop 线程 + watchdog 定时器;`AXIsProcessTrusted` 为 false
  时 `init` 抛 `HotkeyError`(description 带指引,不静默)。按 `nextDeadlineMs` 安排截止 tick;
  tick 与事件同一时钟(CLOCK_UPTIME_RAW,实测与 CGEvent.timestamp 偏差 <1ms)。阈值由组装层经
  `init(config:)` 注入(App 读用户默认值 `vela.hotkeyHoldThresholdMs`)。

## 单测边界

tap 层不做单测(单测进程装不上 tap);engine 与 watchdog 全量单测覆盖工单验收条目。
真机三键触发在 M1 集成票 HITL 清单验证。

## 已知取舍

- 工单原文「0xB3 与 179」实为同一 keycode(0xB3 == 179);另按 ADR-0006 背景补听 0xA0。
- fn 双路窗口边界取 **≤300ms 合并**;超窗且未收到松开时,engine 先补 dictateUp 再发
  dictateDown(修复物理按下/松开的配对)。确认式按下之后的不变式:Down 之后必有 Up 或 Abort 恰好其一。
