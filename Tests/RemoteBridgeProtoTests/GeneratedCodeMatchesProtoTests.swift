import Foundation
import GRPCCore
import RemoteBridgeProto
import Testing

/// 生成的代码要与 `proto/` 对得上(ADR-0036 第 5 节):改了契约、没重新生成,这里先红。
/// 比的是每个服务的全名与方法清单的先后,以及契约里有没有这里没列到的新服务
struct GeneratedCodeMatchesProtoTests {
    /// 每个服务:契约文件名(不含扩展名)、服务名、生成的描述符与方法清单
    private let services: [(file: String, name: String, service: GRPCCore.ServiceDescriptor,
                            methods: [GRPCCore.MethodDescriptor])] = [
        ("meta", "MetaService", Vela_Remote_V1_MetaService.descriptor, Vela_Remote_V1_MetaService.Method.descriptors),
        ("conversation", "ConversationService",
         Vela_Remote_V1_ConversationService.descriptor, Vela_Remote_V1_ConversationService.Method.descriptors),
        ("attachments", "AttachmentService",
         Vela_Remote_V1_AttachmentService.descriptor, Vela_Remote_V1_AttachmentService.Method.descriptors),
        ("tasks", "TaskService", Vela_Remote_V1_TaskService.descriptor, Vela_Remote_V1_TaskService.Method.descriptors),
        ("approvals", "ApprovalService",
         Vela_Remote_V1_ApprovalService.descriptor, Vela_Remote_V1_ApprovalService.Method.descriptors),
        ("questions", "QuestionService",
         Vela_Remote_V1_QuestionService.descriptor, Vela_Remote_V1_QuestionService.Method.descriptors),
        ("pushes", "PushService", Vela_Remote_V1_PushService.descriptor, Vela_Remote_V1_PushService.Method.descriptors),
        ("commands", "CommandService",
         Vela_Remote_V1_CommandService.descriptor, Vela_Remote_V1_CommandService.Method.descriptors),
    ]

    /// 本文件在 Tests/RemoteBridgeProtoTests/ 下,往上三层是仓库根
    private var protoDirectory: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("proto/vela/remote/v1", isDirectory: true)
    }

    @Test("每个服务:全名对得上,方法名与先后同契约一致")
    func servicesMatchTheContract() throws {
        for entry in services {
            let text = try source(entry.file)
            #expect(entry.service.fullyQualifiedService == "vela.remote.v1.\(entry.name)")
            #expect(serviceNames(in: text) == [entry.name])
            #expect(entry.methods.map(\.method) == rpcNames(in: text), "契约文件:\(entry.file).proto")
        }
    }

    @Test("契约里的服务没有漏掉的:新增了服务、这里没列上就红")
    func noServiceIsLeftOut() throws {
        var declared: [String] = []
        for file in try FileManager.default.contentsOfDirectory(atPath: protoDirectory.path) where file.hasSuffix(".proto") {
            declared += serviceNames(in: try source(String(file.dropLast(6))))
        }
        #expect(declared.sorted() == services.map(\.name).sorted())
    }

    private func source(_ file: String) throws -> String {
        try String(contentsOf: protoDirectory.appendingPathComponent("\(file).proto"), encoding: .utf8)
    }

    /// 顶格的 `service 名字 {` 行里的名字
    private func serviceNames(in text: String) -> [String] {
        text.split(separator: "\n").compactMap { line in
            guard line.hasPrefix("service ") else { return nil }
            return line.dropFirst("service ".count).split(whereSeparator: { $0 == "{" || $0 == " " }).first.map(String.init)
        }
    }

    /// `rpc 名字(…)`,缩进随意
    private func rpcNames(in text: String) -> [String] {
        text.split(separator: "\n").compactMap { line in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("rpc ") else { return nil }
            return trimmed.dropFirst("rpc ".count).split(separator: "(").first.map(String.init)
        }
    }
}
