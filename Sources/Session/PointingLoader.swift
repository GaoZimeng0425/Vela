import CoreGraphics
import Foundation

/// 装填(ADR-0019 第 2、3 条)的纯状态:选中一个指点工具、让覆盖窗接管鼠标。装填只有两路——
/// 工具栏按钮(粘住)与工具键(按住期间);两路都没有 = 没装填,鼠标照常操作底下的应用。
/// 只管「现在装填着谁」,窗口、指针、查找都不在这里
public struct PointingLoader: Equatable, Sendable {
    public enum Source: Equatable, Sendable {
        case toolbar
        case key
    }

    /// 此刻装填着的工具与它的来路
    public struct Loaded: Equatable, Sendable {
        public let tool: PointingTool
        public let source: Source

        public init(tool: PointingTool, source: Source) {
            self.tool = tool
            self.source = source
        }
    }

    /// 工具栏点的那个:再点一下同一个才卸
    public private(set) var sticky: PointingTool?
    /// 此刻按着的工具键,按按下的先后
    public private(set) var held: [PointingTool] = []
    /// 有一个手势正在做
    public private(set) var gesturing = false

    public init() {}

    /// 按着的工具键优先(后按的优先),其次工具栏点的
    public var loaded: Loaded? {
        if let key = held.last { return Loaded(tool: key, source: .key) }
        if let sticky { return Loaded(tool: sticky, source: .toolbar) }
        return nil
    }

    /// 点了工具栏上的一个工具:没装填或装着别的就换成它,装着它就卸下。手势做到一半不理——
    /// 做完这一笔之前换工具,这一笔算谁的不清楚
    public mutating func toolbarTapped(_ tool: PointingTool) {
        guard !gesturing else { return }
        sticky = sticky == tool ? nil : tool
    }

    public mutating func keyDown(_ tool: PointingTool) {
        held.removeAll { $0 == tool }
        held.append(tool)
    }

    public mutating func keyUp(_ tool: PointingTool) {
        held.removeAll { $0 == tool }
    }

    /// 手势开始:装填着才开得起来
    @discardableResult
    public mutating func gestureBegan() -> Bool {
        guard loaded != nil, !gesturing else { return false }
        gesturing = true
        return true
    }

    /// 手势做完,`tool` 是开始时装填着的那个。圈选画完一圈、截图截完一张就卸(两路都卸,键还按着也算卸了:
    /// 要再做一处得再按一次);图钉留着——工具栏点的、按住工具键的都能连点几个,前者再点一下卸,后者松键卸
    public mutating func gestureEnded(with tool: PointingTool) {
        guard gesturing else { return }
        gesturing = false
        guard tool == .lasso || tool == .screenshot else { return }
        sticky = nil
        held.removeAll { $0 == tool }
    }

    /// 手势作废(Esc、会话结束):什么都不卸,装填照旧,由调用方接着处理
    public mutating func gestureCancelled() {
        gesturing = false
    }

    /// Esc:两路全卸下。按着的工具键此刻其实还按着:之后它松开无事发生,再按才重新装填
    public mutating func unloadAll() {
        sticky = nil
        held = []
        gesturing = false
    }

    /// 会话结束、这一场作废:归零。工具键还按着也不带到下一场——下一场里它才松开时不会被当成「还按着」
    public mutating func reset() {
        self = PointingLoader()
    }
}
