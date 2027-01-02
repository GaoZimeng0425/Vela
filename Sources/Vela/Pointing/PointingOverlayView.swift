import AppKit
import ScreenContext
import Session
import StatusSurface

/// 笔迹与记号画在任意桌面内容上,不是玻璃上的白阶(`DESIGN.md` 的白阶令牌只管玻璃卡上那几层,
/// 换不到这一层),不透明度就地具名,便于评审对照。记号的 x 小窗(`PointingMarkerClose.swift`)用同一套墨色
enum InkAlpha {
    static let inFlightStroke: CGFloat = 0.8 // 进行中的圈选笔画
    static let finishedLoop: CGFloat = 0.35 // 画完的圈,留到这一批收尾
    static let markerBackdrop: CGFloat = 0.65 // 记号胶囊的底(黑)
    static let markerBorder: CGFloat = 0.2 // 记号胶囊一圈细边(白)
    static let markerLabel: CGFloat = 0.7 // 记号里「角色「标签」」的白
    static let strokeHalo: CGFloat = 0.7 // 笔迹下面那层黑边的浓度(按笔迹自己的浓度等比)
    static let hoverOutline: CGFloat = 0.9 // 选择器悬停高亮的描边(白,墨色与记号同一套)
    static let hoverFill: CGFloat = 0.14 // 悬停高亮的淡填充(黑)
}

/// 覆盖窗的内容视图(每块屏的层装一个):收鼠标手势(图钉 / 圈选)、画进行中的笔画、
/// 画完的圈与记号。窗口从不成为 key,指针用 tracking area(`.activeAlways`)设,
/// 不依赖 cursorRect;`acceptsFirstMouse` 放行首击(面板不激活 app,不放行第一下会被吞)。
@MainActor
final class PointingOverlayView: NSView {
    /// 现在装填的工具(nil = 没装填):按下判定与指针都看它;由 `PointingOverlay` 接线
    var loadedTool: (() -> PointingTool?)?
    /// 主显示器整块高度:AppKit 坐标 ↔ 屏幕点换算用;由 `PointingOverlay` 接线
    var primaryHeight: (() -> CGFloat)?
    /// 这一笔属于哪一批(笔迹归属,批收尾按归属清):由 `PointingOverlay` 接线
    var pointingOwner: (() -> UInt64?)?
    /// 选择器悬停的读链口(ADR-0050):由 `PointingOverlay` 接线;状态与滚轮在 `PointingHovering.swift` 的扩展
    var hoverProbe: (@Sendable (CGPoint) -> ProbedChain?)?
    /// 悬停读到 / 挪出菜单级窗口(ADR-0057 决定 1):overlay 据此把覆盖窗提到菜单之上或落回;
    /// 清悬停也带 false 落回。由 `PointingOverlay` 接线
    var onMenuRaised: ((Bool) -> Void)?
    /// 悬停状态:最新读到的链、链上选中的层级(滚轮换过算数)、在飞读任务的最新点
    var hoverChain: ProbedChain?
    var hoverLevel: Int?
    var hoverPending: CGPoint?
    var hoverTask: Task<Void, Never>?
    /// 滚轮的累计位移(触控板分级用,`PointingHovering.level`)
    var wheelRest: CGFloat = 0
    /// 按下、开始做一个手势(overlay 据此转 `onGestureBegan` 并收紧其他屏)
    var onPressBegan: (() -> Void)?
    /// 手势做完(已按按下那一刻的工具判定过),overlay 恢复穿透并转给 `onGesture`
    var onGestureDone: ((PointingGesture) -> Void)?

    // 手势进行中(一笔做完或作废就清空)
    private var pressedAt: CGPoint?
    private var pressTool: PointingTool?
    private var stroke: [CGPoint] = []
    private var cancelled = false
    /// 有一笔正在按着(悬停节流看它;`PointingHovering.swift` 的扩展用)
    var isPressing: Bool { pressedAt != nil }

    // 屏上留着的东西(带归属,overlay 按批清;记号由 overlay 推整表;进行中的笔画只有自己知道)
    private var finishedLoops: [(owner: UInt64, points: [CGPoint])] = []
    private var finishedFrames: [(owner: UInt64, rect: CGRect)] = [] // 截图截过的框,留到这一批收尾
    private var finishedArrows: [(owner: UInt64, from: CGPoint, to: CGPoint)] = [] // 画过的箭头,同上
    private var markers: [Int: PointingMarker] = [:]

