import Foundation

/// 读网页只问「模型自己拼出来的网址」(ADR-0048 第 8 条):网址能夹带数据,被网页里的话诱导时,
/// 读一个网址就等于把数据发出去。这场会话里出现过的直接读;不收的网址当场拒(第 9 条)
public struct WebFetchRule: GateRule {
    static let prefix = "web-fetch:"

    public init() {}

    public func judge(_ call: ToolCall, in scene: GateScene) -> GateJudgement {
        guard call.name == "web_fetch" else { return .pass }
        switch WebAddress.check(call.string("url")) {
        case .failure(let refusal):
            return .reject(refusal.reason)
        case .success(let address):
            guard !scene.seenAddress(address) else { return .pass }
            let id = Self.prefix + address.host
            let kind = GateClass(key: id, scope: "读 \(address.host) 的网页")
            // 嵌着另一个网址的:对主机的「始终允许」管不到它要转去哪,每次都问
            let forwards = address.carriesAddress
            let question = forwards
                ? "读这个网页?网址里还嵌着另一个网址,可能把数据转到别处"
                : "读这个网页?网址不是你给的,也不在搜到和读到的内容里,可能夹带着数据"
            return .ask([GateAsk(ruleID: id, kind: kind, always: forwards ? nil : kind.always, question: question,
                                 detail: address.sent)])
        }
    }
}
