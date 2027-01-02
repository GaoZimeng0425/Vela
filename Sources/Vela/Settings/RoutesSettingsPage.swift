import EventCore
import StatusSurface
import SwiftUI

/// 「路由表」页(ADR-0064 决定 10):哪类事件交给谁。只看、看错、补缺、清失效;别的改动改文件,自动重读
struct RoutesSettingsPage: View {
    @ObservedObject var model: RouteSettingsModel
    @State private var confirmingClean = false

    var body: some View {
        Form {
            status
            if !problems.isEmpty {
                Section {
                    ForEach(Array(problems.enumerated()), id: \.offset) { _, problem in
                        Warning(problem)
                    }
                } header: {
                    Text("问题")
                }
            }
            if !model.failures.isEmpty {
                Section {
                    ForEach(Array(model.failures.enumerated()), id: \.offset) { _, failure in
                        Warning(failure)
                    }
                } header: {
                    Text("没有改成")
                } footer: {
                    SectionFooter("文件没有动。")
                }
            }
            nodes
        }
        .formStyle(.grouped)
        .onAppear { Task { await model.refresh() } }
        .confirmationDialog("清掉 \(model.strangers.joined(separator: "、"))?", isPresented: $confirmingClean,
                            titleVisibility: .visible) {
            Button("清掉", role: .destructive) { Task { await model.clean() } }
        } message: {
            Text("从 routes.json 里删掉这些节点和指向它们的路由。改之前的文件留一份 routes.json.bak。")
        }
    }

    private var problems: [String] {
        (model.load?.problems ?? []).filter { $0.severity == .error }.map(\.message)
    }

    private var summary: String {
        switch model.load?.origin {
        case .user: "路由表生效中。"
        case .previous: "文件有错,没有采用;现在用的是改坏之前那份。"
        case .invalid: "文件有错,Agent 功能已停用。听写不受影响。"
        case .missing: "routes.json 不存在,Agent 功能已停用。听写不受影响。"
        case nil: "还没读到。"
        }
    }

    private var status: some View {
        Section {
            Text(summary)
            if model.missingRoutes > 0 {
                LabeledContent(model.load?.origin == .missing ? "写出出厂的路由表" : "缺 \(model.missingRoutes) 条路由") {
                    Button(model.load?.origin == .missing ? "写出" : "补齐") { Task { await model.fill() } }
                }
            }
            if !model.strangers.isEmpty {
                LabeledContent("有 \(model.strangers.count) 个节点对不上任何 agent") {
                    Button("清掉…", role: .destructive) { confirmingClean = true }
                }
            }
            if let url = model.fileURL, model.load?.origin != .missing {
                HStack {
                    Button("打开文件") { Reveal.open(url) }
                    Button("Finder 里显示") { Reveal.showInFinder(url) }
                }
            }
        } header: {
            Text("状态")
        } footer: {
            SectionFooter("~/.vela/routes.json 就是全部路由,手改了自动重读。添加、删除 agent 时它的路由自动写入、摘掉。")
        }
        .disabled(model.working)
    }

    @ViewBuilder private var nodes: some View {
        if let table = model.load?.table, !table.nodes.isEmpty {
            Section {
                ForEach(Self.ordered(table), id: \.self) { node in
                    SettingsRow(title: node, detail: Self.incoming(node, in: table), note: nil, edit: nil, remove: nil)
                }
            } header: {
                Text("每个节点收哪些事件")
            } footer: {
                SectionFooter("main 是主 Agent,board 是任务看板。「webhook.*」这类是通配;另有一条写全名的路由把它交给别人时,主 Agent 不再收到那一件。")
            }
        }
    }

    /// 收事件的节点:主 Agent 在最前,其余按名字;只发不收的入口不列
    private static func ordered(_ table: RouteTable) -> [String] {
        let targets = Set(table.routes.map(\.to))
        let main = RouteTable.catchAllNode
        return (targets.contains(main) ? [main] : []) + targets.subtracting([main]).sorted()
    }

    private static func incoming(_ node: String, in table: RouteTable) -> String {
        table.routes.filter { $0.to == node }
            .map { route in route.source.map { "\(route.from)(来自 \($0))" } ?? route.from }
            .joined(separator: "、")
    }
}
