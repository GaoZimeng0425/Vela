import CoreGraphics
import Foundation
import ScreenContext
import Session

/// 一处解析出来的指向(ADR-0057 决定 2:框选一个手势钉多处,这里是其中一处):
/// 元素(nil = 没认出)与这一处的记号锚点(元素框右下角;点选 = 那一点,没认出的兜底 = 框中心)
struct ResolvedTarget: Equatable, Sendable {
    var element: PointedElement?
    var anchor: CGPoint
}

/// 一个手势查出来的结果:认出的指向(一数组——框选多处、其余一处)与取到的范围与图;
/// 截图与圈选带取到的范围与那张图(ADR-0049 第三轮真机反馈)
struct ResolvedPointing: Equatable, Sendable {
    var targets: [ResolvedTarget]
    /// 截图、圈选:取到的屏幕范围(屏幕点;nil = 范围没定下来)
    var region: CGRect?
    /// 截图、圈选:截出的区域图(nil = 没截到)
    var imageJPEG: Data?

    init(targets: [ResolvedTarget], region: CGRect? = nil, imageJPEG: Data? = nil) {
        self.targets = targets
        self.region = region
        self.imageJPEG = imageJPEG
    }

    /// 点选路径(恰好一处)的便利构造:与旧的单 target 形状同形
    init(target: PointedElement?, point: CGPoint, region: CGRect? = nil, imageJPEG: Data? = nil) {
        self.init(targets: [ResolvedTarget(element: target, anchor: point)], region: region, imageJPEG: imageJPEG)
    }
}

/// 一批待发的指向(ADR-0019 P2)的调度,`PointingCollecting` 的实现:谁要收指向谁开批——
/// 开批时浮不浮 chrome 看选项(覆盖窗恒建)、工具键启不启用跟着走;手势做完一个查一个(各带预算、在后台线程),
/// 认出的在屏上留记号(带归属),落定一处报一次(`onPointed`);交出时按归属整批给出。
/// 同一时刻至多一个装填态,后开的批接手它;每批的记号、笔迹、钉住的元素各归各的批,
/// 交出去了钉的归属移交组装层,没交出去(作废、没听到内容)当场放掉
@MainActor
final class PointingController: PointingCollecting {
    /// 怎么把手势变成指点、钉住的元素归谁放(组装根给:去 `AXSnapshotter` 里查,放掉走 `PointingPins`)
    struct Resolver {
        /// 开批:登记这批的代号(查找落表时认它;generation 传的就是 owner)
        var begin: @MainActor (UInt64) -> Void
        /// 放掉这一批钉住的(作废、没随话交出去时);代号一并作废
        var drop: @MainActor (UInt64) -> Void
        /// 查元素并钉住。同步 AX IPC 由它自己挪到后台线程;各带预算
        var resolve: @Sendable (PointingGesture, UInt64) async -> ResolvedPointing
    }

    /// 一批的状态:攒下的指点与在途的查找。收走(`finish`)后还留着——`settle` 交出截图、移交钉的归属要用
    private struct Batch {
        var collecting = true
        /// 已登记过代号(这一批的第一处指点之前登记;没指过的批不占号)
        var ownsPins = false
        var inputs: [(order: Int, input: PointingInput)] = []
        /// 在途的查找,带它的序号:「已选」行的 x 撤在途的那一笔时认得出
        var pending: [(order: Int, task: Task<Void, Never>)] = []
        /// 被撤掉的序号(工具栏「已选」行、指向块的 x):在途的查找落定后不再收
        var removed: Set<Int> = []
    }

    private let surface: any PointingSurfacing
    private let keys: any PointingKeySourcing
    private let resolver: Resolver
    /// 指点截的区域图放哪(ADR-0019 P3;nil = 没接,截图只进消息):话交出去才交给它,下一次屏幕观察带上
    private let screenshots: PointingScreenshots?
    /// 各批的状态(按 owner 分桶;收走或作废并 settle 后摘走)
    private var batches: [UInt64: Batch] = [:]
    /// 装填态归哪一批(nil = 没装填);同一时刻至多一个,后开的批接手
    private var target: UInt64?
    private var loader = PointingLoader()
    private var ordinal = 0

