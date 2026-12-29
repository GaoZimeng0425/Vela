import AppKit
import Metal
import os
import QuartzCore
import StatusSurface
import SwiftUI

// MARK: - 着色器

/// 录音时的光的着色器源码。写成字符串、在运行时编译,不做成 .metal 文件、不在构建时编译:
/// Xcode 26 起 Metal 工具链要单独下载(`xcodebuild -downloadComponent MetalToolchain`),这台开发机上没装;
/// 系统自带运行时编译,第一次用时在后台编(GlowRenderer),几十毫秒。
/// 每团此刻在哪、多大、多亮由 GlowField 在 Swift 里算好传进来,这里只管每个像素的浓淡与混合
enum GlowShader {
    static let source = """
    #include <metal_stdlib>
    using namespace metal;

    // 与 Swift 那边的 GlowUniforms 同一个布局
    struct GlowUniforms {
        float2 size;      // 图层的像素尺寸
        float additive;   // 1 = 深色,各团加在一起;0 = 浅色,普通混合
        float pad;
        float4 blobs[5];  // 每团:x、y(从卡底往上)、横半径、纵半径,都是宽高的比例
        float4 lit[5];    // 每团:颜色的三个通道(0…1)、此刻的不透明度
    };

    struct VertexOut {
        float4 position [[position]];
    };

    // 一个盖满整层的大三角形:按顶点序号给出三个角
    vertex VertexOut recordingGlowVertex(uint id [[vertex_id]]) {
        const float2 corners[3] = { float2(-1.0, -3.0), float2(3.0, 1.0), float2(-1.0, 1.0) };
        VertexOut out;
        out.position = float4(corners[id], 0.0, 1.0);
        return out;
    }

    // 每个像素:五团光按椭圆距离各算一份浓淡,曲线是 (1 − d²)²。深色下加在一起,浅色下按透明合成,都封顶 1;
    // 交出去的是预乘过的颜色(已经乘过不透明度),图层按这个叠到玻璃上
    fragment float4 recordingGlowFragment(VertexOut staged [[stage_in]],
                                         constant GlowUniforms &u [[buffer(0)]]) {
        float2 p = staged.position.xy / u.size;
        p.y = 1.0 - p.y;
        float3 light = 0.0;
        float cover = 0.0;
        for (int i = 0; i < 5; i++) {
            float2 d = (p - u.blobs[i].xy) / u.blobs[i].zw;
            float r2 = dot(d, d);
            if (r2 < 1.0) {
                float kept = 1.0 - r2;
                float weight = kept * kept * u.lit[i].w;
                if (u.additive > 0.5) {
                    light += u.lit[i].rgb * weight;
                    cover += weight;
                } else {
                    light = light * (1.0 - weight) + u.lit[i].rgb * weight;
                    cover = cover * (1.0 - weight) + weight;
                }
            }
        }
        return float4(min(light, float3(1.0)), min(cover, 1.0));
    }
    """
}

// MARK: - 参数

/// 五个四元的数排在一起,80 字节:对着色器里的 `float4[5]`
struct GlowPack {
    var a = SIMD4<Float>.zero
    var b = SIMD4<Float>.zero
    var c = SIMD4<Float>.zero
    var d = SIMD4<Float>.zero
    var e = SIMD4<Float>.zero

    init() {}

    init(_ items: [SIMD4<Float>]) {
        precondition(items.count == 5, "五团光,给了 \(items.count) 个")
        a = items[0]
        b = items[1]
        c = items[2]
        d = items[3]
        e = items[4]
    }
}

/// 传给着色器的参数。布局要和源码里的 GlowUniforms 一样(测试量着):三个 4 字节的数,再两组 80 字节
struct GlowUniforms {
    var size = SIMD2<Float>.zero
    var additive: Float = 0
    var pad: Float = 0
    /// 每团:x、y、横半径、纵半径
    var blobs = GlowPack()
    /// 每团:颜色的三个通道、此刻的不透明度
    var lit = GlowPack()

    init() {}

