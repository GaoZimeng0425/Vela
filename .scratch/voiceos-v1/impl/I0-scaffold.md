# I0 应用脚手架(SwiftPM 多 target + AppShell 骨架)

Type: implement
Status: resolved
Blocked by: (无,起点)

## 任务

按 spec §2/§3.1 与 ADR-0001/0002/0003 建立可编译可运行的应用骨架:

- 仓库根建 `Package.swift`(swift-tools-version 6.0,platforms 尽量 `.macOS(.v27)`,不行退 `.v26` 并记录):executable target `VoiceOS`(app 入口)+ 库 target 每模块一个:`HotkeyCenter` `AudioIn` `Transcriber` `TextInjector` `StatusSurface` `Permissions` `Session`(目录 `Sources/<Module>/`)。
- `Sources/VoiceOS/main.swift`:NSApplication `.accessory` 策略 + MenuBarExtra 风格菜单栏常驻(SwiftUI App 或 AppKit 菜单均可,菜单含:模式状态只读项/权限状态项/退出 ⌘Q 生效);app 名 VoiceOS。
- `AppEnvironment`(在 VoiceOS target 内):持有全部适配器协议的容器,组装是全仓唯一允许引用具体实现的地方;M1 先放各模块的**占位实现**(每个库 target 提供一个 `Unavailable`/`Noop` 占位类型,注明 TODO ticket 号),保证骨架可启动、编译期证明解耦。
- 模块目录内各放一个 `README.md`(一句话职责 + 指回 spec §4.x)。
- `swift build` 通过;`swift run VoiceOS` 启动后菜单栏出现图标即算(启动由人验)。

## 验收

- `swift build` 零错误;每个 target 有至少一个占位类型与 README。
- 菜单栏图标可见,⌘Q 退出不误触(菜单显式退出)。
- 提交信息:`I0 脚手架:SwiftPM 多 target + AppShell`
