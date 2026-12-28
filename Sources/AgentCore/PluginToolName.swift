/// 插件动作在工具目录里的名字(ADR-0045):`plugin__<插件>__<动作>`。
/// 插件收发走 EventHub,不是 MCP 工具:前缀分开,门控、权限清单、显示各认各的
public enum PluginToolName {
    public static let prefix = "plugin__"

    /// `plugin` 是清单校验过的插件名(小写字母、数字、-),`action` 是清单里的动作名
    public static func make(plugin: String, action: String) -> String {
        QualifiedToolName.make(prefix: prefix, owner: plugin, name: action)
    }

    /// 是不是插件动作
    public static func isPlugin(_ name: String) -> Bool {
        name.hasPrefix(prefix)
    }

    /// 不是插件动作名或缺一段的返回 nil
    public static func split(_ name: String) -> (plugin: String, action: String)? {
        QualifiedToolName.split(name, prefix: prefix).map { ($0.owner, $0.name) }
    }

    /// 超长截短过的名字:动作原名看不全
    public static func isShortened(_ name: String) -> Bool {
        QualifiedToolName.isShortened(name)
    }

    /// agent 工具名单里放行一个插件全部动作的写法
    public static func allActions(of plugin: String) -> String {
        prefix + plugin + QualifiedToolName.separator + "*"
    }
}
