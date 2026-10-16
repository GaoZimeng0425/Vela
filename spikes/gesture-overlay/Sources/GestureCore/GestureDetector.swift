import Foundation

// gDetect 的 Swift 移植(源:research/gesture-code.js L74-254,原版 VoiceOS 渲染层算法)
// 语义:纯光标轨迹识别(零按键);圈在「闭合瞬间」触发,涂鸦按急转密度触发。

public struct GPoint: Equatable, Sendable {
    public var x: Double
    public var y: Double
    public var t: Double  // ms 时间戳

    public init(x: Double, y: Double, t: Double) {
        self.x = x; self.y = y; self.t = t
    }
}

public struct Gesture: Sendable {
    public enum Kind: String, Sendable { case circle, scribble }

    public let kind: Kind
    public let centerX: Double, centerY: Double
    public let minX: Double, minY: Double
    public let width: Double, height: Double
    public let points: [GPoint]

    public init(kind: Kind, centerX: Double, centerY: Double, minX: Double, minY: Double, width: Double, height: Double, points: [GPoint]) {
        self.kind = kind
        self.centerX = centerX; self.centerY = centerY
        self.minX = minX; self.minY = minY
        self.width = width; self.height = height
        self.points = points
    }
}

public struct GestureDetector: Sendable {
    public struct Config: Sendable {
        public var windowMs = 5000.0        // G_WINDOW_MS:滑动窗
        public var decimatePx = 3.0         // G_DECIMATE_PX:抽稀
        public var cooldownMs = 900.0       // G_COOLDOWN_MS:触发后冷却
        public var diagMin = 36.0           // G_DIAG_MIN:最小对角线
        public var minPoints = 12           // G_MIN_POINTS
        public var maxPoints = 1600         // G_MAX_POINTS
        public var closeRad = 5.9           // G_CLOSE_RAD:回扫累计转角阈值(≈338°)
        public var closeTolMin = 26.0       // G_CLOSE_TOL_MIN
        public var closeTolFrac = 0.14      // G_CLOSE_TOL_FRAC
        public var closeTolMax = 110.0      // G_CLOSE_TOL_MAX
        public var lapCap = 2 * Double.pi + 0.5  // G_LAP_CAP:圈数上限
        public var strokeMaxGap = 140.0     // G_STROKE_MAX_GAP:单跳切断
        public var sharpRad = 2.1           // G_SHARP_RAD:急转阈值(≈120°)
        public var sharpMin = 4             // G_SHARP_MIN
        public var ratioMin = 2.2           // G_RATIO_MIN:路径/对角线
        public var scribbleWindowMs = 2200.0  // G_SCRIBBLE_WINDOW_MS
        public var scribblePathMin = 110.0  // G_SCRIBBLE_PATH_MIN
        public var maxDiag = 4096.0         // 屏幕尺寸上限(调用方可覆盖为屏幕实际)

        public init() {}
    }

    public var config: Config
    public private(set) var points: [GPoint] = []
    private var cooldownUntil = 0.0

    public init(config: Config = Config()) {
        self.config = config
    }

    /// 按住鼠标 = 拖拽,不是手势;清缓冲(「dragging must stay CLEAR」)
    public mutating func pointerDown() {
        points.removeAll()
    }

    /// 喂一个光标点;返回命中的手势(命中即清缓冲并进入冷却)
    public mutating func feed(x: Double, y: Double, t: Double) -> Gesture? {
        if t < cooldownUntil {
            points.removeAll()
            return nil
        }
        if let last = points.last, Self.hypot(x - last.x, y - last.y) < config.decimatePx {
            return nil
        }
        points.append(GPoint(x: x, y: y, t: t))
        let cutoff = t - config.windowMs
        while let first = points.first, first.t < cutoff { points.removeFirst() }
        if points.count > config.maxPoints {
            points.removeFirst(points.count - config.maxPoints)
        }
        guard let gesture = detect() else { return nil }
        points.removeAll()
        cooldownUntil = t + config.cooldownMs
        return gesture
    }

    // MARK: - 检测(gDetect 移植)

    private func detect() -> Gesture? {
        let n = points.count
        if n < config.minPoints { return nil }

        // 逐点段方向角(以该点结尾的线段);<1px 线段继承前一角
        var angles = [Double?](repeating: nil, count: n)
        for i in 1..<n {
            let dx = points[i].x - points[i - 1].x
            let dy = points[i].y - points[i - 1].y
            if Self.hypot(dx, dy) < 1 {
                angles[i] = angles[i - 1]
                continue
            }
            angles[i] = atan2(dy, dx)
        }

        // CIRCLE:回扫闭合检测
        if let circle = detectCircle(n: n, angles: angles) { return circle }

        // SCRIBBLE:近期切片的急转密度
        if let scribble = detectScribble(n: n, angles: angles) { return scribble }

        return nil
    }