    init(surface: any PointingSurfacing, keys: any PointingKeySourcing, resolver: Resolver, screenshots: PointingScreenshots? = nil) {
        self.surface = surface
        self.keys = keys
        self.resolver = resolver
        self.screenshots = screenshots
        surface.onGestureBegan = { [weak self] in self?.gestureBegan() }
        surface.onGesture = { [weak self] in self?.gestureDone($0) }
        surface.onToolbarTap = { [weak self] in self?.toolbarTapped($0) }
        surface.onCapsuleClose = { [weak self] in self?.onCapsuleClose?() } // 对话窗口那路转回去关胶囊、收窗
        // 记号右上角的 x(ADR-0049 第三轮真机反馈):撤成后报给订阅方(对话窗口把对应的指向块去掉,两路都有)
        surface.onMarkerRemove = { [weak self] owner, ordinal in
            guard let self, self.remove(ordinal, owner: owner) else { return }
            self.onPointedRemoved?(owner, ordinal)
        }
        keys.onDown = { [weak self] in self?.keyDown($0) }
        keys.onUp = { [weak self] in self?.keyUp($0) }
    }

    /// 还开着的批(没 finish / cancel 的);收尾判断「是不是最后一批」用
    private var openOwners: Set<UInt64> {
        Set(batches.filter { $0.value.collecting }.keys)
    }

    // MARK: - PointingCollecting

    func begin(_ options: PointingBatchOptions) async {
        beginNow(options)
    }

    /// 同步的开批(ADR-0049):`begin` 的身子本就没有挂起点,照 `cancelNow` / `handOverNow` 的先例抽出来,
    /// 对话窗口的入口同步用——开批完才装填,连点两件工具时后点的同步调用必然后到、覆盖先点的
    func beginNow(_ options: PointingBatchOptions) {
        target = options.owner
        loader.reset() // 接手装填态:上一批(或接走过装填的那批)装着的工具不带过来
        onArmedChanged?(options.owner, nil) // 装填态跟着换主:对话框那路靠它把按钮退回未装填
        if batches[options.owner]?.collecting == true {
            // 同一批还开着(对话窗口换工具、装填态被按住说话接走后的夺回):批账到这为止——
            // 攒下的指向、钉的归属标记、在途的查找、屏上属于它的记号都不动;
            // 也不调 surface.begin(真覆盖窗的 begin 会清屏上全部记号,会把这一批的抹掉)。
            // 工具栏跟着装填态切到这一批的锚旁
            surface.retakeArm(options)
        } else {
            batches[options.owner] = Batch()
            screenshots?.clear() // 上一批的图没人取(没引发观察):清掉,不带进这一批
            surface.begin(options)
        }
        keys.setActive(options.enablesToolKeys)
    }

    /// 装填态正归这一批(target 就是它;卸了装填但批还开着也算):对话窗口换工具据此走「直接换装」,
    /// 不再 begin(ADR-0049)
    func holdsArming(_ owner: UInt64) -> Bool {
        target == owner
    }

    func finish(owner: UInt64) async -> [PointingInput] {
        guard var batch = batches[owner], batch.collecting else { return [] }
        if target == owner {
            // 卸装填仅当装填态正归这一批;工具栏与工具键跟着收(装填态已归别的批时不碰)
            target = nil
            loader.reset()
            surface.cancelGesture() // 先作废在飞的那一笔,再卸装填
            surface.setLoaded(nil)
            surface.endToolbar()
            keys.setActive(false)
            onArmedChanged?(nil, nil) // 装填态跟着这一批收走
        }
        // 在途的查找各带预算;等它们落定,这一批的指点才齐(收集还开着,落定的照收;撤掉的序号不收)
        let waiting = batch.pending
        batch.pending = []
        batches[owner] = batch
        for entry in waiting { await entry.task.value }
        batch = batches[owner] ?? batch // 等待期间落定的查找已记进账,重取一遍
        batch.collecting = false
        batches[owner] = batch
        let inputs = batch.inputs.sorted { $0.order < $1.order }.map(\.input)
        surface.end(owner: owner) // 只清这一批的记号与笔迹
        if openOwners.isEmpty { surface.endAll() }
        return inputs
    }