    /// 这一帧的参数:光团的位置按 GlowField 算,颜色按 `inks` 的下标取
    init(size: SIMD2<Float>, frame: GlowFrame, additive: Bool, inks: [SIMD4<Float>]) {
        let blobs = GlowField.blobs(at: frame.time, energy: frame.energy)
        self.init()
        self.size = size
        self.additive = additive ? 1 : 0
        self.blobs = GlowPack(blobs.map { SIMD4($0.x, $0.y, $0.rx, $0.ry) })
        self.lit = GlowPack(blobs.map { SIMD4(inks[$0.ink].x, inks[$0.ink].y, inks[$0.ink].z, $0.opacity) })
    }
}

// MARK: - 编好的着色器

/// 编好的着色器和画它要用的东西。全应用只编一次(GlowRenderer)。
/// Metal 的对象本身线程安全,Swift 的并发检查不认,所以标了 unchecked
final class GlowMetalState: @unchecked Sendable {
    static let pixelFormat: MTLPixelFormat = .bgra8Unorm

    let device: any MTLDevice
    private let queue: any MTLCommandQueue
    private let pipeline: any MTLRenderPipelineState

    /// 五种颜色在 sRGB 里的三个通道(0…1)。令牌都是写死的 sRGB 值,取得出分量
    static let inks: [SIMD4<Float>] = SurfaceColors.recordingGlow.map { color in
        let space = NSColor(color).usingColorSpace(.sRGB) ?? .black
        return SIMD4(Float(space.redComponent), Float(space.greenComponent), Float(space.blueComponent), 1)
    }

    /// 编不出来时在这里留一笔:那片光是整个不画,界面上别处看不出来,不留日志就是无声消失
    private static let logger = Logger(subsystem: "com.gaozimeng.vela", category: "RecordingGlow")

    /// 编不了(这台机器没有 Metal、或源码有错)就是 nil:那片光不画,别处照常
    init?() {
        do {
            let parts = try Self.compile()
            device = parts.device
            queue = parts.queue
            pipeline = parts.pipeline
        } catch {
            Self.logger.error("录音时的光编不出来,这片光不画:\(String(describing: error), privacy: .public)")
            return nil
        }
    }

    private static func compile() throws -> (device: any MTLDevice, queue: any MTLCommandQueue, pipeline: any MTLRenderPipelineState) {
        guard let device = MTLCreateSystemDefaultDevice() else { throw GlowShaderError.noDevice }
        guard let queue = device.makeCommandQueue() else { throw GlowShaderError.noQueue }
        let library = try device.makeLibrary(source: GlowShader.source, options: nil)
        guard let vertex = library.makeFunction(name: "recordingGlowVertex") else { throw GlowShaderError.noFunction("recordingGlowVertex") }
        guard let fragment = library.makeFunction(name: "recordingGlowFragment") else { throw GlowShaderError.noFunction("recordingGlowFragment") }
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.label = "RecordingGlow"
        descriptor.vertexFunction = vertex
        descriptor.fragmentFunction = fragment
        // 不开混合:这一层只有这一笔,片的颜色原样写进图层
        descriptor.colorAttachments[0].pixelFormat = pixelFormat
        descriptor.colorAttachments[0].isBlendingEnabled = false
        let pipeline = try device.makeRenderPipelineState(descriptor: descriptor)
        return (device, queue, pipeline)
    }

    /// 按这份渲染描述画这一帧:先清成全透明(上一帧不剩),再画。返回编好、还没交的命令缓冲,什么时候交由调用的人定
    func render(pass: MTLRenderPassDescriptor, size: SIMD2<Float>, frame: GlowFrame, additive: Bool) -> (any MTLCommandBuffer)? {
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        pass.colorAttachments[0].storeAction = .store
        guard let buffer = queue.makeCommandBuffer(),
              let encoder = buffer.makeRenderCommandEncoder(descriptor: pass) else { return nil }
        encoder.setRenderPipelineState(pipeline)
        var uniforms = GlowUniforms(size: size, frame: frame, additive: additive, inks: Self.inks)
        encoder.setVertexBytes(&uniforms, length: MemoryLayout<GlowUniforms>.stride, index: 0)
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<GlowUniforms>.stride, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        encoder.endEncoding()
        return buffer
    }
}

