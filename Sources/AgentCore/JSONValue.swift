import Foundation
import SessionCore

// 任意 JSON 值(工具参数的无损载体):切换后 AgentCore 用 SessionCore 的那一份(ADR-0033 第 5.2 节
// 「`JSONValue` 先从 AgentCore 原样复制进 SessionCore,切换时改成别名」),两个模块里是同一个类型。
// 解析、编码与取值的辅助都在 SessionCore 的定义里。
public typealias JSONValue = SessionCore.JSONValue
