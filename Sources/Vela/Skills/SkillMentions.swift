import Foundation
import Session

/// 用户在消息里点名 skill(ADR-0030 第 3 条):`$名字` 起头的一个词。纯函数,不读盘。
///
/// 规则:触发字符在行首或空白之后(半角 `$`、全角 `＄`、`¥`、`￥` 都算——中文输入法打 $ 常出后几个),
/// 后面紧跟一个合法的 skill 名(`SkillLibrary.isValidName`),名字到第一个不是名字字符的地方为止——
/// 后面直接跟中文、标点都行(「$weekly写周报」「$weekly,帮我」),跟大写字母、下划线不行(`$weeklyX`、`$a_b` 不像在点名)。
/// 纯数字的名字($100、$5)不算——多半是金额。紧贴在别的字后面的 `$` 不算(邮箱、`a$b`、「用$x写」)。
enum SkillMentions {
    static let triggers: Set<Character> = ["$", "＄", "¥", "￥"]

    /// 消息里点名的 skill,按先后、重复的只留一次。只认写法,不管库里有没有
    static func names(in text: String) -> [String] {
        let characters = Array(text)
        var found: [String] = []
        var index = 0
        while index < characters.count {
            defer { index += 1 }
            guard triggers.contains(characters[index]), index == 0 || characters[index - 1].isWhitespace else { continue }
            var end = index + 1
            while end < characters.count, isNameCharacter(characters[end]) { end += 1 }
            guard end == characters.count || !continuesWord(characters[end]) else { continue }
            let name = String(characters[(index + 1)..<end])
            // 纯数字的($100、$5)多半是金额,不当点名
            let numeric = name.allSatisfy { ("0"..."9").contains($0) }
            if !numeric, SkillLibrary.isValidName(name), !found.contains(name) { found.append(name) }
            index = end - 1
        }
        return found
    }

    /// 跟在名字后面就说明这不是一个完整的名字(`$weeklyX`、`$a_b`)
    private static func continuesWord(_ character: Character) -> Bool {
        ("A"..."Z").contains(character) || character == "_"
    }

    private static func isNameCharacter(_ character: Character) -> Bool {
        ("a"..."z").contains(character) || ("0"..."9").contains(character) || character == "-"
    }

    /// 附在这条输入「用户说」之后的那一段(`MainAgentInput.skillHeader` 起头):点名的、库里有的附说明与正文;
    /// 没加载成的写明原因。一个都没点名返回空串
    static func note(for names: [String], from loaded: SkillLibrary.Loaded) -> String {
        guard !names.isEmpty else { return "" }
        let found = names.compactMap(loaded.skill(named:))
        let missing = names.filter { loaded.skill(named: $0) == nil }
        var lines: [String]
        if found.isEmpty {
            lines = ["\(MainAgentInput.skillHeader):用户在这条消息里用 $名字 点名了 skill。"]
        } else {
            lines = ["\(MainAgentInput.skillHeader):用户在这条消息里用 $名字 点名了下面的 skill,照它做"
                        + "(正文已附上,不必再用 load_skill 取;派活时把要照做的部分写进任务说明,干活 Agent 看不到它)。"]
            for skill in found {
                lines += ["## skill:\(skill.name)", skill.description, "", skill.body, ""]
            }
        }
        if !missing.isEmpty {
            let reasons = missing.map { loaded.problem(for: $0) ?? "\($0):目录里没有" }.joined(separator: ";")
            lines.append("指定的 skill 没找到(\(reasons)):告诉用户没找到,不要假装照做了;"
                         + "若用户写的 $… 本来就不是在点名 skill(比如金额),忽略这一句。")
        }
        while lines.last?.isEmpty == true { lines.removeLast() }
        return lines.joined(separator: "\n")
    }
}
