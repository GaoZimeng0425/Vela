/// 模拟输入框里的光标:只分开头、末尾、全选三处,够用来改掉已有的字
enum SimCaret {
    case start, end, all

    /// 在光标处打字;全选着的先被顶掉
    mutating func type(_ typed: String, into text: inout String) {
        switch self {
        case .all: text = typed
        case .start: text = typed + text
        case .end: text += typed
        }
        self = .end
    }

    /// 移动光标、选中、删除这几个键;不是这几个键就什么都不做
    mutating func press(_ key: String, in text: inout String) {
        switch key {
        case "cmd+a": self = .all
        case "cmd+left", "cmd+up", "ctrl+a": self = .start
        case "cmd+right", "cmd+down", "ctrl+e": self = .end
        case "cmd+shift+left", "cmd+shift+up": if self == .end { self = .all }
        case "cmd+shift+right", "cmd+shift+down": if self == .start { self = .all }
        case "delete", "cmd+delete":
            if self == .all || (self == .end && key == "cmd+delete") {
                text = ""
                self = .end
            } else if self == .end {
                text = String(text.dropLast())
            }
        default: break
        }
    }
}
