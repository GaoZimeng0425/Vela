# ADR-0007:文本注入 = AX 直写 → ⌘V 合成 → 逐字符,三级回落

- 状态:已接受(2026-10-16,票 06 spike 实测)
- 关联:spike `spikes/text-injector/`(五通道矩阵);配方来源 = 用户自己的 NemoNoise `TextInjector.swift`(生产验证)

## 背景

把文字放进当前焦点输入框,候选通道:AX 直写、剪贴板+⌘V 合成、keyboardSetUnicodeString 逐字符。实测矩阵(本机,macOS 27):AX 部分应用假成功(Electron/微信静默 no-op);⌘V 合成对 source/tap/flags 组合极度敏感——**只有 `.hidSystemState` 源 + `.cghidEventTap` + 单事件 `.maskCommand`(down/up 都带)成立**,session tap 与显式 flagsChanged 序列全灭;逐字符最稳但慢。

## 决策

`TextInjector` 适配器三级回落,每级带**前后校验**(AX 读回确认文字真的进去了,防假成功):

1. **AX 直写**(主):焦点元素 `kAXSelectedText` 写入;空字段回落 `kAXValue`;before/after 读回比对;
2. **⌘V**:写剪贴板 → `.hidSystemState` + `.cghidEventTap` + 单事件 cmd flags(V 键 virtualKey 9,down/up 间隔 ~2.5ms);
3. **逐字符** `keyboardSetUnicodeString`(safeVirtualKey 0xCC)。

Electron/微信等 axHostile 名单(NemoNoise 已有)直接跳过第 1 级。

## 后果

- 正面:已实测;安全字段(`AXIsTextFieldSecure`)跳过并上报;NemoNoise 生产同款,坑已知。
- 负面:第 2 级配方与机器上的全局键盘工具(Homerow/HotkeyClash 等)相关,换机需复测;注入结果带 outcome 枚举,失败要显式冒泡到 UI,不静默。
- 权限:macOS 27 的「隐私与安全 → 设备控制和数据访问」(旧「辅助功能」),主 app 必须勾选,合成事件否则静默丢弃。