    func cancel(owner: UInt64) async {
        cancelNow(owner: owner)
    }

    /// 同步的作废(ADR-0049):`cancel` 没有真正的挂起点,抽出来给同步的发送链用
    /// (领了号没有指向块就发送时,批不留到重启)
    func cancelNow(owner: UInt64) {
        guard var batch = batches[owner], batch.collecting else { return }
        if target == owner {
            target = nil
            loader.reset()
            surface.cancelGesture() // 先作废在飞的那一笔,再卸装填
            surface.setLoaded(nil)
            surface.endToolbar()
            keys.setActive(false)
            onArmedChanged?(nil, nil) // 装填态跟着这一批作废
        }
        batch.collecting = false
        batch.pending = [] // 在途的查找结果到了也不再收(账已摘走)
        batches[owner] = nil // 作废是终态:之后的 settle 不再动它
        resolver.drop(owner) // 钉住的按归属当场放(没钉过是无害的空放),代号一并作废
        surface.end(owner: owner) // 只清这一批的记号与笔迹
        if openOwners.isEmpty { surface.endAll() }
    }

    func settle(owner: UInt64, handedOver: Bool) async {
        // 语音那路的截图槽在这里落定(打字那路 handOverNow 交出,不再往单格槽放——ADR-0049 第三轮真机反馈):
        // 图必须是手势那一刻的屏幕,交出去等这一批跟着话交出去
        let jpeg = settleNow(owner: owner, handedOver: handedOver)
        if handedOver, let jpeg { screenshots?.publish(jpeg) }
    }

    /// 同步的交出收尾(ADR-0049):对话窗口发送时调。做 `finish` 里「装填归这一批就卸」的那一段
    /// (target 清、loader.reset、作废在飞的那一笔、卸装填、停工具键),再 `settleNow(handedOver: true)`
    /// (截图槽落定、钉移交),最后清这一批的记号、没有别的批开着就整体收。
    /// 发送**不等**在飞的那一笔查找(语音那路会等):发送那一刻正在认的元素不随这条消息走
    /// (记进 ADR-0049 的「没做的」);它的结果到了也不再收(账已随批摘走)
    func handOverNow(owner: UInt64) {
        guard batches[owner] != nil else { return } // cancel 过的、没开过的:无事
        if target == owner {
            target = nil
            loader.reset()
            surface.cancelGesture() // 先作废在飞的那一笔,再卸装填
            surface.setLoaded(nil)
            surface.endToolbar() // 装填态跟着这一批交出:浮条收起(不收的话挂着已交出批的「已选」残行,按钮全是死的)
            keys.setActive(false) // 只在装填态归这一批时才走到(录音那路的工具键归录音批,上面守卫挡着)
            onArmedChanged?(nil, nil) // 装填态跟着这一批交出
        }
        settleNow(owner: owner, handedOver: true)
        surface.end(owner: owner) // 只清这一批的记号与笔迹
        if openOwners.isEmpty { surface.endAll() }
    }

