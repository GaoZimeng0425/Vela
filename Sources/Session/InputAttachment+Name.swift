extension InputAttachment {
    /// 名字是外来文字:控制字符、换行、看不见的、改变书写方向的、私用区与显示为空白的字符都不收——藏得下别的话。
    /// 只放行组成表情要用的两样:零宽连接符夹在表情之间(👨‍👩‍👧);FE0E、FE0F 这两个变体选择符跟在看得见的字符后面
    public static func isAcceptable(_ text: String) -> Bool {
        let scalars = Array(text.unicodeScalars)
        return scalars.indices.allSatisfy { index in
            let scalar = scalars[index]
            if scalar == "\u{200D}" {
                return index > 0 && index + 1 < scalars.count && isEmojiPart(scalars[index - 1]) && isEmojiPart(scalars[index + 1])
            }
            if scalar.properties.isVariationSelector {
                return isPresentationSelector(scalar) && index > 0 && isVisible(scalars[index - 1])
            }
            return isVisible(scalar) || scalar.properties.isWhitespace && scalar.properties.generalCategory == .spaceSeparator
        }
    }

    private static func isVisible(_ scalar: Unicode.Scalar) -> Bool {
        let properties = scalar.properties
        if properties.isWhitespace || properties.isDefaultIgnorableCodePoint || properties.isVariationSelector { return false }
        if EventInputLabel.blankLetters.contains(scalar.value) { return false }
        switch properties.generalCategory {
        case .control, .format, .lineSeparator, .paragraphSeparator, .unassigned, .privateUse: return false
        default: return true
        }
    }

    private static func isPresentationSelector(_ scalar: Unicode.Scalar) -> Bool {
        scalar == "\u{FE0E}" || scalar == "\u{FE0F}"
    }

    private static func isEmojiPart(_ scalar: Unicode.Scalar) -> Bool {
        !scalar.isASCII && (scalar.properties.isEmoji || isPresentationSelector(scalar))
    }
}
