import CoreGraphics
import Testing
@testable import ScreenContext

/// 框选收什么(ADR-0057 决定 2):`boxCaught` 纯函数——与框相交且中心在框内才收,
/// 按 (minY, minX) 排(从上到下、从左到右),截前 9 个。链的读取与钉住要真 AX(真机验),
/// 这里的纯函数锁的是「收哪些、什么顺序、收几个」
@Suite("BoxSelection", .timeLimit(.minutes(1)))
struct BoxSelectionTests {
    /// 一个元素(编号只用在本数组内的对账;frame 是屏幕点)
    private func element(_ ref: String, _ frame: CGRect) -> AXSnapshot.Element {
        AXSnapshot.Element(ref: ref, role: "AXButton", label: ref, value: "", frame: frame,
                           focused: false, isTextInput: false)
    }

    private let box = CGRect(x: 0, y: 0, width: 300, height: 200)

    @Test("中心在框内才收:整框被更大元素包住但中心在外的不收;只擦到边、中心在外的不收")
    func centerInsideWins() {
        let inside = element("a", CGRect(x: 10, y: 10, width: 40, height: 20))
        let brushed = element("b", CGRect(x: 290, y: 10, width: 40, height: 20)) // 与框右缘相交、中心在外
        let wrapped = element("c", CGRect(x: -400, y: -100, width: 700, height: 500)) // 包住整框,中心在框外偏左
        let caught = AXSnapshotter.boxCaught([inside, brushed, wrapped], in: box)
        #expect(caught.map(\.ref) == ["a"])
    }

    @Test("排序:从上到下、从左到右(minY, minX);同一行(minY 相等)按 x 排")
    func readingOrder() {
        let rows: [AXSnapshot.Element] = [
            element("r1c2", CGRect(x: 150, y: 10, width: 40, height: 20)),
            element("r1c1", CGRect(x: 20, y: 10, width: 40, height: 20)), // 同一行:minY 相等才轮到 x
            element("r2c1", CGRect(x: 20, y: 60, width: 40, height: 20)),
            element("r2c2", CGRect(x: 150, y: 60, width: 40, height: 20)),
        ]
        let caught = AXSnapshotter.boxCaught(rows, in: box)
        #expect(caught.map(\.ref) == ["r1c1", "r1c2", "r2c1", "r2c2"])
        // minY 不同的按 y 先排(哪怕 x 更靠右)
        let vertical: [AXSnapshot.Element] = [element("left-low", CGRect(x: 5, y: 50, width: 20, height: 10)),
                                              element("right-high", CGRect(x: 200, y: 10, width: 20, height: 10))]
        #expect(AXSnapshotter.boxCaught(vertical, in: box).map(\.ref) == ["right-high", "left-low"])
    }

    @Test("上限 9:收满 9 个为止,多的不进(连点式指向不设限,这是框选新设的)")
    func capsAtNine() {
        let many: [AXSnapshot.Element] = (0..<12).map { element("n\($0)", CGRect(x: 10, y: CGFloat($0) * 15, width: 40, height: 12)) }
        let caught = AXSnapshotter.boxCaught(many, in: box)
        #expect(caught.count == AXSnapshotter.boxSelectionLimit)
        #expect(AXSnapshotter.boxSelectionLimit == 9)
        #expect(caught.map(\.ref) == (0..<9).map { "n\($0)" }) // 按阅读顺序截前 9 个
    }

    @Test("框住空白处:一个都不收(渲染沿用「没认出元素」行)")
    func emptyBoxCatchesNothing() {
        let far = element("far", CGRect(x: 500, y: 500, width: 40, height: 20))
        #expect(AXSnapshotter.boxCaught([far], in: box).isEmpty)
        #expect(AXSnapshotter.boxCaught([], in: box).isEmpty)
    }

    @Test("取链点:先按下点,读不到链再退框左上角;从右下往左上拖时左上角可能落在别的窗口上;按下点就是左上角时只读一次")
    func chainProbePointsPressFirst() {
        // 往右下拖:按下点 = 框的左上角,只读这一个点
        let rightDown = CGRect(x: 100, y: 100, width: 50, height: 30)
        #expect(AXSnapshotter.chainProbePoints(forBox: rightDown, pressedAt: CGPoint(x: 100, y: 100))
            == [CGPoint(x: 100, y: 100)])
        // 从右下往左上拖:框的左上角 (40, 60) 可能落在另一扇窗口上,先读按下点 (100, 100)
        let leftUp = CGRect(x: 40, y: 60, width: 60, height: 40)
        #expect(AXSnapshotter.chainProbePoints(forBox: leftUp, pressedAt: CGPoint(x: 100, y: 100))
            == [CGPoint(x: 100, y: 100), CGPoint(x: 40, y: 60)])
    }
}
