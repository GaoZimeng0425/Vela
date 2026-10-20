# HotkeyCenter

热键中心。spec §4.2;ADR-0012(取代 ADR-0006);M2 工单 08 / 17 / 18。

## 分层

```
设置窗口 HotkeyRecorder(包 KeyboardShortcuts.Recorder)──录制──▶ 用户默认值(库自管)
KeyboardShortcuts(Carbon 全局热键,独占、无需权限)──keyDown/keyUp──▶ GlobalHotkeySource
        ──▶ HotkeyEngine(按住手势纯逻辑)──▶ AsyncStream<HotkeyEvent>
               ▲ 截止 tick(nextDeadlineMs)┘
```

- `PublicAPI.swift` — `HotkeyKind` / `HotkeyEvent` / `HotkeySourcing` 协议(@MainActor;`reconfigure` 热替换阈值,
  `releaseAll` 在组合被改 / 清掉时收尾进行中的按住)。
- `HotkeyEngine.swift` — `HotkeyAction`(按住听写 / 按住 Agent / 免提切换)与按住手势纯逻辑:
  **确认式按下**(按住到阈值才发 Down,阈值内松开 → 点按,松开时 tick 迟到先补 Down);免提按下即切换。
  松开丢了的兜底:已按住又来按下(组合不会连发)→ 先补松开再算新的按下;`releaseAll` 补齐所有已确认的松开。
  无时钟依赖,时间由调用方传入的时间戳与按 `nextDeadlineMs` 喂的 tick 推进。
- `HotkeyRegistration.swift` — 三个 `KeyboardShortcuts.Name`(不设初始组合)、当前组合的显示文字、录制校验(三个热键不得重复)。
- `HotkeyRecorder.swift` — 设置窗口用的录制控件(KeyboardShortcuts.Recorder + 上述校验);库类型不出本模块。
- `HotkeyPreferences.swift` — 确认阈值的用户默认值(`vela.hotkeyHoldThresholdMs`,0…600,缺省 150)。
- `GlobalHotkeySource.swift` — `HotkeySourcing` 真实现:订阅三个组合的事件喂给引擎,按截止排 tick。

## 单测边界

引擎、录制校验、阈值存储全量单测;KeyboardShortcuts 的注册 / 事件接线与设置窗口不做单测,真机验证。

## 已知取舍

- 组合键独占,所以没有「组合键让路 / 作废」;代价是按住说话要按两个键。
- 按住时先松修饰键、普通键还按着,系统可能开始连发该普通键(组合键做按住说话的通病)。
- Agent 注入的按键恰好等于用户录的组合时会触发自己的热键(原 CGEventTap 的防自环已随之删除)。