    /// 同步的交出口(ADR-0049):打字那路的发送链是同步的,「hold → 交出 → 事件进 hub」的次序不能靠 Task 的调度顺序,
    /// 交出(钉的归属移交或放掉)在这里一步做完;语音那路的 `settle` 也走它。
    /// 返回这一批最后截的那张图(语音那路据此放进单格槽;打字那路图已随消息当附件,不再用单格槽——ADR-0049 第三轮)
    @discardableResult
    func settleNow(owner: UInt64, handedOver: Bool) -> Data? {
        guard let batch = batches.removeValue(forKey: owner) else { return nil } // cancel 过的、没开过的:不动
        guard handedOver else {
            resolver.drop(owner) // 没交出去:当场放掉,不留到下一批
            return nil
        }
        // 截的区域图交给语音那路的传感器(ADR-0019 P3):图必须是手势那一刻的屏幕,所以取图在手势那步做,
        // 交出去等这一批跟着话交出去。观察只带得下一张,交最后截的一张,其余的坐标都在「用户指了」里。
        // 打字那路不再走这里(图随消息当附件发出);publish 由语音那路的调用方做
        let jpeg = batch.inputs.sorted(by: { $0.order < $1.order }).compactMap(\.input.imageJPEG).last
        // 移交要账里真有指向:指了又被浮条的 x 撤光的批账空(ownsPins 还挂着),正文里没有「用户指了」,
        // 没人会按 ref 认领这些钉——只看 ownsPins 的话钉与批号没人放,活到重启(评审第三轮)。账空按退号走,
        // 与 `handOverNow` / `cancelNow` 的空账语义对齐
        if batch.ownsPins, !batch.inputs.isEmpty {
            // 有指点的批:钉住的元素归组装层管,按批移交,放不放由 PointingPins 按归属定,这里不碰
            // (代号还活到 PointingPins 放它,在途没有——finish 已等完)
        } else {
            resolver.drop(owner) // 没指过、只截了图、或指了又全部撤光:这一批不再需要钉,当场退号
        }
        return jpeg
    }

    /// 打字那路的退回口(ADR-0049 第三轮评审):这一批里有图却没存成附件时(存盘失败、或发送时后台
    /// 存盘还没落定),正文照旧写「随下一次屏幕观察给出」,那张图得真的在单格槽里——最后没存成的一张
    /// 由 `AppEnvironment.sendPointing` 算好交进来;全存成了附件就不调它(图已随消息当附件)
    func publishScreenshot(_ jpeg: Data) {
        screenshots?.publish(jpeg)
    }

    // MARK: - Esc

    /// Esc:装填着就先卸下、不打断这一句(ADR-0019「手势完成或 Esc → 卸下」;停是再按一次的事)。
    /// 没装填返回 false,调用方照旧当成停
    @discardableResult
    func unloadIfLoaded() -> Bool {
        guard target != nil, loader.loaded != nil else { return false }
        loader.unloadAll()
        surface.cancelGesture() // 先作废在飞的那一笔,再卸装填
        apply()
        return true
    }

    // MARK: - 装填的三路(工具栏、工具键、对话窗口的入口)

    /// 装填一件工具(ADR-0049):对话窗口那路的入口。装填、换工具、卸下由装填状态机决定,与工具栏点按同一路;
    /// 开批(`begin`)之后才有效。装填做完手势不自动卸(2026-12-29 用户定,可以连续使用),`onArmedChanged` 跟着报
    func arm(_ tool: PointingTool) {
        guard target != nil else { return }
        loader.toolbarTapped(tool)
        apply()
    }

    private func toolbarTapped(_ tool: PointingTool) {
        guard target != nil else { return }
        loader.toolbarTapped(tool)
        apply()
    }

    private func keyDown(_ tool: PointingTool) {
        guard target != nil else { return }
        loader.keyDown(tool)
        apply()
    }

    private func keyUp(_ tool: PointingTool) {
        guard target != nil else { return }
        loader.keyUp(tool)
        apply()
    }

    private func apply() {
        surface.setLoaded(loader.loaded?.tool)
        onArmedChanged?(target, loader.loaded?.tool)
    }

    // MARK: - 手势

    private func gestureBegan() {
        // 没装填却按下了(到不了这里;真到了就作废它,别留一个没人收的手势)
        guard target != nil, loader.gestureBegan() else {
            surface.cancelGesture()
            return
        }
    }

