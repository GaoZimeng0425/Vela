import Testing
@testable import Session

/// 装填(ADR-0019 第 2、3 条):没装填时鼠标全穿透;工具栏按钮粘住、工具键按住期间;
/// 手势做完、Esc、会话结束时各自怎么卸。纯状态,不碰窗口
@Suite("PointingLoader", .timeLimit(.minutes(1)))
struct PointingLoaderTests {
    @Test("一开始没装填")
    func startsUnloaded() {
        #expect(PointingLoader().loaded == nil)
    }

    @Test("工具栏:点一下装填,再点同一个卸下,点另一个换过去")
    func toolbarIsSticky() {
        var loader = PointingLoader()
        loader.toolbarTapped(.pin)
        #expect(loader.loaded == PointingLoader.Loaded(tool: .pin, source: .toolbar))
        loader.toolbarTapped(.lasso)
        #expect(loader.loaded == PointingLoader.Loaded(tool: .lasso, source: .toolbar))
        loader.toolbarTapped(.lasso)
        #expect(loader.loaded == nil)
    }

    @Test("工具键:按下装填、松手卸下;按着的优先于工具栏点的,后按的优先")
    func keyHeld() {
        var loader = PointingLoader()
        loader.toolbarTapped(.pin)
        loader.keyDown(.lasso)
        #expect(loader.loaded == PointingLoader.Loaded(tool: .lasso, source: .key))
        loader.keyUp(.lasso)
        #expect(loader.loaded == PointingLoader.Loaded(tool: .pin, source: .toolbar))
        loader.keyUp(.pin)  // 没按着的键松开:什么都不变
        #expect(loader.loaded == PointingLoader.Loaded(tool: .pin, source: .toolbar))
        loader.keyDown(.pin)
        loader.keyDown(.lasso)
        #expect(loader.loaded == PointingLoader.Loaded(tool: .lasso, source: .key))
        loader.keyUp(.lasso)
        #expect(loader.loaded == PointingLoader.Loaded(tool: .pin, source: .key))
    }

    @Test("手势只有装填着才开得起来;做手势的时候点工具栏不换工具")
    func gestureNeedsTool() {
        var loader = PointingLoader()
        let unloaded = loader.gestureBegan()
        #expect(!unloaded)
        loader.toolbarTapped(.pin)
        let loaded = loader.gestureBegan()
        #expect(loaded)
        loader.toolbarTapped(.lasso)
        #expect(loader.loaded == PointingLoader.Loaded(tool: .pin, source: .toolbar))
    }

    @Test("图钉做完还装填着(可以连点):工具栏点的、按住工具键的都是")
    func pinStaysLoaded() {
        var loader = PointingLoader()
        loader.toolbarTapped(.pin)
        let fromToolbar = loader.gestureBegan()
        #expect(fromToolbar)
        loader.gestureEnded(with: .pin)
        #expect(loader.loaded == PointingLoader.Loaded(tool: .pin, source: .toolbar) && !loader.gesturing)
        loader.keyDown(.pin)
        let fromKey = loader.gestureBegan()
        #expect(fromKey)
        loader.gestureEnded(with: .pin)
        #expect(loader.loaded == PointingLoader.Loaded(tool: .pin, source: .key))
    }

    @Test("圈选画完就卸:按着的工具键也算卸了(键还按着,之后松开无事发生);只卸圈选,同时按着的图钉还在")
    func lassoUnloadsWhenDone() {
        var loader = PointingLoader()
        loader.keyDown(.lasso)
        let byKey = loader.gestureBegan()
        #expect(byKey)
        loader.gestureEnded(with: .lasso)
        #expect(loader.loaded == nil)
        loader.keyUp(.lasso)
        #expect(loader.loaded == nil)

        loader.toolbarTapped(.lasso)
        let byToolbar = loader.gestureBegan()
        #expect(byToolbar)
        loader.gestureEnded(with: .lasso)
        #expect(loader.loaded == nil && loader.sticky == nil)

        loader.keyDown(.pin)
        loader.keyDown(.lasso)
        let besidePin = loader.gestureBegan()
        #expect(besidePin)
        loader.gestureEnded(with: .lasso)
        #expect(loader.loaded == PointingLoader.Loaded(tool: .pin, source: .key))
    }

    @Test("截图截完就卸(与圈选同口径):按着的键也算卸了;只卸截图,同时按着的图钉还在")
    func screenshotUnloadsWhenDone() {
        var loader = PointingLoader()
        loader.keyDown(.screenshot)
        let byKey = loader.gestureBegan()
        #expect(byKey)
        loader.gestureEnded(with: .screenshot)
        #expect(loader.loaded == nil)
        loader.keyUp(.screenshot)
        #expect(loader.loaded == nil)

        loader.toolbarTapped(.screenshot)
        let byToolbar = loader.gestureBegan()
        #expect(byToolbar)
        loader.gestureEnded(with: .screenshot)
        #expect(loader.loaded == nil && loader.sticky == nil)

        loader.keyDown(.pin)
        loader.keyDown(.screenshot)
        let besidePin = loader.gestureBegan()
        #expect(besidePin)
        loader.gestureEnded(with: .screenshot)
        #expect(loader.loaded == PointingLoader.Loaded(tool: .pin, source: .key))
    }

    @Test("Esc 全部卸下;会话结束归零——工具键还按着也不带到下一场,下一场松开它不吞")
    func escapeAndReset() {
        var loader = PointingLoader()
        loader.toolbarTapped(.pin)
        loader.keyDown(.lasso)
        let beforeEscape = loader.gestureBegan()
        #expect(beforeEscape)
        loader.unloadAll()
        #expect(loader.loaded == nil && loader.held.isEmpty && loader.sticky == nil && !loader.gesturing)
        // Esc 之后那个键其实还按着:松开无事发生,再按才重新装填
        loader.keyUp(.lasso)
        #expect(loader.loaded == nil)
        loader.keyDown(.lasso)
        #expect(loader.loaded == PointingLoader.Loaded(tool: .lasso, source: .key))

        let beforeReset = loader.gestureBegan()
        #expect(beforeReset)
        loader.reset()
        #expect(loader == PointingLoader())
        loader.keyUp(.lasso)  // 上一场按下的键这一场才松开
        loader.keyDown(.pin)
        #expect(loader.loaded == PointingLoader.Loaded(tool: .pin, source: .key))
    }

    @Test("没在做手势时取消手势、收尾,都不改变状态")
    func idleTransitionsAreNoOps() {
        var loader = PointingLoader()
        loader.toolbarTapped(.pin)
        let before = loader
        loader.gestureEnded(with: .pin)
        loader.gestureCancelled()
        loader.keyUp(.lasso)
        #expect(loader == before)
    }
}
