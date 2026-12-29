import Combine
import Session

/// 语音输入的样子:相位与点击。视图认这个协议而不是 `ChatVoiceInput` 具体类,
/// 设置里的「界面预览」才能不占真麦克风、不留挂着的任务摆出「录音中」;
/// 对话窗口的语音输入仍是 `ChatVoiceInput`。
/// 视图拿它时用泛型(如 `ComposerCard<V: VoiceInputSource>`):`@ObservedObject` 的泛型参数要具体类型,
/// 存在类型 `any VoiceInputSource` 进不去,泛型才保得住「状态一变就重画」的观察语义
@MainActor
protocol VoiceInputSource: AnyObject, ObservableObject {
    /// 空闲、录音中、识别中
    var phase: ChatVoiceInput.Phase { get }
    /// 点一下按钮:空闲开录,录音中停录识别,识别中不管
    func toggle()
}

extension ChatVoiceInput: VoiceInputSource {}
