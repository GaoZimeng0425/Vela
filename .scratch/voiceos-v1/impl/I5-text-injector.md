# I5 TextInjector 文本注入器

Type: implement
Status: resolved
Blocked by: I0

## 任务

spec §4.5;ADR-0007。建 `Sources/TextInjector/`,**从两个来源迁移而非重写**:

- spike `spikes/text-injector/Sources/injector/main.swift`(五通道矩阵与配方)
- 生产参照 `~/Documents/Learn/macos/NemoNoise/NemoNoise/Services/Output/TextInjector.swift`(结构、axHostile 名单、校验)

实现 `TextInjecting` 协议(spec 签名,含 `replaceSinceCapture(with:)`):三级回落 AX 直写(前后校验)→ ⌘V(`.hidSystemState` 源 + `.cghidEventTap` + 单事件 cmd flags,V=virtualKey 9,down/up ~2.5ms)→ 逐字符 keyboardSetUnicodeString(0xCC)。axHostile(Electron/微信)直跳第 2 级;安全字段跳过并上报 `skippedSecureField`。剪贴板写完做**恢复策略**:注入前暂存原剪贴板,注入后恢复(听写高频,不能常驻污染)。

## 验收

- 单测:Mock AX 树(自建小型 in-memory AXElement 协议)覆盖——回落顺序、假成功检出(before/after 不等→降级)、axHostile 跳过、安全字段、replaceSinceCapture 删除区间计算、剪贴板恢复。
- `swift test` 过;广覆盖 HITL(备忘录/Safari/Chrome/微信/终端/Xcode × 中/英/混合/多行/500 字)由人在 M1 集成票跑。

## 参考

spec §4.5;ADR-0007(配方细节全在里面);NemoNoise TextInjector(只读参照,不复制依赖)。