    private func gestureDone(_ gesture: PointingGesture) {
        // 手势归装填态的那一批:做完记账、发查找都是它的
        guard let owner = target, var batch = batches[owner], loader.gesturing else { return }
        loader.gestureEnded(with: gesture.tool)
        apply()
        guard batch.collecting else { batches[owner] = batch; return }
        // 框选(ADR-0057 决定 2):在途时不发号也不放占位记号(收齐才知道有几处),
        // 序号在落定时按排序连号;在途的账记 0(真序号从 1 起,撞不上)
        let order: Int
        if case .selectBox = gesture {
            order = 0
        } else {
            ordinal += 1
            order = ordinal
            surface.show(marker: PointingMarker(owner: owner, ordinal: order, gesture: gesture, target: nil))
        }
        let resolver = self.resolver
        if !batch.ownsPins, gesture.tool.pinsElement {
            batch.ownsPins = true
            resolver.begin(owner) // 第一处要查元素的指点之前才登记代号(原来 prepare 的时机):
            // 只有选择器(和旧图钉)查元素;圈选(只取图)、截图、没指过的批都不占号——代号只有查找落表守卫用
        }
        batch.pending.append((order, Task {
            let resolved = await resolver.resolve(gesture, owner) // generation 传的就是这批的 owner
            self.settled(owner, order, gesture, resolved)
        }))
        batches[owner] = batch
    }

    private func settled(_ owner: UInt64, _ order: Int, _ gesture: PointingGesture, _ resolved: ResolvedPointing) {
        // 作废的批(账已摘走)、已经收走的批(收集关了):结果到了也不收,记号也不放,也不报;
        // 被撤掉的序号(查找在途时那一处被 x 掉了):同样不收
        guard batches[owner]?.collecting == true, order == 0 || !(batches[owner]?.removed.contains(order) ?? true)
        else { return }
        // 一手势 = 一到多处(ADR-0057 框选):每处一条「用户指了」输入与一根记号,序号连号
        // (点选路径第一处沿用 gestureDone 发的号,占位记号同号换掉;框选在途没发号,从新号起)。
        // 每处先换记号、写账再报——onPointed 的回调里可能撤这一处(指向块的 x),账先在它才撤得掉
        for (index, resolvedTarget) in resolved.targets.enumerated() {
            let ordinal: Int
            if index == 0, order > 0 {
                ordinal = order
            } else {
                ordinal = self.nextOrdinal()
            }
            let input = PointingInput(tool: gesture.tool, point: resolvedTarget.anchor, target: resolvedTarget.element,
                                      region: resolved.region, imageJPEG: resolved.imageJPEG)
            surface.show(marker: PointingMarker(owner: owner, ordinal: ordinal, gesture: gesture,
                                                target: resolvedTarget.element, anchor: resolvedTarget.anchor))
            guard var batch = batches[owner], batch.collecting else { return } // 报上一处时批没了:不再收
            batch.inputs.append((ordinal, input))
            batches[owner] = batch
            onPointed?(owner, ordinal, input)
        }
    }

    /// 发下一个序号(框选的多处在结算时连号;调用点都在主线程)
    private func nextOrdinal() -> Int {
        ordinal += 1
        return ordinal
    }

    // MARK: - 胶囊与撤一处

    /// 点了胶囊的关闭钮(只有对话窗口那路的胶囊有;组装方接到 `ChatWindowController.closePointingCapsule`)
    var onCapsuleClose: (@MainActor () -> Void)?

    /// 对话窗口那路把胶囊收掉(ADR-0049 第二轮真机反馈:关胶囊、或窗口被别的方式叫回来):
    /// 卸装填、收胶囊;批与指向块、屏上的记号都留着(跟着批走,发送或作废才清)。
    /// 再点「指点」进到同一批(begin 同号幂等)。按住说话那路不用它(批收走时自然收胶囊)
    func endArming() {
        guard target != nil else { return } // 没开批、或已卸:无事
        target = nil
        loader.reset()
        surface.cancelGesture() // 先作废在飞的那一笔,再卸装填
        surface.setLoaded(nil)
        surface.endToolbar()
        onArmedChanged?(nil, nil)
    }

