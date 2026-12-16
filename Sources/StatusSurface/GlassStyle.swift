import SwiftUI

// MARK: - 色彩令牌(墨玻璃 + 琥珀声纹;禁紫系,琥珀=录音能量隐喻)
// 琥珀与绿对外公开:对话窗口里任务卡的放行条与放行卡用同一种颜色,两处的按钮会在屏上同时出现

public let voiceAmber = Color(red: 1.00, green: 0.70, blue: 0.25)   // #FFB340
public let approveGreen = Color(red: 0.19, green: 0.82, blue: 0.35) // #30D158
let alertRed = Color(red: 1.00, green: 0.27, blue: 0.23)     // #FF453A

/// 暖棕卡片底色:只有状态浮窗的「待放行」形态在用(2026-12-15 用户定)。
/// 对话窗口的卡片 2026-12-16 起改成墨玻璃,不再用这个颜色(ADR-0021 第 11 条)。
public let warmCardTint = Color(red: 0.30, green: 0.24, blue: 0.24)

// MARK: - 玻璃卡材质

/// 墨玻璃:深色 vibrancy + 纵深渐变 + 1px 亮边 + 柔和投影。
/// 深色口径:宿主装配处固定注入 `.environment(\.colorScheme, .dark)`,材质不随系统外观漂。
/// `tint`:给了就盖在材质上当卡片底色(放行卡用暖棕),不给是墨玻璃的纵深渐变。
struct GlassCard: ViewModifier {
    static let radius: CGFloat = 22
    /// 投影半径与下移量(卡外出血按它们留,见 CaptionSurfaceView.bleed)
    static let shadowRadius: CGFloat = 24
    static let shadowOffsetY: CGFloat = 10
    var tint: Color? = nil

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: Self.radius, style: .continuous)
        content.background {
            ZStack {
                shape
                    .fill(.ultraThinMaterial)
                    .overlay {
                        if let tint {
                            shape.fill(tint)
                        } else {
                            // 纵深:上浅下深,避免纯平黑块
                            LinearGradient(
                                colors: [.black.opacity(0.28), .black.opacity(0.55)],
                                startPoint: .top, endPoint: .bottom
                            )
                            .clipShape(shape)
                        }
                    }
                    .overlay(alignment: .top) {
                        // 顶部 1px 高光:玻璃边界的「受光感」
                        LinearGradient(
                            colors: [.white.opacity(0.16), .white.opacity(0)],
                            startPoint: .top, endPoint: .bottom
                        )
                        .frame(height: 1)
                        .padding(.horizontal, 10)
                    }
                shape
                    .strokeBorder(.white.opacity(0.10), lineWidth: 1)
            }
            .shadow(color: .black.opacity(0.5), radius: Self.shadowRadius, y: Self.shadowOffsetY)
        }
    }
}
