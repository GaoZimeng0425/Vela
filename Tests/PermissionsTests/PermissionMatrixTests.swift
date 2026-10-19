import Testing
@testable import Permissions

/// 工单验收:状态判定矩阵(注入假 detector 闭包,覆盖 ok/undetermined/denied × 文案)。
@MainActor
struct PermissionMatrixTests {

    nonisolated static let triStates: [PermissionState] = [.ok, .undetermined, .denied]

    @Test(arguments: PermissionItem.allCases, triStates)
    func injectedStatePassesThroughSnapshot(item: PermissionItem, state: PermissionState) async {
        let center = PermissionCenter(
            detectors: .constant { $0 == item ? state : .ok },
            opener: { _ in true }
        )
        let reports = await center.snapshot()

        #expect(reports.count == PermissionItem.allCases.count)
        #expect(reports.first { $0.item == item }?.state == state)
        #expect(reports.filter { $0.item != item }.allSatisfy { $0.state == .ok })
    }

    @Test(arguments: PermissionItem.allCases, triStates)
    func guidanceCopyMatchesState(item: PermissionItem, state: PermissionState) {
        let copy = PermissionCopy.guidance(for: PermissionReport(item: item, state: state))
        switch state {
        case .ok:
            #expect(copy.contains("已授权"))
        case .undetermined:
            #expect(copy.contains("尚未授权"))
            #expect(copy.contains("确认框"))
        case .denied:
            // 工单硬性要求:显式说明「拒绝过不会再弹窗,需手动打开」
            #expect(copy.contains("拒绝过不会再弹窗,需手动打开"))
        case .needsManualCheck:
            break // 矩阵不覆盖,单独用例见下
        }
    }

    @Test func titlesAreDistinctAndNamed() {
        let titles = PermissionItem.allCases.map { PermissionCopy.title(for: $0) }
        #expect(Set(titles).count == titles.count)
        #expect(PermissionCopy.title(for: .screenRecording).contains("录屏"))
        #expect(PermissionCopy.title(for: .deviceControl).contains("设备控制"))
        #expect(PermissionCopy.title(for: .microphone).contains("麦克风"))
        #expect(PermissionCopy.title(for: .globeKeyHint).contains("🌐"))
    }

    @Test func globeKeyHintAlwaysNeedsManualCheckAndDoesNotBlock() async {
        // 真实现只读预检(不弹窗):🌐键恒 needsManualCheck,不随机器状态变化
        let center = PermissionCenter(detectors: .system(), opener: { _ in true })
        let reports = await center.snapshot()

        #expect(reports.first { $0.item == .globeKeyHint }?.state == .needsManualCheck)
        #expect(PermissionSummary.manualHints(in: reports).map(\.item) == [.globeKeyHint])

        // 红点判据:仅剩 🌐键提示(其余全 ok)→ 绿灯
        let globeOnly = [PermissionReport(item: .globeKeyHint, state: .needsManualCheck)]
        #expect(PermissionSummary.isAllSatisfied(in: globeOnly))
        #expect(!PermissionSummary.hasBlocking(in: globeOnly))
    }

    @Test func manualCheckCopyPointsAtKeyboardSettings() {
        let copy = PermissionCopy.guidance(for: PermissionReport(item: .globeKeyHint, state: .needsManualCheck))
        #expect(copy.contains("无法自动检测"))
        #expect(copy.contains("键盘"))
        #expect(copy.contains("无操作"))
    }

    /// 红点 + 缺失清单汇总矩阵。
    @Test func summaryMatrix() {
        let reports: [PermissionReport] = [
            PermissionReport(item: .screenRecording, state: .ok),
            PermissionReport(item: .deviceControl, state: .denied),
            PermissionReport(item: .microphone, state: .undetermined),
            PermissionReport(item: .globeKeyHint, state: .needsManualCheck),
        ]
        #expect(PermissionSummary.actionableMissing(in: reports).map(\.item) == [.deviceControl, .microphone])
        #expect(PermissionSummary.hasBlocking(in: reports))
        #expect(!PermissionSummary.isAllSatisfied(in: reports))
        #expect(PermissionSummary.manualHints(in: reports).map(\.item) == [.globeKeyHint])

        // 全 ok(+🌐提示)→ 绿灯
        let allOk: [PermissionReport] = [
            PermissionReport(item: .screenRecording, state: .ok),
            PermissionReport(item: .deviceControl, state: .ok),
            PermissionReport(item: .microphone, state: .ok),
            PermissionReport(item: .globeKeyHint, state: .needsManualCheck),
        ]
        #expect(PermissionSummary.actionableMissing(in: allOk).isEmpty)
        #expect(PermissionSummary.isAllSatisfied(in: allOk))
        #expect(!PermissionSummary.hasBlocking(in: allOk))

        // 空清单 → 视为不缺
        #expect(PermissionSummary.actionableMissing(in: []).isEmpty)
        #expect(PermissionSummary.isAllSatisfied(in: []))
    }
}
