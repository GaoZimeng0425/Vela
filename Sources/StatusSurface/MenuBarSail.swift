import AppKit
import SwiftUI

// MARK: - 菜单栏常驻图标

/// 菜单栏里的帆形 logo:模板图,系统按菜单栏明暗自动上色。
/// 轮廓与应用图标(Resources/AppIcon.icon/Assets/mark.svg)是同一条路径:两处手抄互认,改一处要同步另一处。
/// 常驻图标不随会话状态变;随状态切换的图标在点开菜单后的第一行。
public enum MenuBarSail {
    /// 状态项里的显示尺寸(pt):高 16,宽按帆的长宽比。实心形状比线条画的系统符号显得重,不占满状态项的高度
    public static let size = NSSize(width: 14, height: 16)

    @MainActor public static let image: NSImage = {
        let image = NSImage(size: size, flipped: true) { rect in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            // 模板图只看 alpha,颜色填死黑色
            context.setFillColor(NSColor.black.cgColor)
            context.addPath(fitted(in: rect).cgPath)
            context.fillPath()
            return true
        }
        image.isTemplate = true
        return image
    }()

    /// 帆的轮廓。坐标照抄 SVG(y 向下,原点在画布中心):桅杆在左,桅顶收尖,后缘向外鼓
    static func outline() -> Path {
        Path { p in
            p.move(to: CGPoint(x: -225, y: -250))
            p.addLine(to: CGPoint(x: -225, y: 220))
            p.addQuadCurve(to: CGPoint(x: -195, y: 250), control: CGPoint(x: -225, y: 250))
            p.addLine(to: CGPoint(x: 215, y: 250))
            p.addQuadCurve(to: CGPoint(x: 239, y: 221), control: CGPoint(x: 245, y: 250))
            p.addCurve(to: CGPoint(x: -203, y: -260), control1: CGPoint(x: 185, y: -40), control2: CGPoint(x: -85, y: -150))
            p.addQuadCurve(to: CGPoint(x: -225, y: -250), control: CGPoint(x: -225, y: -280))
            p.closeSubpath()
        }
    }

    /// 轮廓的外接框:x -225...245,y -280...250
    static let bounds = CGRect(x: -225, y: -280, width: 470, height: 530)

    /// 等比缩放到 `rect` 内并居中
    static func fitted(in rect: CGRect) -> Path {
        let scale = min(rect.width / bounds.width, rect.height / bounds.height)
        let move = CGPoint(x: rect.midX - bounds.midX * scale, y: rect.midY - bounds.midY * scale)
        return outline().applying(CGAffineTransform(scaleX: scale, y: scale)
            .concatenating(CGAffineTransform(translationX: move.x, y: move.y)))
    }
}
