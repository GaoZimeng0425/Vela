import Foundation

// MARK: - 电脑操作的几条共用判定(ADR-0015 第 6 条)

/// Vela 自己的进程一律不让操作:否则 Agent 能在后台点自己的放行按钮、改权限档
public enum OwnProcess {
    private static let pid = ProcessInfo.processInfo.processIdentifier

    public static func owns(_ other: pid_t) -> Bool { other == pid }
}

public enum SecureField {
    /// role 与 subrole 任一是 AXSecureTextField 即算(网页 / Electron 的密码框常是 AXTextField + 这个 subrole)
    public static func matches(role: String?, subrole: String?) -> Bool {
        role == "AXSecureTextField" || subrole == "AXSecureTextField"
    }
}

public enum TypedText {
    /// 换行与控制字符(^O、^J、^M、ESC、DEL、C1……):终端里等同按键,能执行命令。
    /// 制表符在终端里只是补全,由调用方决定放不放
    public static func hasControlCharacters(_ text: String, allowingTab: Bool) -> Bool {
        text.unicodeScalars.contains { scalar in
            if allowingTab, scalar == "\t" { return false }
            return scalar.properties.generalCategory == .control || Character(scalar).isNewline
        }
    }
}

public enum AppName {
    /// 给卡片与规则键用的应用名:去掉格式字符(有的应用名开头带 U+200E),首尾空白去掉;换行留着,由调用方拒
    public static func clean(_ name: String?) -> String {
        var kept = String.UnicodeScalarView()
        kept.append(contentsOf: (name ?? "").unicodeScalars.filter { $0.properties.generalCategory != .format })
        return String(kept).trimmingCharacters(in: .whitespaces)
    }
}