private enum GlowShaderError: Error {
    case noDevice, noQueue
    case noFunction(String)
}

/// 着色器全应用只编一次:第一次有人要用时在后台编,要的人等着
enum GlowRenderer {
    private static let compiled = Task.detached(priority: .utility) { GlowMetalState() }

    /// 等着色器编好;nil = 这台机器用不了,那片光就不画
    static func prepare() async -> GlowMetalState? {
        await compiled.value
    }
}

// MARK: - 图层

/// 画光的那一层:视图背后是一块 Metal 图层。外面换一帧就标一次脏(每拍一次),标了才重画;
/// 窗口不在屏上、或者一时拿不到画布,这一拍就跳过,不在主线程上等
final class GlowLayerView: NSView {
    private let metal: GlowMetalState
    /// 这一帧画什么(NSView 自己的 frame 是别的意思,这里另起名)
    var moment = GlowFrame.resting
    /// 深色外观下发亮混合
    var additive = false

    init(metal: GlowMetalState) {
        self.metal = metal
        super.init(frame: .zero)
        wantsLayer = true // 这一下系统会来要背后的图层(makeBackingLayer)
        layerContentsRedrawPolicy = .onSetNeedsDisplay // 只有标了脏才重画,系统不自己来
    }

    required init?(coder: NSCoder) { fatalError("不从 nib 建") }

    /// 光只是底色,鼠标事件穿过去,落在卡片自己身上
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func makeBackingLayer() -> CALayer {
        let layer = CAMetalLayer()
        layer.device = metal.device
        layer.pixelFormat = GlowMetalState.pixelFormat
        layer.isOpaque = false // 留着透明,底下的玻璃透出来
        layer.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        layer.framebufferOnly = true
        layer.displaySyncEnabled = true // 画完等下一次屏幕刷新再交出去
        layer.allowsNextDrawableTimeout = false // 拿不到画布立刻返回 nil,不在主线程上等
        return layer
    }

    override var wantsUpdateLayer: Bool { true }

    override func layout() {
        super.layout()
        resizeDrawable()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        resizeDrawable()
    }

    /// 画布跟着视图的实际像素走(乘上屏幕的缩放)。尺寸一变旧画面就作废,要补画一帧——
    /// 开着「减少动态效果」时节拍器是停的,不补的话拖动窗口后这一层就空着
    private func resizeDrawable() {
        let scale = window?.backingScaleFactor ?? 2
        (layer as? CAMetalLayer)?.drawableSize = CGSize(width: bounds.width * scale, height: bounds.height * scale)
        needsDisplay = true
    }

    override func updateLayer() {
        guard window?.occlusionState.contains(.visible) == true,
              let layer = layer as? CAMetalLayer,
              layer.drawableSize.width >= 1, layer.drawableSize.height >= 1,
              let drawable = layer.nextDrawable() else { return }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = drawable.texture
        guard let buffer = metal.render(pass: pass, size: SIMD2(Float(layer.drawableSize.width), Float(layer.drawableSize.height)),
                                        frame: moment, additive: additive) else { return }
        buffer.present(drawable)
        buffer.commit()
    }
}

/// 把那一层放进 SwiftUI。每拍换的是「画哪一刻、多亮」,由外面的节拍器推(RecordingGlow)
struct RecordingGlowLayer: NSViewRepresentable {
    let metal: GlowMetalState
    var time: Date
    var energy: Float
    var additive: Bool

    func makeNSView(context: Context) -> GlowLayerView {
        GlowLayerView(metal: metal)
    }

    func updateNSView(_ view: GlowLayerView, context: Context) {
        view.additive = additive
        view.moment = GlowFrame(time: time, energy: energy)
        view.needsDisplay = true
    }
}
