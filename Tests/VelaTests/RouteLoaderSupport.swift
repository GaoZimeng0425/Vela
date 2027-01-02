import EventCore
import Foundation
import TestTempRoot

extension RouteTableLoader {
    /// 测试用:文件还没有就先写上 `table`,相当于初始化过的用户目录。不给地址的用一个临时文件
    convenience init(seeding table: RouteTable, userTableURL: URL?, rules: [RouteRule] = []) {
        let url = userTableURL ?? TestTempRoot.url.appendingPathComponent("vela-routes-\(UUID().uuidString)/routes.json")
        if !FileManager.default.fileExists(atPath: url.path) {
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? JSONEncoder().encode(table).write(to: url)
        }
        self.init(userTableURL: url, rules: rules)
    }
}