    /// 撤掉这一批里的一处(输入卡片指向块的 x):从账里去掉、清它的记号与笔迹。
    /// 钉不单独解(到这件事做完一起放,ADR-0049 的口径);在途的那一笔也认(撤了之后落定不收)。撤成了返回 true
    @discardableResult
    func remove(_ ordinal: Int, owner: UInt64) -> Bool {
        guard var batch = batches[owner], batch.collecting else { return false }
        let inAccount = batch.inputs.contains(where: { $0.order == ordinal })
        guard inAccount || batch.pending.contains(where: { $0.order == ordinal }) else { return false }
        batch.inputs.removeAll { $0.order == ordinal }
        batch.removed.insert(ordinal) // 在途的那一笔落定后也不再收
        batches[owner] = batch
        surface.remove(ordinal)
        return true
    }

    // MARK: - 落定上报

    /// 每一处指向的查找落定后报一次,带序号(屏上记号的那个数;对话窗口那路订阅它,把认出的元素即时挂进正在组织的输入);
    /// 按住说话那路不订阅,继续用 `finish(owner:)` 的返回值
    var onPointed: (@MainActor (_ owner: UInt64, _ order: Int, _ input: PointingInput) -> Void)?

    /// 屏上记号的 x 点了、这一处撤成之后报(ADR-0049 第三轮真机反馈):对话窗口那路订阅它,
    /// 把对应的指向块从草稿里去掉(按住说话那路没有指向块,不订阅);序号就是屏上记号的那个数
    var onPointedRemoved: (@MainActor (_ owner: UInt64, _ order: Int) -> Void)?

    /// 装填态变化:装填归哪一批、装填着什么工具(nil = 没装填)。对话窗口那路拿它在草稿上记装填的批与工具;
    /// 按住说话那路的工具键装填也会触发,所以要带 owner(ADR-0049)
    var onArmedChanged: (@MainActor (_ owner: UInt64?, _ tool: PointingTool?) -> Void)?
}

extension PointingController.Resolver {
    /// 组装根用:查元素走 `AXSnapshotter`(同步 AX IPC,挪到后台线程跑);截图走取图路(`captureRegion`,
    /// look 同一条截图路:排除自家窗口的整幅里裁出范围);放掉某一批钉住的走 `drop`
    static func live(snapshotter: AXSnapshotter, drop: @escaping @MainActor (UInt64) -> Void,
                     captureRegion: @escaping @Sendable (_ rect: CGRect) async -> Data?) -> PointingController.Resolver {
        .init(
            begin: { snapshotter.beginPointingBatch($0) },
            drop: drop,
            resolve: { gesture, generation in
                switch gesture {
                case .screenshot, .screenshotWindow:
                    // 截图不查元素:点窗口的范围用窗口清单(CG 窗口坐标与手势同系),点不到窗口回整屏
                    return await PointingResolving.resolveScreenshot(
                        gesture,
                        windowBounds: { LivePointHitTest.topmostForeignWindowBounds(at: $0) },
                        displayFrame: { DisplayFrames.frame(containing: $0) },
                        capture: captureRegion)
                case .lasso(let loop):
                    // 圈选只取图、不认元素(2026-12-29 用户定):外接矩形走截图同一条取图路
                    return await PointingResolving.resolveLassoCrop(loop, capture: captureRegion)
                case .pin, .select, .selectBox:
                    // 只有选择器(和旧图钉)查元素(同步 AX IPC 由它自己挪到后台线程)
                    return await Task.detached { PointingResolving.resolve(gesture, generation: generation, with: snapshotter) }.value
                }
            })
    }
}

