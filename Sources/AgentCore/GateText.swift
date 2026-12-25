import Foundation

/// 上卡的文字能不能如实显示(规则共用)
enum GateText {
    /// 名字长度上限(应用名、快捷指令名):面板一行放得下
    static let maxNameLength = 80

    /// 格式字符(零宽、双向覆盖等)与换行、段落分隔符:面板显示会与实际不一致
    static func hasHiddenCharacters(_ name: String) -> Bool {
        name.unicodeScalars.contains {
            [.control, .format, .lineSeparator, .paragraphSeparator].contains($0.properties.generalCategory)
        }
    }

    /// 同上,但放行「只用来连接两边可见字符」的那几种格式字符:emoji 序列里的零宽连接符(👨‍👩‍👧)、旗帜里的 tag 字符、
    /// 文字之间的零宽禁连(波斯语、天城文等的正字法)。它们在面板上随两边的字符一起如实显示,不藏东西。
    /// 单独出现的(夹在空白、标点之间,或连着另一个格式字符)照旧算。给自由文本(工具参数)用;名字那类短的照旧从严
    static func hasHiddenCharactersInText(_ text: String) -> Bool {
        let scalars = Array(text.unicodeScalars)
        var visible = String.UnicodeScalarView()
        for index in scalars.indices where !joinsNeighbors(scalars, index) { visible.append(scalars[index]) }
        return hasHiddenCharacters(String(visible))
    }

    /// 第 `index` 个字符是不是只用来连接两边的可见字符(见上)
    private static func joinsNeighbors(_ scalars: [Unicode.Scalar], _ index: Int) -> Bool {
        let scalar = scalars[index]
        guard scalar.properties.generalCategory == .format else { return false }
        func isEmoji(_ offset: Int) -> Bool {
            let position = index + offset
            guard scalars.indices.contains(position) else { return false }
            let scalar = scalars[position]
            // 数字、#、* 也带 Emoji 属性(给按键 emoji 用的),正文里常见,不算 emoji 那一侧;
            // 变体选择符跟在 emoji 后面(❤️、🏳️),本身不带 Emoji 属性,却算 emoji 那一侧
            let plainText = scalar.properties.generalCategory == .decimalNumber || scalar.value == 0x23 || scalar.value == 0x2A
            let selector = scalar.value == 0xFE0F || scalar.value == 0xFE0E
            return !plainText && (scalar.properties.isEmoji || selector)
        }
        func isLetter(_ offset: Int) -> Bool {
            let position = index + offset
            guard scalars.indices.contains(position) else { return false }
            return [.uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter]
                .contains(scalars[position].properties.generalCategory)
        }
        switch scalar.value {
        case 0x200D: return isEmoji(-1) && isEmoji(1) // 零宽连接符:emoji 序列(家庭、亲吻、彩虹旗)
        case 0x200C: return isLetter(-1) && isLetter(1) // 零宽禁连:文字的正字法
        case 0xE0020...0xE007F: // tag 字符:旗帜的 emoji tag 序列(黑旗 + 一串 tag + 取消 tag)
            var start = index
            while start > 0, (0xE0020...0xE007F).contains(scalars[start - 1].value) { start -= 1 }
            var end = index + 1
            while end < scalars.count, (0xE0020...0xE007F).contains(scalars[end].value) { end += 1 }
            return start > 0 && scalars[start - 1].value == 0x1F3F4 && scalars[end - 1].value == 0xE007F
        default: return false
        }
    }
}
