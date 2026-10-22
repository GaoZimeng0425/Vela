import Foundation
import AgentCore
import StatusSurface

/// 门控放行的面板实现(ADR-0008):浮窗出放行/取消按钮,等用户点,30s 超时 = 取消。
/// 任务被取消(新会话/打断)时立即以「取消」返回,不白挂。
@MainActor
public final class PanelApprover: Approving {
    private let status: any StatusPresenting
    private let timeout: Duration
    private var pending: CheckedContinuation<Bool, Never>?
    private var timeoutTask: Task<Void, Never>?

    public init(status: any StatusPresenting, timeout: Duration = .seconds(30)) {
        self.status = status
        self.timeout = timeout
        status.onGateDecision = { [weak self] approved in self?.userDecided(approved) }
    }

    public func approve(reason: String) async -> Bool {
        resolve(false)  // 同一时刻只允许一个待放行;旧的作废
        status.show(.executing(label: reason, awaitingApproval: true))
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                pending = continuation
                timeoutTask = Task { [weak self, timeout] in
                    try? await Task.sleep(for: timeout)
                    guard !Task.isCancelled else { return }
                    self?.resolve(false)
                }
                if Task.isCancelled { resolve(false) }
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.resolve(false) }
        }
    }

    /// 面板按钮:放行后立即把「待放行」换成执行中,别让面板停在待放行态(工具执行期间可能要几秒)。
    private func userDecided(_ approved: Bool) {
        guard pending != nil else { return }
        resolve(approved)
        if approved { status.show(.executing(label: "已放行,执行中…", awaitingApproval: false)) }
    }

    private func resolve(_ approved: Bool) {
        guard let continuation = pending else { return }
        pending = nil
        timeoutTask?.cancel()
        timeoutTask = nil
        continuation.resume(returning: approved)
    }
}