    /// 描边宽度:`DESIGN.md` 没有对应的令牌(它只管玻璃卡上的东西),这里照工单定死
    private static let inFlightWidth: CGFloat = 2
    private static let finishedWidth: CGFloat = 1
    /// 黑边往两侧各宽出多少
    private static let haloWidth: CGFloat = 1

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
    }

    // MARK: - 手势

    override func mouseDown(with event: NSEvent) {
        guard let tool = loadedTool?(), let height = primaryHeight?() else { return } // 没装填到不了这里:穿透着
        pressedAt = PointingOverlay.screenPoint(fromAppKit: appKitPoint(of: event), primaryHeight: height)
        pressTool = tool
        stroke = []
        cancelled = false
        needsDisplay = true
        onPressBegan?()
    }

    override func mouseDragged(with event: NSEvent) {
        guard pressedAt != nil, let height = primaryHeight?() else { return }
        let point = PointingOverlay.screenPoint(fromAppKit: appKitPoint(of: event), primaryHeight: height)
        stroke = Self.stroke(byAppending: point, to: stroke)
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        defer { discardInFlight() }
        guard !cancelled, let tool = pressTool, let pressedAt else { return } // 作废过的松开不算数
        // 按下点与笔画在 mouseDown / dragged 时已换算成屏幕点,这里只做判定
        let gesture = PointingOverlay.gesture(tool: tool, pressedAt: pressedAt, stroke: stroke, hoverLevel: hoverLevel)
        let owner = pointingOwner?() ?? 0
        switch gesture {
        case .lasso(let loop):
            finishedLoops.append((owner, loop)) // 圈的轮廓留到这一批收尾,用户看得到自己圈了什么
        case .screenshot(let frame):
            finishedFrames.append((owner, frame)) // 截过的框留到这一批收尾,用户看得到自己截了哪块
        case .arrow(let from, let to):
            finishedArrows.append((owner, from, to))
        case .pin, .select, .selectBox, .screenshotWindow:
            break // 没有轮廓可留;框选的记号按收到的元素各放一处(ADR-0057)
        }
        needsDisplay = true
        onGestureDone?(gesture)
    }

    /// 鼠标移动(跟踪区开着 `.mouseMoved`):选择器悬停用,见 `PointingHovering.swift`
    override func mouseMoved(with event: NSEvent) {
        guard let height = primaryHeight?() else { return }
        hoverMoved(to: PointingOverlay.screenPoint(fromAppKit: appKitPoint(of: event), primaryHeight: height))
    }

    /// 滚轮:只在装填着选择器且没有一笔按着时接(覆盖窗装填着本来就接管鼠标;其余工具穿透,
    /// 应用照常收到滚动;按住期间滚轮不参与——拖框手滑带滚轮不该把悬停层级换掉,ADR-0057)。
    /// 触控板的惯性(momentumPhase)不计——免得一甩冲到顶(ADR-0050)。惯性判定用空集比较:
    /// `momentumPhase` 的类型是 `NSEventPhase`,写成 `== .none` 会被解析成与 `Optional.none` 比较
    /// 而恒为假(2026-12-30 插桩证实,惯性从此根本挡不住也放不进——ADR-0050 的隐性 bug,顺手修正)
    override func scrollWheel(with event: NSEvent) {
        guard loadedTool?() == .selector, event.momentumPhase == [], !isPressing else { return }
        wheel(levelMovedBy: event.deltaY, precise: event.hasPreciseScrollingDeltas)
    }

    /// 作废正在做的手势(overlay 的 `cancelGesture` 走到这):之后的松开忽略,进行中的笔迹清掉
    func cancelStroke() {
        cancelled = true
        discardInFlight()
    }

    /// 一批收尾:清它这一批的笔迹(记号由 overlay 推整表带走)
    func drop(owner: UInt64) {
        finishedLoops.removeAll { $0.owner == owner }
        finishedFrames.removeAll { $0.owner == owner }
        finishedArrows.removeAll { $0.owner == owner }
        needsDisplay = true
    }

    /// 撤掉一处指向(ADR-0049 真机反馈「已选」行的 x):它的轮廓(圈的轨迹、截过的框)一并收走
    func drop(gesture: PointingGesture) {
        switch gesture {
        case .lasso(let loop): finishedLoops.removeAll { $0.points == loop }
        case .screenshot(let rect): finishedFrames.removeAll { $0.rect == rect }
        case .arrow(let from, let to): finishedArrows.removeAll { $0.from == from && $0.to == to }
        case .pin, .select, .selectBox, .screenshotWindow: break // 没有轮廓可收
        }
        needsDisplay = true
    }

    /// 测试与核对用:屏上笔迹的归属(画完的圈与截过的框)
    var inkOwners: [UInt64] { finishedLoops.map(\.owner) + finishedFrames.map(\.owner) + finishedArrows.map(\.owner) }

    /// 笔画采样:离上一个点不到 1pt 的点不加——手抖不该把笔画堆成一团
    static func stroke(byAppending point: CGPoint, to stroke: [CGPoint], minDistance: CGFloat = 1) -> [CGPoint] {
        if let last = stroke.last, hypot(point.x - last.x, point.y - last.y) < minDistance {
            return stroke
        }
        return stroke + [point]
    }

    private func discardInFlight() {
        pressedAt = nil
        pressTool = nil
        stroke = []
        needsDisplay = true
    }

    /// 事件位置 → AppKit 全局坐标(底左原点):窗口坐标 → 视图所在坐标系之外(即窗口)→ 屏幕;换算成屏幕点在各手势入口自己做
    private func appKitPoint(of event: NSEvent) -> CGPoint {
        guard let window else { return event.locationInWindow }
        return window.convertPoint(toScreen: convert(event.locationInWindow, to: nil))
    }

    // MARK: - 画

    override func draw(_ dirtyRect: NSRect) {
        for loop in finishedLoops {
            strokeOutline(loop.points, alpha: InkAlpha.finishedLoop, width: Self.finishedWidth, closed: true)
        }
        for frame in finishedFrames {
            rectOutline(frame.rect, alpha: InkAlpha.finishedLoop, width: Self.finishedWidth)
        }
        for arrow in finishedArrows {
            strokeArrow(from: arrow.from, to: arrow.to, alpha: InkAlpha.finishedLoop, width: Self.finishedWidth)
        }
        if pressTool == .arrow, let start = pressedAt, let last = stroke.last {
            strokeArrow(from: start, to: last, alpha: InkAlpha.inFlightStroke, width: Self.inFlightWidth)
        } else if pressTool == .screenshot || pressTool == .selector, let start = pressedAt, let last = stroke.last {
            // 截图与选择器拖框(ADR-0057):画的是按下点到最后一笔的矩形,不是笔迹(同一支画法)
            rectOutline(PointingOverlay.frame(from: start, to: last), alpha: InkAlpha.inFlightStroke, width: Self.inFlightWidth)
        } else if stroke.count > 1 {
            strokeOutline(stroke, alpha: InkAlpha.inFlightStroke, width: Self.inFlightWidth, closed: false)
        }
        drawMarkers()
        drawHover()
    }

    /// 矩形描边(截图的框):与笔迹同一张方子——白线垫黑边,亮暗桌面都看得见
    private func rectOutline(_ rect: CGRect, alpha: CGFloat, width: CGFloat) {
        let topLeft = viewPoint(of: CGPoint(x: rect.minX, y: rect.minY))
        let bottomRight = viewPoint(of: CGPoint(x: rect.maxX, y: rect.maxY))
        let path = NSBezierPath(rect: NSRect(
            x: min(topLeft.x, bottomRight.x), y: min(topLeft.y, bottomRight.y),
            width: abs(bottomRight.x - topLeft.x), height: abs(bottomRight.y - topLeft.y)))
        path.lineWidth = width + Self.haloWidth * 2
        NSColor.black.withAlphaComponent(alpha * InkAlpha.strokeHalo).setStroke()
        path.stroke()
        path.lineWidth = width
        NSColor.white.withAlphaComponent(alpha).setStroke()
        path.stroke()
    }

    /// 箭头:直线加两撇箭尖,笔触与圈选同一张方子
    private func strokeArrow(from: CGPoint, to: CGPoint, alpha: CGFloat, width: CGFloat) {
        strokeOutline([from, to], alpha: alpha, width: width, closed: false)
        strokeOutline(Self.arrowHead(from: from, to: to), alpha: alpha, width: width, closed: false)
    }

    /// 箭尖的三个点(一撇、尖、另一撇):撇长 12 点,各偏开 30 度
    static func arrowHead(from: CGPoint, to: CGPoint) -> [CGPoint] {
        let back = atan2(from.y - to.y, from.x - to.x)
        let wing = { (turn: CGFloat) in CGPoint(x: to.x + 12 * cos(back + turn), y: to.y + 12 * sin(back + turn)) }
        return [wing(.pi / 6), to, wing(-.pi / 6)]
    }

    private func strokeOutline(_ points: [CGPoint], alpha: CGFloat, width: CGFloat, closed: Bool) {
        guard let first = points.first else { return }
        let path = NSBezierPath()
        path.lineCapStyle = .round
        path.lineJoinStyle = .round
        path.lineWidth = width
        path.move(to: viewPoint(of: first))
        for point in points.dropFirst() {
            path.line(to: viewPoint(of: point))
        }
        if closed { path.close() }
        // 先垫一层黑边:白笔迹画在浅色内容上(白底的文档、网页)也看得见
        path.lineWidth = width + Self.haloWidth * 2
        NSColor.black.withAlphaComponent(alpha * InkAlpha.strokeHalo).setStroke()
        path.stroke()
        path.lineWidth = width
        NSColor.white.withAlphaComponent(alpha).setStroke()
        path.stroke()
    }

    /// 屏幕点 → 本视图的坐标(经 AppKit 全局坐标换回)
    private func viewPoint(of point: CGPoint) -> NSPoint {
        guard let window, let height = primaryHeight?() else { return point }
        let appKit = PointingOverlay.appKitPoint(fromScreen: point, primaryHeight: height)
        return convert(window.convertFromScreen(NSRect(origin: appKit, size: .zero)).origin, from: nil)
    }

    /// 屏幕矩形 → 本视图的矩形(两个对角各换一次,方向随副屏位置翻正)
    private func viewRect(of rect: CGRect) -> NSRect {
        let topLeft = viewPoint(of: CGPoint(x: rect.minX, y: rect.maxY))
        let bottomRight = viewPoint(of: CGPoint(x: rect.maxX, y: rect.minY))
        return NSRect(
            x: min(topLeft.x, bottomRight.x), y: min(topLeft.y, bottomRight.y),
            width: abs(bottomRight.x - topLeft.x), height: abs(bottomRight.y - topLeft.y))
    }

    // MARK: - 选择器的悬停(ADR-0050)

    /// 高亮框的圆角与描边宽
    private static let hoverRadius: CGFloat = 6
    private static let hoverWidth: CGFloat = 2

    /// 高亮当前层级节点:圆角描边(白 + 黑垫边,与笔迹同一张方子)+ 淡填充;
    /// 旁边的卡写「角色「标题」」、面包屑与「滚轮 换层级」(画法复用记号胶囊)
    private func drawHover() {
        guard loadedTool?() == .selector, let chain = hoverChain, let level = hoverLevel,
              chain.frames.indices.contains(level)
        else { return }
        let card = PointingHovering.card(for: chain, level: level)
        let highlight = viewRect(of: card.highlight)
        guard highlight.width > 0, highlight.height > 0 else { return }
        let path = NSBezierPath(roundedRect: highlight, xRadius: Self.hoverRadius, yRadius: Self.hoverRadius)
        NSColor.black.withAlphaComponent(InkAlpha.hoverFill).setFill()
        path.fill()
        path.lineWidth = Self.hoverWidth + Self.haloWidth * 2
        NSColor.black.withAlphaComponent(InkAlpha.hoverOutline * InkAlpha.strokeHalo).setStroke()
        path.stroke()
        path.lineWidth = Self.hoverWidth
        NSColor.white.withAlphaComponent(InkAlpha.hoverOutline).setStroke()
        path.stroke()
        drawHoverCard(card, highlight: highlight)
    }

    /// 悬停的卡:黑底白字胶囊(墨色与记号同一套),放高亮框上方居中、放不下放下方
    private func drawHoverCard(_ card: PointingHovering.Card, highlight: NSRect) {
        let titleFont = NSFont.systemFont(ofSize: DesignTokens.Typography.labelSize, weight: .medium)
        let captionFont = NSFont.systemFont(ofSize: DesignTokens.Typography.captionSize)
        var lines: [NSAttributedString] = [
            NSAttributedString(string: card.title,
                               attributes: [.font: titleFont, .foregroundColor: NSColor.white]),
        ]
        if !card.breadcrumb.isEmpty {
            lines.append(NSAttributedString(string: card.breadcrumb, attributes: [
                .font: captionFont, .foregroundColor: NSColor.white.withAlphaComponent(InkAlpha.markerLabel),
            ]))
        }
        lines.append(NSAttributedString(string: PointingHovering.Card.hint, attributes: [
            .font: captionFont, .foregroundColor: NSColor.white.withAlphaComponent(InkAlpha.markerLabel),
        ]))
        let padding = DesignTokens.Spacing.xs
        let gap: CGFloat = 2 // 行距不在令牌里,照附件块 caption 的排法
        let sized = lines.map { ($0, $0.size()) }
        let width = sized.map(\.1.width).max() ?? 0
        let height = sized.map(\.1.height).reduce(0, +) + CGFloat(sized.count - 1) * gap + padding * 2
        let rect = PointingHovering.cardRect(
            of: NSSize(width: width + padding * 2, height: height), above: highlight, in: bounds)
        let capsule = NSBezierPath(
            roundedRect: rect, xRadius: DesignTokens.Radius.full, yRadius: DesignTokens.Radius.full)
        NSColor.black.withAlphaComponent(InkAlpha.markerBackdrop).setFill()
        capsule.fill()
        NSColor.white.withAlphaComponent(InkAlpha.markerBorder).setStroke()
        capsule.lineWidth = 1
        capsule.stroke()
        var y = rect.maxY - padding - sized[0].1.height
        for (text, size) in sized {
            text.draw(at: NSPoint(x: rect.midX - size.width / 2, y: y))
            y -= size.height + gap
        }
    }

    // MARK: - 记号

    /// overlay 每次都推整表:同序号换掉、新序号加上
    func replaceMarkers(_ markers: [Int: PointingMarker]) {
        self.markers = markers
        needsDisplay = true
    }

    private func drawMarkers() {
        guard !markers.isEmpty, let window, let height = primaryHeight?() else { return }
        for marker in markers.values.sorted(by: { $0.ordinal < $1.ordinal }) {
            let appKit = PointingOverlay.appKitPoint(fromScreen: marker.anchor ?? marker.gesture.anchor, primaryHeight: height)
            guard window.frame.contains(appKit) else { continue } // 别的屏的记号由那块屏的层画
            let base = window.convertFromScreen(NSRect(origin: appKit, size: .zero)).origin
            drawMarker(marker, at: convert(base, from: nil))
        }
    }

    /// 记号胶囊:序号(lead、中等字重、白)+ 认出元素时的人读详情(caption、白 70%)。
    /// 口径走 `AXSnapshot.Element.displayText`(应用级「应用「名」」、窗口级「窗口「标题」」、
    /// 其余 shortRole「标签」,ADR-0050);标签先截 24 字再包引号,收尾的「」不丢
    private func drawMarker(_ marker: PointingMarker, at anchor: NSPoint) {
        let text = Self.markerText(for: marker)
        let textSize = text.size()
        let rect = Self.capsuleRect(of: textSize, at: anchor)
        let padding = DesignTokens.Spacing.xs
        let capsule = NSBezierPath(
            roundedRect: rect,
            xRadius: DesignTokens.Radius.full, yRadius: DesignTokens.Radius.full)
        NSColor.black.withAlphaComponent(InkAlpha.markerBackdrop).setFill()
        capsule.fill()
        NSColor.white.withAlphaComponent(InkAlpha.markerBorder).setStroke()
        capsule.lineWidth = 1
        capsule.stroke()
        text.draw(in: NSRect(x: rect.minX + padding, y: rect.minY + padding, width: textSize.width, height: textSize.height))
    }

    /// 记号里写的那段字(尺寸与摆小窗都要用它,与 `drawMarker` 同一泉源)。
    /// 详情的口径走 `displayText`(应用级「应用「名」」、窗口级「窗口「标题」」,ADR-0050);
    /// 标签与应用名先截 24 字再进 displayText 包引号,引号收尾不丢、胶囊也不至于过宽
    static func markerText(for marker: PointingMarker) -> NSAttributedString {
        let numberFont = NSFont.systemFont(ofSize: DesignTokens.Typography.leadSize, weight: .medium)
        let detailFont = NSFont.systemFont(ofSize: DesignTokens.Typography.captionSize)
        let text = NSMutableAttributedString(
            string: "\(marker.ordinal)",
            attributes: [.font: numberFont, .foregroundColor: NSColor.white])
        if let target = marker.target {
            let name = AXSnapshot.Element.displayText(
                role: target.role,
                label: String(target.label.prefix(24)),
                appName: String(target.appName.prefix(24)))
            let detail = " \(name)"
            text.append(NSAttributedString(string: detail, attributes: [
                .font: detailFont,
                .foregroundColor: NSColor.white.withAlphaComponent(InkAlpha.markerLabel),
            ]))
        }
        return text
    }

    // MARK: - 胶囊几何(测试与记号 x 小窗的摆位直接打这些)

    /// 记号胶囊的矩形(输入 anchor 所在的坐标空间,y 向上):序号与详情的宽高加内边距,
    /// 放在代表点的右下方一点,不盖住指的东西。`drawMarker` 与记号 x 小窗(`PointingMarkerClose.swift`)共用
    static func capsuleRect(for marker: PointingMarker, at anchor: NSPoint) -> NSRect {
        capsuleRect(of: markerText(for: marker).size(), at: anchor)
    }

    /// 同上,字号的宽高由调用方带(画字与小窗摆位各自量一次)
    static func capsuleRect(of textSize: NSSize, at anchor: NSPoint) -> NSRect {
        let padding = DesignTokens.Spacing.xs
        let size = NSSize(width: textSize.width + padding * 2, height: textSize.height + padding * 2)
        return NSRect(
            x: anchor.x + DesignTokens.Spacing.sm,
            y: anchor.y - DesignTokens.Spacing.sm - size.height,
            width: size.width,
            height: size.height)
    }

    // MARK: - 指针

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        // 这个视图只装这一块 tracking area,装过一次就不再装
        if trackingAreas.isEmpty {
            // .activeAlways:窗口不成 key 也要收 cursorUpdate,不能靠 cursorRect;
            // .mouseMoved:选择器悬停(ADR-0050)靠它跟着指针走
            addTrackingArea(NSTrackingArea(
                rect: .zero,
                options: [.activeAlways, .inVisibleRect, .cursorUpdate, .mouseMoved],
                owner: self))
        }
    }

    override func cursorUpdate(with event: NSEvent) {
        guard let tool = loadedTool?() else {
            NSCursor.arrow.set()
            return
        }
        cursor(for: tool).set()
    }

    /// 图钉用自绘指针(SF Symbol「pin」,热点在针尖),做不出来退回十字;选择器手型(跟 Loupe 的
    /// 「点一下选中」一个意思);圈选与截图(拖框)十字
    private func cursor(for tool: PointingTool) -> NSCursor {
        switch tool {
        case .pin: Self.pinCursor ?? .crosshair
        case .selector: .pointingHand
        case .lasso, .screenshot, .arrow: .crosshair
        }
    }

    private static let pinCursor: NSCursor? = makePinCursor()

    /// 图钉指针:「pin」白画、垫黑影——画在任意桌面内容上,亮暗底都要看得见。
    /// 热点落在符号的左下角(SF Symbol 的 pin 是斜置的图钉,针尖在那头);凭符号形状估的,
    /// 真机看着不对就调这个点
    private static func makePinCursor() -> NSCursor? {
        guard let symbol = NSImage(systemSymbolName: "pin", accessibilityDescription: "图钉")?
            .withSymbolConfiguration(.init(pointSize: DesignTokens.Typography.iconLgSize, weight: .medium))
        else { return nil }
        let image = NSImage(size: symbol.size)
        image.lockFocus()
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.6) // 影子的浓度不在令牌里,指针要可见
        shadow.shadowOffset = NSSize(width: 0, height: -1)
        shadow.shadowBlurRadius = 1
        shadow.set()
        tinted(symbol, .white)
            .draw(at: .zero, from: .zero, operation: .sourceOver, fraction: 1)
        image.unlockFocus()
        return NSCursor(image: image, hotSpot: NSPoint(x: 2, y: 2))
    }

    /// SF Symbol 是模板图,NSCursor 直接画会回到黑色:经 NSImageView 的 contentTintColor 染成白的
    private static func tinted(_ image: NSImage, _ color: NSColor) -> NSImage {
        let view = NSImageView(frame: NSRect(origin: .zero, size: image.size))
        view.image = image
        view.contentTintColor = color
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return image }
        view.cacheDisplay(in: view.bounds, to: rep)
        let out = NSImage(size: image.size)
        out.addRepresentation(rep)
        return out
    }

    // MARK: - 首击

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}
