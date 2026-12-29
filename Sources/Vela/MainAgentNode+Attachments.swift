import AgentCore
import CommonTools
import EventCore
import Foundation
import Session

/// `input.typed` 事件体里的附件:解出来,把图转成随话带给模型的 JPEG
extension MainAgentPort {
    /// 数组要单独解:`fields` 只留标量。相对路径与认不出的种类不收
    static func attachments(in body: JSON) -> [InputAttachment] {
        guard case .object(let object) = body, case .array(let list)? = object["attachments"] else { return [] }
        let entries: [InputAttachment] = list.compactMap { element in
            guard case .object(let entry) = element else { return nil }
            let values = fields(.object(entry))
            // 名字与路径都要写进给模型的正文:藏得下别的话的整件丢掉(与添加时同一个判法)
            guard let path = values["path"], path.hasPrefix("/"), InputAttachment.isAcceptable(path),
                  let name = values["name"], InputAttachment.isAcceptable(name),
                  let kind = values["kind"].flatMap(InputAttachment.Kind.init(rawValue:)) else { return nil }
            return InputAttachment(path: path, name: name, kind: kind)
        }
        // 事件体可能不是对话窗口发的:个数再截一道
        return Array(entries.prefix(Self.attachmentLimit))
    }

    static let attachmentLimit = 10

    /// 备好一句话的附件:认链接、把图转成 JPEG。`converting` 为假(重投的、上次进程留下的)什么都不读。
    ///
    /// 读盘挪到一条自己的线程上挨个做(`OwnThread.run`,不排共享线程池),不并行:解码时整张进内存,
    /// 几张大图一起解能占到几个 GB。整句有总时限:掉线的网络盘上读图可能永远不返回,同步读取又取消不掉,
    /// 所以到点由等的一方先走,这一件与排在后面的都写明读得太久
    static func prepared(_ attachments: [InputAttachment], converting: Bool, deadline: Duration = .seconds(30),
                         linkRoot: URL = AttachmentStore.standard.root,
                         load: @escaping @Sendable (URL) -> ImageFileLoader.Load = { ImageFileLoader.jpeg($0) }) async -> [PreparedAttachment] {
        guard converting, !attachments.isEmpty else { return attachments.map { PreparedAttachment(attachment: $0) } }
        // 链接先认好:读图超时的那几件也要带着这个记号。只查附件目录下的(本机盘),别去碰用户原来的路径
        let links = Set(attachments.map(\.path).filter {
            $0.hasPrefix(linkRoot.path + "/") && (try? FileManager.default.destinationOfSymbolicLink(atPath: $0)) != nil
        })
        var budget = ImageBudget()
        var done: [Int: PreparedAttachment] = [:]
        let start = ContinuousClock.now
        do {
            for (index, attachment) in attachments.enumerated() {
                done[index] = try await budget.prepare(attachment, isLink: links.contains(attachment.path)) { url in
                    // 这一件分到整句剩下的时限;到点等的一方先走,读的那头在那条线程上跑完、结果丢弃
                    let remaining = deadline - (ContinuousClock.now - start)
                    guard remaining > .zero else { return nil }
                    do {
                        return try await OwnThread.run(within: remaining) { load(url) }
                    } catch is CancellationError {
                        throw CancellationError() // 停止、换对话:剩下的不再读
                    } catch {
                        return nil // 读得太久
                    }
                }
            }
        } catch is CancellationError {
            // 被打断(停止、换对话):读好的照给,没读的落兜底
        } catch {
            // read 只会抛取消,到不了这里;照被打断收场,别让一句话卡住
        }
        return attachments.enumerated().map { index, attachment in
            done[index] ?? PreparedAttachment(attachment: attachment,
                                              problem: attachment.kind == .image ? "画面没带上:读得太久" : nil,
                                              isLink: links.contains(attachment.path))
        }
    }

    /// 一句话里还带得下几张、多少字节。`read`:读这一张(到点等的一方先走时交 nil)
    private struct ImageBudget {
        var images = 0
        var bytes = 0

        mutating func prepare(_ attachment: InputAttachment, isLink: Bool,
                              read: @Sendable (URL) async throws -> ImageFileLoader.Load?) async throws -> PreparedAttachment {
            func result(jpeg: Data? = nil, problem: String? = nil) -> PreparedAttachment {
                PreparedAttachment(attachment: attachment, jpeg: jpeg, problem: problem.map { "画面没带上:\($0)" }, isLink: isLink)
            }
            guard attachment.kind == .image else { return result() }
            images += 1
            let limit = SessionRequestAssembly.userImageLimit
            guard images <= limit else { return result(problem: "一次最多带 \(limit) 张画面") }
            guard let loaded = try await read(URL(fileURLWithPath: attachment.path)) else {
                return result(problem: "读得太久")
            }
            switch loaded {
            case .jpeg(let data):
                guard bytes + data.count <= SessionRequestAssembly.userImageByteLimit else {
                    return result(problem: "这句话带的图加起来太大")
                }
                bytes += data.count
                return result(jpeg: data)
            case .failed(let reason):
                // 系统给的报错原文不带出去,只说读不了
                let raw = reason.hasPrefix(ImageFileLoader.unreadable) && reason != ImageFileLoader.noPermission
                return result(problem: raw ? ImageFileLoader.unreadable : reason)
            }
        }
    }
}
