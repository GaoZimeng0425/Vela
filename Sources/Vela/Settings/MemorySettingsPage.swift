import Memory
import StatusSurface
import SwiftUI

/// 「记忆」页(ADR-0068 第 17 条):长期记忆的两个文件,各能打开来看、来改
struct MemorySettingsPage: View {
    @EnvironmentObject private var env: AppEnvironment

    var body: some View { MemoryForm(memory: env.longTerm) }
}

private struct MemoryForm: View {
    let memory: LongTermMemory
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
        }
        .formStyle(.grouped)
        .onAppear(perform: refresh)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in refresh() }
    }

    private func refresh() {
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
