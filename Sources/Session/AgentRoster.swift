/// 干活 Agent 看到的身份清单(ADR-0064 决定 11),由配置生成:第一行是主 Agent,后面是各干活身份
public enum AgentRoster {
    public static func text(_ workers: [(id: String, summary: String)]) -> String {
        let main = "- \(AgentProfile.mainID):主 Agent,接用户的话、把结果转告用户;只能给它捎话(task_id 填 \(AgentProfile.mainID)),不能派活给它"
        return (["身份清单(派活的 kind 与捎话的对象):", main] + workers.map { "- \($0.id):\($0.summary)" }).joined(separator: "\n")
    }
}
