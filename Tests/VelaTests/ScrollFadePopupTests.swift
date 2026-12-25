import AppKit
import StatusSurface
import SwiftUI
import Testing
import TestWaits
@testable import Vela

/// 弹窗里上下键选到的那一行不停在渐隐里;指针指到的不滚
@MainActor
@Suite("弹窗的渐隐", .timeLimit(.minutes(1)))
struct ScrollFadePopupTests {
    @MainActor
    private final class Box: ObservableObject {
        @Published var selection = 0
        var frames: [Int: CGRect] = [:]
        let pointed = PointedRow<Int>()
    }

    private struct Harness: View {
        @ObservedObject var box: Box

        var body: some View {
            ComposerPopupShell(selection: box.selection, maxHeight: 200, pointed: box.pointed) {
                ForEach(0..<20) { index in
                    Text("行 \(index)").frame(height: 30).frame(maxWidth: .infinity)
                        .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("popup")) } action: { box.frames[index] = $0 }
                        .id(index)
                        .scrollFadeTarget(index)
                }
            }
            .coordinateSpace(.named("popup"))
            .frame(width: 200)
        }
    }

    @Test("上下键走到哪儿,那一行都在两段渐隐之间;指针指到的行原地不动")
    func selectionStaysClear() async throws {
        _ = NSApplication.shared
        let box = Box()
        let host = NSHostingView(rootView: Harness(box: box))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 200), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        func settle(_ condition: @escaping () -> Bool) async -> Bool {
            await TestWaits.untilOnMain {
                host.layoutSubtreeIfNeeded()
                return condition()
            }
        }
        #expect(await settle { box.frames[19] != nil })

        let clear = ScrollFade.length - 1...200 - ScrollFade.length + 1
        for index in [6, 10, 14, 9, 4] { // 往下走出可见区,再往回走
            box.selection = index
            let done = await settle { box.frames[index].map { clear.contains($0.minY) && clear.contains($0.maxY) } == true }
            #expect(done, "第 \(index) 行停在 \(String(describing: box.frames[index]))")
        }

        // 指针指到最底下露出半截的那一行:不滚
        let before = try #require(box.frames[0])
        let half = try #require(box.frames.first { $0.value.minY < 200 && $0.value.maxY > 200 - ScrollFade.length }?.key)
        box.pointed.id = half
        box.selection = half
        #expect(await settle { box.pointed.id == nil })
        #expect(box.frames[0] == before)
    }
}
