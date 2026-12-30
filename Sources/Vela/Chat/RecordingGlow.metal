#include <metal_stdlib>
using namespace metal;

// 录音时的光的画法(见 RecordingGlow.swift):SwiftUI 的 colorEffect 对每个像素调它一次,
// 与玻璃、裁剪、淡入是同一套合成。每团此刻在哪、多亮由 Swift 算好按参数传进来,这里不记状态。

// position 的单位是点,原点左上、y 向下;bounds 是画布的边界(x、y、宽、高,单位是点,SwiftUI 填)。
// 墨按 sRGB 的数直接加、直接合成,不转线性——转了反而画不对(与 Canvas 的像素差到 77/255)。
// 参数没有数组,五团摊成十个 float4:b 是团 (x, y, rx, ry)——x、y 是团心(宽、高的比例,y 从卡底往上),
// rx、ry 是横、纵半径;l 是墨 (r, g, b, 此刻的不透明度)。交出去的是预乘过的颜色(alpha 是叠出来的总覆盖)。
[[ stitchable ]] half4 recordingGlow(float2 position, half4 color, float4 bounds, float additive,
                                     float4 b0, float4 b1, float4 b2, float4 b3, float4 b4,
                                     float4 l0, float4 l1, float4 l2, float4 l3, float4 l4) {
    float4 blobs[5] = { b0, b1, b2, b3, b4 };
    float4 lit[5] = { l0, l1, l2, l3, l4 };
    // 归一化到卡片上:x、y 都是 0…1,y 翻成从卡底往上,与 GlowField 同一个坐标系
    float2 p = (position - bounds.xy) / bounds.zw;
    p.y = 1.0 - p.y;
    float3 light = 0.0;
    float cover = 0.0;
    for (int i = 0; i < 5; i++) {
        // 椭圆归一距离的平方:不到 1 才在团里;浓淡沿半径走 (1 − d²)²,中心平、边上软,到边上正好没了
        float2 d = (p - blobs[i].xy) / blobs[i].zw;
        float r2 = dot(d, d);
        if (r2 < 1.0) {
            float kept = 1.0 - r2;
            float weight = kept * kept * lit[i].w;
            if (additive > 0.5) {
                // 深色下发亮混合,几团叠到哪里就亮到哪里,像光
                light += lit[i].rgb * weight;
                cover += weight;
            } else {
                // 浅色下普通混合,像一层水彩
                light = light * (1.0 - weight) + lit[i].rgb * weight;
                cover = cover * (1.0 - weight) + weight;
            }
        }
    }
    return half4(half3(min(light, float3(1.0))), half(min(cover, 1.0)));
}
