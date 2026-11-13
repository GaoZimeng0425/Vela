import Combine
import Foundation
import Transcriber

/// 对话窗口的语音输入按钮:点一下开录、再点一下停录并识别,识别出的文字交给输入框(不直接发送)。
/// 收音走会话协调器(与热键同一套仲裁、同一个转写器):正在进行的会话先收尾再占麦;
/// 按住语音热键会抢占这一场——已录到的话照样识别出来放进输入框,不丢。
@MainActor
public final class ChatVoiceInput: ObservableObject {
    public enum Phase: Sendable, Equatable {
        /// 麦克风按钮
        case idle
        /// 波形胶囊:正在收音(含排队等上一个会话收尾)
        case recording
        /// 转圈:停录后识别中
        case transcribing
    }

    @Published public private(set) var phase: Phase = .idle

    private let transcriber: any Transcribing
    private let coordinator: SessionCoordinator
    /// 识别出的文字(非空才回调)
    private let onText: @MainActor (String) -> Void
    /// 开麦或识别失败的说明
    private let onError: @MainActor (String) -> Void

    public init(
        transcriber: any Transcribing,
        coordinator: SessionCoordinator,
        onText: @escaping @MainActor (String) -> Void,
        onError: @escaping @MainActor (String) -> Void
    ) {
        self.transcriber = transcriber
        self.coordinator = coordinator
        self.onText = onText
        self.onError = onError
    }

    /// 按钮点击:麦克风 → 开录;波形 → 停录识别;识别中点击无效。
    public func toggle() {
        switch phase {
        case .idle:
            phase = .recording
            coordinator.runChatVoice({ [weak self] release in
                await self?.record(until: release)
            }, onEnded: { [weak self] in
                self?.phase = .idle
            })
        case .recording:
            coordinator.finishChatVoice()
        case .transcribing:
            break
        }
    }

    // MARK: - 一场收音

    private func record(until release: ReleaseSignal) async {
        let partials: AsyncStream<PartialTranscript>
        do {
            partials = try await transcriber.begin()
        } catch {
            onError("语音输入启动失败:\(error)")
            return
        }
        // 部分结果只需排空(输入框只放终稿);流由 endAndFinalize 终止
        let drain = Task { for await _ in partials {} }
        await release.wait()
        phase = .transcribing
        // 被抢占也要收尾:关麦、把已录到的话识别出来;放进不可取消的 Task,别让取消打断终稿
        let result = await Task { [transcriber] () -> Result<FinalTranscript, any Error> in
            do {
                return .success(try await transcriber.endAndFinalize())
            } catch {
                return .failure(error)
            }
        }.value
        await drain.value
        switch result {
        case .success(let transcript):
            let text = transcript.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty { onText(text) }
        case .failure(let error):
            onError("语音识别失败:\(error)")
        }
    }
}
