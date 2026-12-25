/// 给模型看的说明的上限按 UTF-8 字节算:按「字」数,一个字母叠几十万个组合符也只算一个
public enum ByteLimit {
    /// 不超过 `limit` 字节的前面那段;不切坏字符,放不下的那个字整个不要
    public static func prefix(_ text: String, bytes limit: Int) -> String {
        guard text.utf8.count > limit else { return text }
        var used = 0
        var end = text.startIndex
        for index in text.indices {
            used += text[index].utf8.count
            guard used <= limit else { break }
            end = text.index(after: index)
        }
        return String(text[..<end])
    }
}
