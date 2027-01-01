import AgentCore
import MarkdownUI
import Session
import StatusSurface
import SwiftUI
import Transcriber

/// 输入卡片:输入框,底下一排附件、权限档、模型与强度、话筒与发送。对话窗口与设置里的「界面预览」画的是同一张。
/// 从 ChatView.swift 拆出来的(那个文件过了 500 行,ADR-0059 第二批)
struct ComposerCard<V: VoiceInputSource>: View {
    @ObservedObject var input: ChatInputModel
    @ObservedObject var voice: V
    let permissions: PermissionOptions?
    var composerMenu: ComposerMenuModel?
    var modelInfo: ComposerModelInfo?
    /// 底排开着哪一张下拉单
    @Binding var openSelector: ComposerSelector?
    var approvals: TaskCardApprover?
    /// 问人中心(ADR-0063):问卡盖着时同样发不出
    var questions: QuestionCenter?
    /// 主 Agent 这一轮到哪儿了:输入框空着时发送那一格换成停止或转圈
    let turn: ComposerTurn
    /// 审批卡或问卡盖着
    let isCovered: Bool
    /// 麦克风电平(默认真麦克风),给卡底上的那片光
    var voiceLevel: () -> Float = { AudioLevelMeter.microphone.level }
    let onSend: (String, [InputAttachment], DraftPointingBatch?) -> Void
    @State private var inputHeight: CGFloat = 26
    /// 输入法正在组字:草稿还是空的,但屏上已经有字了
    @State private var isComposing = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if !input.pointed.isEmpty || !input.attachments.isEmpty || input.showsReceiving { ComposerAttachmentStrip(input: input) }
            ChatInputField(text: $input.draft, focusToken: input.focusToken, onSubmit: send, height: $inputHeight, menu: composerMenu,
                           isCovered: isCovered, attachmentInput: input, isComposing: $isComposing)
                .frame(height: inputHeight)
                .overlay(alignment: .topLeading) {
                    if input.draft.isEmpty, !isComposing {
                        Text("给 Vela 留言…")
                            .font(DesignTokens.Typography.body) // 与输入框同一个字号(ChatInputField.font)
                            .foregroundStyle(SurfaceColors.secondaryTextOnGlass)
                            .padding(.leading, 5)
                            .padding(.top, 4)
                            .allowsHitTesting(false)
                    }
                }
            HStack(spacing: DesignTokens.Spacing.sm) {
                AttachmentButton { input.pickFiles() }
                // 「指点」(ADR-0049 第二轮真机反馈):点一下进入——窗口收起,桌面浮出工具胶囊。
                // 录音中不禁用
                PointingButton { input.startPointing() }
                // 剩下的宽归这两粒,放不下各自少写一点;模型先让
                HStack(spacing: DesignTokens.Spacing.sm) {
                    if let permissions {
                        PermissionOptionsMenu(options: permissions, isOpen: $openSelector.isOpen(.permission)).layoutPriority(1)
                    }
                    if let modelInfo { ComposerModelSelector(info: modelInfo, isOpen: $openSelector.isOpen(.model)) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                ComposerVoiceSendButton(voice: voice, canSend: canSend,
                                        sendHint: turn == .running ? "发送后插进当前这一轮,下一步就处理" : "发送(回车)",
                                        turn: hasDraft ? .idle : turn, stop: { composerMenu?.actions.stop() }, send: send)
            }
            .modifier(ClickGrace(id: isCovered, settled: true)) // 刚揭开时:「允许」上连点的第二下别落到「发送」上
        }
        .padding(.horizontal, ChatStyle.composerInset)
        .padding(.top, ChatStyle.composerTopInset)
        .padding(.bottom, ChatStyle.composerBottomInset)
        // 录音时的光(DESIGN.md「录音时的光」):亮在卡的底上、玻璃之上、内容之下,铺满整张卡连内边距一起;
        // 盖着审批卡时这张不亮,由审批卡亮
        .background {
            if isGlowing { RecordingGlow(level: voiceLevel).transition(.opacity) }
        }
        .stateChangeAnimation(value: isGlowing)
        // 第 2 层(浮在玻璃上的层):系统玻璃,底下压着滚过的消息
        .modifier(RaisedGlassCard())
        .opacity(isCovered ? 0 : 1)
        .allowsHitTesting(!isCovered)
        .accessibilityHidden(isCovered)
        .anchorPreference(key: ComposerCardAnchorKey.self, value: .bounds) { $0 } // 命令弹窗、底排的下拉单与审批卡按它定位
        .padding(.horizontal, ChatStyle.composerMargin)
        .padding(.bottom, ChatStyle.composerMargin)
        // 卡片连四周的空当一起接住点击与拖动(理由同顶栏)
        .contentShape(Rectangle())
    }

    /// 录音中且没被审批卡盖着:光亮在输入卡片的底上;盖着时由审批卡亮
    private var isGlowing: Bool { voice.phase == .recording && !isCovered }

    /// 有要发的东西(附件还在收的也算):在跑时也留着发送,发出去就插进当前这一轮
    private var hasDraft: Bool {
        !input.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !input.attachments.isEmpty || input.pendingIntakes > 0
    }

    private var canSend: Bool { hasDraft && input.pendingIntakes == 0 }

    private func send() {
        let text = input.draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard canSend else { return }
        // 席位上有卡(审批卡或问卡)就不发。输入框盖着时本来收不到回车,这里管的是卡刚来、界面还没换过来的那一拍
        guard approvals?.pending.isEmpty != false, questions?.pending == nil else { return }
        // 指向的图随这条消息当附件发出(ADR-0049 第三轮真机反馈):排在用户选的文件后面,不占附件上限
        let attachments = input.attachments.map(\.attachment) + input.pointed.compactMap(\.attachment)
        let pointing = input.pointingBatch
        input.handOverBatch() // 发送经窗口控制器把草稿批交给控制器收尾(卸装填、收覆盖窗、清记号;要在清号之前,ADR-0049)
        input.draft = ""
        input.attachments = []
        input.clearPointing() // 发出即清,不退回(与附件同口径,ADR-0049);存下的附件文件随消息走,这里不删
        onSend(text, attachments, pointing)
    }
}
