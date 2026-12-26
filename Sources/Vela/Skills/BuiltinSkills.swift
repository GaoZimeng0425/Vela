import Foundation

/// 随应用自带的 skill(ADR-0030 第 4 节):讲 Vela 自己怎么用、怎么配,用户问起来模型照它答、照它改,不用去翻源码。
/// 与 ~/.vela/skills 里的走同一套解析。正文里的 JSON 示例、设置页页名、命令与工具名由 BuiltinSkillTests 对着代码查:
/// 改了配置写法或这些名字,这里跟着改
enum BuiltinSkills {
    static let velaHelpName = "vela-help"

    static let all: [Skill] = [velaHelp]

    /// 自带的没有文件可打开、可删:给一个不是文件的地址占位,设置页只列文件(`SkillLibrary.loadFiles`)
    static let velaHelp: Skill = {
        let file = URL(string: "builtin:\(velaHelpName)")!
        switch SkillLibrary.parse(velaHelpDocument, expectedName: velaHelpName, file: file) {
        case .success(let skill): return skill
        // 内容是编进程序的常量,解不出就是写错了,测试会先红
        case .failure(let problem): preconditionFailure("自带的 \(velaHelpName) 解不出:\(problem.reason)")
        }
    }()
}
