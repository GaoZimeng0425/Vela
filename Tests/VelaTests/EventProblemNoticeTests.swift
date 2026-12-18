import Foundation
import Testing
@testable import EventCore
@testable import Vela

/// 事件地基的问题怎么告诉用户:路由表没采用时的摘要
@Suite("EventProblemNotice", .timeLimit(.minutes(1)))
struct EventProblemNoticeTests {
    private final class Sink: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [String] = []
        func append(_ text: String) { lock.withLock { items.append(text) } }
        var all: [String] { lock.withLock { items } }
    }

    @Test("routes.json 没采用:摘要写明没采用、几处错误、首条,沿用上一份有效的表")
    func notAdoptedSummary() {
        let sink = Sink()
        let notice = EventProblemNotice { sink.append($0) }
        notice.reportLoad(RouteTableLoad(table: .empty, origin: .previous, problems: [
            .error("to 节点 desktip 未声明"), .warning("成环"), .error("类型写法不对"),
        ]))
        #expect(sink.all == ["routes.json 没采用(2 处错误,首条:to 节点 desktip 未声明),沿用上一份有效的表(启动时即默认表)"])
    }

    @Test("摘要里的文件名用加载器那份用户表的文件名")
    func summaryUsesTableName() {
        let sink = Sink()
        let notice = EventProblemNotice { sink.append($0) }
        let loader = RouteTableLoader(defaultTable: .empty, userTableURL: URL(fileURLWithPath: "/tmp/my-routes.json"))
        notice.reportLoad(RouteTableLoad(table: .empty, origin: .previous, problems: [.error("坏")]),
                          tableName: loader.userTableName)
        #expect(sink.all.first?.hasPrefix("my-routes.json 没采用(1 处错误,首条:坏)") == true)
    }

    @Test("采用了的表只有警告:不弹")
    func adoptedWarningsSilent() {
        let sink = Sink()
        let notice = EventProblemNotice { sink.append($0) }
        notice.reportLoad(RouteTableLoad(table: .empty, origin: .user, problems: [.warning("成环")]))
        #expect(sink.all.isEmpty)
    }
}
