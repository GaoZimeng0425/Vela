import MarkdownUI
import Session
import SwiftUI

/// 对话窗口内容(ADR-0021):上方消息列表,下方输入框(回车发送、⇧回车换行)。
struct ChatView: View {
    @ObservedObject var feed: ChatFeed
    let onSend: (String) -> Void

    @State private var draft = ""
    @FocusState private var inputFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            messageList
            Divider()
            inputBar
        }
        .frame(minWidth: 360, minHeight: 320)
        .onAppear { inputFocused = true }
    }

    // MARK: - 消息列表

    private var messageList: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    if feed.messages.isEmpty {
                        Text("在下面打字,或按住 Agent 热键说话。语音和文字在同一条对话里。")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity)
                            .padding(.top, 40)
                    }
                    ForEach(feed.messages) { message in
                        ChatRow(kind: message.kind).id(message.id)
                    }
                    if feed.isRunning {
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.small)
                            Text("进行中…").font(.callout).foregroundStyle(.secondary)
                        }
                        .id(Self.runningID)
                    }
                }
                .padding(14)
            }
            .onChange(of: feed.messages) { scrollToBottom(proxy) }
            .onChange(of: feed.isRunning) { scrollToBottom(proxy) }
            .onAppear { scrollToBottom(proxy) }
        }
    }

    private static let runningID = -1

    private func scrollToBottom(_ proxy: ScrollViewProxy) {
        let target = feed.isRunning ? Self.runningID : feed.messages.last?.id
        guard let target else { return }
        withAnimation(.easeOut(duration: 0.15)) { proxy.scrollTo(target, anchor: .bottom) }
    }

    // MARK: - 输入框

    private var inputBar: some View {
        HStack(alignment: .bottom, spacing: 8) {
            TextField("给 Vela 发消息(回车发送,⇧回车换行)", text: $draft, axis: .vertical)
                .textFieldStyle(.plain)
                .lineLimit(1...6)
                .focused($inputFocused)
                .onKeyPress(.return, phases: .down) { press in
                    if press.modifiers.contains(.shift) {
                        draft += "\n"
                        return .handled
                    }
                    send()
                    return .handled
                }
            Button(action: send) {
                Image(systemName: "arrow.up.circle.fill").font(.title2)
            }
            .buttonStyle(.plain)
            .foregroundStyle(canSend ? Color.accentColor : Color.secondary)
            .disabled(!canSend)
            .help(feed.isRunning ? "发送会打断当前这一轮" : "发送")
        }
        .padding(12)
    }

    private var canSend: Bool {
        !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func send() {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        draft = ""
        onSend(text)
    }
}

/// 一条消息的排版。
private struct ChatRow: View {
    let kind: ChatFeed.Kind

    var body: some View {
        switch kind {
        case .user(let text, let source):
            HStack(alignment: .top) {
                Spacer(minLength: 40)
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: source == .voice ? "mic.fill" : "keyboard")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(text).textSelection(.enabled)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(Color.accentColor.opacity(0.15), in: RoundedRectangle(cornerRadius: 10))
            }
        case .assistant(let text):
            Markdown(text)
                .markdownTheme(.gitHub)
                .markdownTextStyle { FontSize(13) }
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        case .tool(_, let name, let summary, let status):
            ToolLine(name: name, summary: summary, status: status)
        case .notice(let text):
            Text(text)
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity)
        }
    }
}

/// 工具调用:一行紧凑显示,失败时附原因。
private struct ToolLine: View {
    let name: String
    let summary: String
    let status: ChatFeed.ToolStatus

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                icon.frame(width: 14)
                Text(summary.isEmpty ? name : "\(name) \(summary)")
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            if case .failed(let detail) = status {
                Text(detail).foregroundStyle(.red.opacity(0.85)).lineLimit(3)
                    .padding(.leading, 20)
            }
        }
        .font(.system(size: 11.5, design: .monospaced))
        .foregroundStyle(.secondary)
    }

    @ViewBuilder
    private var icon: some View {
        switch status {
        case .running: ProgressView().controlSize(.mini)
        case .ok: Image(systemName: "checkmark").foregroundStyle(.green)
        case .failed: Image(systemName: "xmark").foregroundStyle(.red)
        }
    }
}