    private func detectCircle(n: Int, angles: [Double?]) -> Gesture? {
        let last = points[n - 1]
        var acc = 0.0
        var cMinX = last.x, cMinY = last.y, cMaxX = last.x, cMaxY = last.y
        var lapCapIdx = -1

        for i in stride(from: n - 2, through: 0, by: -1) {
            let prevAngle = angles[i] ?? angles[i + 1]
            if let a1 = prevAngle, let a2 = angles[i + 1] {
                let turnIn = Self.gNorm(a2 - a1)
                if abs(turnIn) >= config.sharpRad { break }  // 单次急转折断回扫
                acc += turnIn
            }
            let p = points[i]
            cMinX = min(cMinX, p.x); cMinY = min(cMinY, p.y)
            cMaxX = max(cMaxX, p.x); cMaxY = max(cMaxY, p.y)

            if abs(acc) < config.closeRad { continue }
            if lapCapIdx < 0 && abs(acc) >= config.lapCap { lapCapIdx = i }
            let diag = Self.hypot(cMaxX - cMinX, cMaxY - cMinY)
            if diag < config.diagMin || diag > config.maxDiag { continue }

            let tol = min(config.closeTolMax, max(config.closeTolMin, diag * config.closeTolFrac))
            if Self.hypot(last.x - p.x, last.y - p.y) > tol { continue }

            // 圈数钳制 + 传送缺口切断,以最终笔划重算几何
            var startIdx = lapCapIdx >= 0 ? max(i, lapCapIdx) : i
            for g in stride(from: n - 1, to: startIdx, by: -1) {
                let gap = Self.hypot(points[g].x - points[g - 1].x, points[g].y - points[g - 1].y)
                if gap > config.strokeMaxGap {
                    startIdx = g
                    break
                }
            }
            var stroke = Array(points[startIdx...])
            if stroke.count < 3 { continue }

            var gMinX = Double.infinity, gMinY = Double.infinity
            var gMaxX = -Double.infinity, gMaxY = -Double.infinity
            for q in stroke {
                gMinX = min(gMinX, q.x); gMinY = min(gMinY, q.y)
                gMaxX = max(gMaxX, q.x); gMaxY = max(gMaxY, q.y)
            }
            let gDiag = Self.hypot(gMaxX - gMinX, gMaxY - gMinY)
            let gTol = min(config.closeTolMax, max(config.closeTolMin, gDiag * config.closeTolFrac))
            // 缝合:缺口小则封口(首点补到尾部)
            if Self.hypot(last.x - stroke[0].x, last.y - stroke[0].y) <= gTol * 1.5 {
                stroke.append(GPoint(x: stroke[0].x, y: stroke[0].y, t: last.t))
            }
            return Gesture(
                kind: .circle,
                centerX: gMinX + (gMaxX - gMinX) / 2,
                centerY: gMinY + (gMaxY - gMinY) / 2,
                minX: gMinX, minY: gMinY,
                width: gMaxX - gMinX, height: gMaxY - gMinY,
                points: stroke
            )
        }
        return nil
    }

    private func detectScribble(n: Int, angles: [Double?]) -> Gesture? {
        let last = points[n - 1]
        let cutoff = last.t - config.scribbleWindowMs
        var start = n - 1
        while start > 0, points[start - 1].t >= cutoff { start -= 1 }
        if n - start < config.minPoints { return nil }

        var sMinX = Double.infinity, sMinY = Double.infinity
        var sMaxX = -Double.infinity, sMaxY = -Double.infinity
        var pathLen = 0.0
        var sharpTurns = 0
        var firstSharpIdx = -1

        for i in start..<n {
            let p = points[i]
            sMinX = min(sMinX, p.x); sMinY = min(sMinY, p.y)
            sMaxX = max(sMaxX, p.x); sMaxY = max(sMaxY, p.y)
            if i == start { continue }
            pathLen += Self.hypot(p.x - points[i - 1].x, p.y - points[i - 1].y)
            if i > start + 1, let a1 = angles[i - 1], let a2 = angles[i] {
                let turn = Self.gNorm(a2 - a1)
                if abs(turn) >= config.sharpRad {
                    sharpTurns += 1
                    if firstSharpIdx < 0 { firstSharpIdx = i }
                }
            }
        }

        let sDiag = Self.hypot(sMaxX - sMinX, sMaxY - sMinY)
        if sDiag < config.diagMin || sDiag > config.maxDiag { return nil }
        if pathLen < config.scribblePathMin { return nil }
        if sharpTurns < config.sharpMin || pathLen / sDiag < config.ratioMin { return nil }

        let from = max(start, firstSharpIdx - 4)
        let stroke = Array(points[from...])
        var gMinX = Double.infinity, gMinY = Double.infinity
        var gMaxX = -Double.infinity, gMaxY = -Double.infinity
        for p in stroke {
            gMinX = min(gMinX, p.x); gMinY = min(gMinY, p.y)
            gMaxX = max(gMaxX, p.x); gMaxY = max(gMaxY, p.y)
        }
        return Gesture(
            kind: .scribble,
            centerX: gMinX + (gMaxX - gMinX) / 2,
            centerY: gMinY + (gMaxY - gMinY) / 2,
            minX: gMinX, minY: gMinY,
            width: gMaxX - gMinX, height: gMaxY - gMinY,
            points: stroke
        )
    }

    static func gNorm(_ d: Double) -> Double {
        var d = d
        while d > .pi { d -= 2 * .pi }
        while d <= -.pi { d += 2 * .pi }
        return d
    }

    static func hypot(_ a: Double, _ b: Double) -> Double {
        Foundation.hypot(a, b)
    }
}
