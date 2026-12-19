import Foundation

/// 设置页保存 `~/.vela` 下的一份配置没成的原因:入口配置(ADR-0035),MCP server 的定义、钩子规则、agent 配置(ADR-0038)共用
enum ConfigFileSaveError: Error, Equatable {
    /// 没写文件:写出来的文本有错(问题清单)
    case refused([String])
    /// 文件没改成,写不进、删不掉(原因)
    case unwritable(String)
}

extension ConfigFileSaveError {
    /// 说给人听的几句,一句一条
    var texts: [String] {
        switch self {
        case .refused(let problems): problems
        case .unwritable(let reason): [reason]
        }
    }
}

/// 设置页保存一份配置文件的同一个做法(ADR-0035 给入口配置定的,ADR-0038 起三份文件共用):
/// 写出来的文本先按读的那一套过一遍,有问题不写、文件不动;过了原子写成只有自己能读写的文件(`RegularFile.write`)。
/// 符号链接照读的一侧办——读按链接指向的目标判,写也写到那个目标,链接留着(dotfiles 链过来的配置不会被换成普通文件)
enum ConfigFile {
    /// `text`:这份配置写成文件文本;`problems`:读的那一侧对一段文本报的问题(空 = 能采用)
    static func save(_ text: () throws -> Data, to url: URL, problems: (Data) -> [String]) throws(ConfigFileSaveError) {
        let data: Data
        do {
            data = try text()
        } catch {
            throw .unwritable("配置写不成文件:\(error.localizedDescription)")
        }
        let found = problems(data)
        guard found.isEmpty else { throw .refused(found) }
        do {
            try RegularFile.write(data, to: url.resolvingSymlinksInPath())
        } catch let failure as RegularFile.Failure {
            throw .unwritable(describe(failure))
        } catch {
            throw .unwritable(error.localizedDescription)
        }
    }

    private static func describe(_ failure: RegularFile.Failure) -> String {
        if case .unwritable(let reason) = failure { return reason }
        return "\(failure)"
    }
}