/// 手势 → 元素与图(ADR-0019 第 1、4 条):选择器按「点 + 层级」钉(ADR-0050),拖框一次钉多处(ADR-0057),
/// 没认出按坐标兜底;旧图钉查那一点,落点就是它;圈选只取图(ADR-0049 第三轮真机反馈,元素交给选择器),截图取图不查元素
enum PointingResolving {
    static func resolve(_ gesture: PointingGesture, generation: UInt64, with snapshotter: AXSnapshotter) -> ResolvedPointing {
        switch gesture {
        case .pin(let point):
            return ResolvedPointing(target: snapshotter.resolvePoint(point, generation: generation), point: point)
        case .select(let point, let level):
            guard let level else { return ResolvedPointing(target: nil, point: point) } // 悬停没读到链:按没认出兜底
            let target = snapshotter.pinChainLevel(at: point, level: level, generation: generation)
            return ResolvedPointing(target: target, point: point)
        case .selectBox(let box):
            // 框选多选(ADR-0057 决定 2):树遍历收框内元素逐个钉,按阅读顺序连号
            let found = snapshotter.pinElements(in: box, generation: generation)
            guard !found.isEmpty else {
                // 一个都没收到:一条没认出的输入,落点框中心(渲染沿用「没认出元素」行)
                return ResolvedPointing(targets: [ResolvedTarget(element: nil,
                                                                 anchor: CGPoint(x: box.midX, y: box.midY))])
            }
            return ResolvedPointing(targets: found.map { ResolvedTarget(element: $0.element, anchor: $0.anchor) })
        case .lasso, .screenshot, .screenshotWindow:
            return ResolvedPointing(target: nil, point: gesture.anchor) // 圈选走 `resolveLassoCrop`、截图走 `resolveScreenshot`;这里到不了
        }
    }

    /// 圈选 → 取图(ADR-0049 第三轮真机反馈):环外接矩形(太小的撑到 64×64 点)走截图同一条取图路,
    /// 环的重心是落点;不查元素。截不出图如实返回(只有范围与坐标),不报错
    static func resolveLassoCrop(
        _ loop: [CGPoint],
        capture: @Sendable (_ rect: CGRect) async -> Data?
    ) async -> ResolvedPointing {
        let point = LassoSampling.centroid(of: loop) ?? .zero
        guard let rect = LassoSampling.cropRect(of: loop) else {
            return ResolvedPointing(target: nil, point: point) // 空笔画:只有重心
        }
        guard let jpeg = await capture(rect) else {
            return ResolvedPointing(target: nil, point: point, region: rect) // 范围定下了、图没截出来
        }
        return ResolvedPointing(target: nil, point: point, region: rect, imageJPEG: jpeg)
    }

    /// 截图手势 → 取图(ADR-0019 决策 4,= 用户主动的 look):拖矩形取那一块;单击取点下窗口的整窗,
    /// 点不到窗口取整屏。范围定不下来或截不出来都如实返回(消息里写「截图没截到」),不钉元素、不查 ref
    static func resolveScreenshot(
        _ gesture: PointingGesture,
        windowBounds: @Sendable (_ point: CGPoint) -> CGRect?,
        displayFrame: @Sendable (_ point: CGPoint) -> CGRect?,
        capture: @Sendable (_ rect: CGRect) async -> Data?
    ) async -> ResolvedPointing {
        let point: CGPoint
        let rect: CGRect?
        switch gesture {
        case .screenshot(let dragged):
            point = CGPoint(x: dragged.maxX, y: dragged.maxY)
            rect = dragged
        case .screenshotWindow(let tapped):
            point = tapped
            rect = windowBounds(tapped) ?? displayFrame(tapped)
        case .pin, .select, .selectBox, .lasso:
            return ResolvedPointing(target: nil, point: gesture.anchor) // 只有截图手势会到这里
        }
        guard let rect else { return ResolvedPointing(target: nil, point: point) }
        guard let jpeg = await capture(rect) else {
            return ResolvedPointing(target: nil, point: point, region: rect) // 范围定下了、图没截出来
        }
        return ResolvedPointing(target: nil, point: point, region: rect, imageJPEG: jpeg)
    }
}
