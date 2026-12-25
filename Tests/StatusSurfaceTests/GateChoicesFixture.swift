@testable import StatusSurface

/// 测试里拼一组放行卡选项:只写关心的那几项
@MainActor
func choices(deny: @escaping @MainActor () -> Void = {}, always: GateAlwaysOption? = nil,
             conversation: GateAlwaysOption? = nil, approve: (@MainActor () -> Void)? = {}) -> GateChoices {
    GateChoices(deny: deny, always: always, conversation: conversation, approve: approve)
}
