import Testing
@testable import Permissions

/// 菜单权限清单(纯逻辑):每项一行,标题说清状态,缺失项可点(请求授权 / 去系统设置),按重要性排序。
struct PermissionMenuRowTests {
    private func report(_ item: PermissionItem, _ state: PermissionState) -> PermissionReport {
        PermissionReport(item: item, state: state)
    }

    @Test func rowPerStateSaysWhatToDo() {
        #expect(PermissionCopy.menuRow(for: report(.deviceControl, .ok))
                == PermissionMenuRow(item: .deviceControl, title: "✅ 设备控制和数据访问", action: nil))
        #expect(PermissionCopy.menuRow(for: report(.microphone, .undetermined))
                == PermissionMenuRow(item: .microphone, title: "⚠️ 麦克风:未授权 — 点此授权", action: .requestAuthorization))
        #expect(PermissionCopy.menuRow(for: report(.screenRecording, .denied))
                == PermissionMenuRow(item: .screenRecording, title: "⛔️ 录屏与系统录音:已拒绝 — 去系统设置开启", action: .openSettings))
        #expect(PermissionCopy.menuRow(for: report(.globeKeyHint, .needsManualCheck))
                == PermissionMenuRow(item: .globeKeyHint, title: "ℹ️ 🌐键设为「无操作」— 去键盘设置确认", action: .openSettings))
    }

    @Test func rowsOrderedByImportance() {
        let reports = PermissionItem.allCases.map { report($0, .ok) }
        #expect(PermissionCopy.menuRows(for: reports).map(\.item)
                == [.deviceControl, .microphone, .screenRecording, .globeKeyHint])
    }
}
