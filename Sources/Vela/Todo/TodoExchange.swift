import Foundation

/// 待办的导出与导入。导出的就是账本身的格式(不带删掉的那些);导入是并进现有的账,不覆盖
enum TodoExchange {
    /// 导入的文件最大多大、最多几条:超过的不读
    static let maxBytes = 5_000_000
    static let maxItems = 5000

    enum Failure: Error, Equatable {
        case tooLarge
        case unreadable

        var message: String {
            switch self {
            case .tooLarge: "没有导入:文件超过 5 MB 或多于 5000 条。"
            case .unreadable: "没有导入:这不是 Vela 导出的待办文件。"
            }
        }
    }

    static func export(_ book: TodoBook) throws -> Data {
        var copy = book
        copy.deleted = []
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(copy)
    }

    static func parse(_ data: Data) throws -> TodoBook {
        guard data.count <= maxBytes else { throw Failure.tooLarge }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let book = try? decoder.decode(TodoBook.self, from: data) else { throw Failure.unreadable }
        guard book.items.count <= maxItems else { throw Failure.tooLarge }
        return book
    }

    /// 并进现有的账:编号重发,列按名字对(没有的添上),交接记录不带(任务号是别处的)。
    /// 标题和记下时刻都对得上的算已经有了,所以同一个文件导两次不会翻倍
    static func merge(_ incoming: TodoBook, into book: inout TodoBook) {
        var known = Set((book.items + book.deleted.map(\.item)).map(key))
        for column in incoming.columns where book.column(named: column.name) == nil {
            if book.addColumn(named: column.name), let added = book.column(named: column.name) {
                book.setSortDirectly(column.sort, column: added.id)
            }
        }
        for source in incoming.items {
            let title = source.title.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty, known.insert(key(source)).inserted else { continue }
            let columnID = incoming.column(of: source).flatMap { book.column(named: $0.name)?.id }
            var item = TodoItem(id: book.nextID, title: title, note: source.note, priority: source.priority,
                                due: source.due, dueHasTime: source.dueHasTime,
                                remindBefore: source.remindBefore.flatMap { (1...TodoReminderPlanner.maxRemindBefore).contains($0) ? $0 : nil },
                                createdAt: source.createdAt,
                                completedAt: source.completedAt, doToday: source.doToday, columnID: columnID)
            item.tags = TodoTags.normalize(source.tags ?? [])
            item.repeats = source.repeats
            item.repeats?.monthDay = source.repeats?.monthDay.map { min(max($0, 1), 31) }
            item.rank = source.rank
            book.items.append(item)
            book.nextID += 1
        }
    }

    /// 时刻只比到秒:文件里存的就只到秒
    private static func key(_ item: TodoItem) -> String {
        "\(Int(item.createdAt.timeIntervalSince1970.rounded(.down))) \(item.title.trimmingCharacters(in: .whitespacesAndNewlines))"
    }
}
