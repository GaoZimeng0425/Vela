import AgentCore
import RemoteBridgeProto

/// 契约与 Mac 之间的权限档 / 思考强度换算(两边共用一份:快照下发与手机写回同读这里,
/// 原先在 `PhoneConversationSource` 里私有,手机命令也要换算后挪出来)。
/// Mac 的取值来处:`PermissionMode`(AgentCore);思考强度是「low | high | max」字符串。
enum PhoneOptionMapping {
    /// Mac 的权限档 → 契约的
    static func proto(_ mode: PermissionMode) -> Vela_Remote_V1_PermissionMode {
        switch mode {
        case .standard: .standard
        case .autoApprove: .autoApprove
        case .readOnly: .readOnly
        }
    }

    /// 契约的权限档 → Mac 的(UNSPECIFIED 落回「标准」:服务已把 UNSPECIFIED 拒在前面,这里到不了)
    static func mac(_ mode: Vela_Remote_V1_PermissionMode) -> PermissionMode {
        switch mode {
        case .autoApprove: .autoApprove
        case .readOnly: .readOnly
        default: .standard
        }
    }

    /// Mac 的思考强度(low | high | max)→ 契约的(认不得的落回 low,同 ``ModelPreferences`` 的口径)
    static func proto(_ level: String) -> Vela_Remote_V1_Effort {
        switch level {
        case "high": .high
        case "max": .max
        default: .low
        }
    }

    /// 契约的思考强度 → Mac 的(UNSPECIFIED 落回 low:服务已把 UNSPECIFIED 拒在前面,这里到不了)
    static func mac(_ effort: Vela_Remote_V1_Effort) -> String {
        switch effort {
        case .high: "high"
        case .max: "max"
        default: "low"
        }
    }
}
