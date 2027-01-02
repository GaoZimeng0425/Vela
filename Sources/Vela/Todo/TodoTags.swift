import Foundation

/// 待办的标签:一段话怎么拆成几个标签(面板表单、工具、导入共用一份)
enum TodoTags {
    /// 一条待办最多几个、一个最长几个字
    static let maxCount = 10
    static let maxLength = 20

    /// 空格、逗号、顿号分开,开头的 # 去掉,重复的只留一个;一个都没有为 nil
    static func parse(_ text: String) -> [String]? {
        normalize(text.split { $0.isWhitespace || ",,、".contains($0) }.map(String.init))
    }

    static func normalize(_ raw: [String]) -> [String]? {
        var tags: [String] = []
        for piece in raw {
            let trimmed = piece.trimmingCharacters(in: .whitespacesAndNewlines).drop { $0 == "#" || $0 == "#" }
            let tag = String(trimmed.prefix(maxLength))
            if !tag.isEmpty, !tags.contains(tag) { tags.append(tag) }
        }
        return tags.isEmpty ? nil : Array(tags.prefix(maxCount))
    }

    /// 账里用到的全部标签(没做完的),按名字排;面板的过滤菜单用
    static func inUse(_ book: TodoBook) -> [String] {
        Set(book.items.filter { !$0.isDone }.flatMap { $0.tags ?? [] }).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }
}
