/// 设置页直接显示的作者文字:去掉看不见的字,换行与连续空白收成一个空格,
/// 不让它另起一行冒充 Vela 的提示
enum AuthoredText {
    static func oneLine(_ text: String) -> String {
        let visible = text.unicodeScalars.filter {
            $0.properties.generalCategory != .format && !$0.properties.isDefaultIgnorableCodePoint
        }
        return EntryEventText.sanitized(String(String.UnicodeScalarView(visible)))
            // 盲文空白不算空白字符,可画出来什么都没有
            .split { $0.isWhitespace || $0 == "\u{2800}" }
            .joined(separator: " ")
    }
}
