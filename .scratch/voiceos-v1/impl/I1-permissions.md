# I1 Permissions 权限引导与巡检

Type: implement
Status: resolved
Blocked by: I0

## 任务

spec §4.14;ADR-0006/0007 的权限面。建 `Sources/Permissions/`:

- `PermissionStatus` 枚举每项:`screenRecording`(录屏与系统录音)/`deviceControl`(设备控制和数据访问)/`microphone` / `globeKeyHint`(🌐键→无操作,只能提示不可检测,标 `needsManualCheck`)。
- 检测:CGPreflightScreenCaptureAccess / CGRequestScreenCaptureAccess;AXIsProcessTrustedWithOptions(prompt);AVCaptureDevice.authorizationStatus;每项产出 `{ok, undetermined, denied}`。
- `PermissionCenter`(`@MainActor`):汇总状态 AsyncStream + `deepLink(to:)` 打开系统设置对应锚点(`x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture` 等)。
- denied 项文案显式说明「拒绝过不会再弹窗,需手动打开」(实测教训)。
- 菜单栏权限项联动:缺权限时菜单显示红点+缺失清单。

## 验收

- 单测:状态判定矩阵(注入假的 detector 闭包,覆盖 ok/undetermined/denied × 文案与 deepLink 字符串)。
- `swift build` + `swift test` 过;真机首启引导由人在 M1 集成票验。

## 参考

spec §4.14;票 06/10 的 TCC 教训(spikes 实测);ADR-0006/0007。
