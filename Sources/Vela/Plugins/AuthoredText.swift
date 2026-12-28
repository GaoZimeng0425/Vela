/// 设置页直接显示的作者文字:去掉看不见的字,换行与连续空白收成一个空格,
/// 不让它另起一行冒充 Vela 的提示
enum AuthoredText {
    /// 拼进给模型看的清单、说明里:压成一行,去掉能冒充〔系统〕〔插件清单〕的括号
    static func inline(_ text: String) -> String {
        // 按标量滤:按字符比的话,括号后面跟一个组合记号就成了另一个字符,漏过去
        let brackets = "<>＜＞〔〕⟦⟧".unicodeScalars
        let kept = oneLine(text).unicodeScalars.filter { !brackets.contains($0) }
        return String(String.UnicodeScalarView(kept))
    }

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
