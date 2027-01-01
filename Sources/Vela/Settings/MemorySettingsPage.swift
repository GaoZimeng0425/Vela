import Memory
import StatusSurface
import SwiftUI

/// 「记忆」页(ADR-0068 第 17 条):长期记忆的两个文件,各能打开来看、来改
struct MemorySettingsPage: View {
    @EnvironmentObject private var env: AppEnvironment

    var body: some View { MemoryForm(memory: env.longTerm, dreamer: env.dreamer) }
}

private struct MemoryForm: View {
    let memory: LongTermMemory
    let dreamer: Dreamer
    @State private var last: (summary: String, url: URL)?
    @State private var topics = 0
    @State private var counts: [LongTermFile: Int] = [:]
    @State private var problem: String?

    var body: some View {
        Form {
            Section {
                ForEach(LongTermFile.allCases, id: \.self) { file in
                    LabeledContent {
                        Text("\(counts[file] ?? 0) 条")
                        Button("打开") { open(file) }.accessibilityLabel("打开 \(file.rawValue)")
                    } label: {
                        Text(file.rawValue)
                        Text(file.title)
                    }
                }
                if let problem { Text(problem).foregroundStyle(SurfaceColors.secondaryText) }
            } header: {
                Text("长期记忆")
            } footer: {
                SectionFooter("Vela 每次都带着这两个文件。说「记住……」就加一行,说「别记这个了」就删一行;也能打开自己改,一行一条,存下就生效。"
                    + "每个最多 \(LongTermMemory.limit) 字。")
            }

            Section {
                LabeledContent {
                    if let last { Button("打开") { Reveal.open(last.url) }.accessibilityLabel("打开最近一篇小结") }
                } label: {
                    Text("最近一次")
                    Text(last?.summary ?? "还没做过")
                }
                LabeledContent {
                    if topics > 0 { Button("打开") { Reveal.open(memory.topicIndex) }.accessibilityLabel("打开主题页目录") }
                } label: {
                    Text("主题页")
                    Text(topics > 0 ? "\(topics) 页" : "还没有")
                }
            } header: {
                Text("梦境")
            } footer: {
                SectionFooter("每晚读一遍前一天的聊天记录,写一篇当天的小结,再加、改、删长期记忆;接着聊的事收成主题页,一个主题一页。几点做、暂停,在「Webhook 与定时」页改;"
                    + "想马上做,在对话里发 /dream。")
            }
        }
        .formStyle(.grouped)
        .onAppear(perform: refresh)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in refresh() }
    }

    private func refresh() {
        last = dreamer.last
        topics = memory.topicCount
        do {
            let draft = try memory.draft()
            counts = Dictionary(uniqueKeysWithValues: LongTermFile.allCases.map { ($0, draft.entries(of: $0).count) })
            problem = nil
        } catch {
            problem = "读不出来:\(error.localizedDescription)"
        }
    }

    private func open(_ file: LongTermFile) {
        do {
            try memory.createIfMissing(file)
            Reveal.open(memory.url(of: file))
        } catch {
            problem = "打不开:\(error.localizedDescription)"
        }
    }
}
