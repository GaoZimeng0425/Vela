import Foundation
import AgentCore

/// 带图的请求该发给谁:包在决策模型外面。
/// 请求里没图 → 决策模型;有图且配了能看图的模型 → 那个模型(它的客户端带着决策模型的其余配置);
/// 有图但没有能看图的模型 → 去掉图片、在观察文字末尾注明,仍发给决策模型
public struct ImageRoutingModel: LanguageModel {
    public static let droppedImageNote = "(这次的截图没有发出来:没有配能看图的模型。)"

    private let text: any LanguageModel
    private let image: (any LanguageModel)?

    public init(text: any LanguageModel, image: (any LanguageModel)?) {
        self.text = text
        self.image = image
    }

    public func stream(_ request: ModelRequest) -> AsyncThrowingStream<ModelEvent, Error> {
        guard request.items.contains(where: Self.carriesImage) else { return text.stream(request) }
        if let image { return image.stream(request) }
        return text.stream(Self.strippingImages(request))
    }

    private static func carriesImage(_ item: ConversationItem) -> Bool {
        if case .observation(let observation) = item { return observation.imageJPEG != nil }
        return false
    }

    private static func strippingImages(_ request: ModelRequest) -> ModelRequest {
        let items = request.items.map { item -> ConversationItem in
            guard case .observation(let observation) = item, observation.imageJPEG != nil else { return item }
            return .observation(Observation(text: observation.text + "\n" + droppedImageNote,
                                            capturedAt: observation.capturedAt))
        }
        return ModelRequest(system: request.system, items: items, tools: request.tools,
                            runtimeContext: request.runtimeContext, controls: request.controls)
    }
}
