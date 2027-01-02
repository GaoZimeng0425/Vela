import AgentCore
import Foundation

/// 带图的请求该发给谁:包在决策模型外面。
/// 观察图:有图且配了能看图的模型 → 那个模型(它的客户端带着决策模型的其余配置);没有 → 去掉图、在观察文字末尾注明。
/// 用户附的图只算「这一轮的」(上一条收口回复之后):有就发给看图模型;更早的一律去掉并注明,
/// 不然附过一次图,之后每句话都得走看图模型
public struct ImageRoutingModel: LanguageModel {
    public static let droppedImageNote = "(这次的截图没有发出来:没有配能看图的模型。)"
    public static let earlierUserImageNote = "(这句话附的图这次没带上,要再看用 read_image 读上面的路径。)"
    public static let unseenUserImageNote = "(这句话附的图没有发出来:没有配能看图的模型。)"

    private let text: any LanguageModel
    private let image: (any LanguageModel)?

    public init(text: any LanguageModel, image: (any LanguageModel)?) {
        self.text = text
        self.image = image
    }

    public func stream(_ request: ModelRequest) -> AsyncThrowingStream<ModelEvent, Error> {
        let closing = request.items.lastIndex {
            if case .assistant(let reply) = $0 { reply.calls.isEmpty } else { false }
        } ?? -1
        let current = request.items.enumerated().contains { $0.offset > closing && Self.carriesUserImage($0.element) }
        if let image, current || request.items.contains(where: Self.carriesScreenshot) {
            return image.stream(Self.strippingUserImages(request, through: closing, note: Self.earlierUserImageNote))
        }
        guard image == nil else {
            return text.stream(Self.strippingUserImages(request, through: closing, note: Self.earlierUserImageNote))
        }
        let stripped = Self.strippingUserImages(request, through: request.items.count - 1, note: Self.unseenUserImageNote)
        return text.stream(Self.strippingScreenshots(stripped))
    }

    private static func carriesScreenshot(_ item: ConversationItem) -> Bool {
        if case .observation(let observation) = item { return observation.imageJPEG != nil }
        return false
    }

    private static func carriesUserImage(_ item: ConversationItem) -> Bool {
        if case .userWithImages(_, let images) = item { return images.contains { $0.jpeg != nil } }
        return false
    }

    /// 序号不超过 `last` 的用户附图去掉,文字末尾注明。
    private static func strippingUserImages(_ request: ModelRequest, through last: Int, note: String) -> ModelRequest {
        replacingItems(request, request.items.enumerated().map { index, item in
            guard index <= last, carriesUserImage(item), case .userWithImages(let body, _) = item else { return item }
            return .user(body + "\n" + note)
        })
    }

    private static func strippingScreenshots(_ request: ModelRequest) -> ModelRequest {
        replacingItems(request, request.items.map { item in
            guard case .observation(let observation) = item, observation.imageJPEG != nil else { return item }
            return .observation(Observation(text: observation.text + "\n" + droppedImageNote,
                                            capturedAt: observation.capturedAt))
        })
    }

    private static func replacingItems(_ request: ModelRequest, _ items: [ConversationItem]) -> ModelRequest {
        ModelRequest(system: request.system, items: items, tools: request.tools,
                     runtimeContext: request.runtimeContext, controls: request.controls, sessionID: request.sessionID)
    }
}
