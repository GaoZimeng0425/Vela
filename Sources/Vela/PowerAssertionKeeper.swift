import Foundation
import IOKit
import IOKit.pwr_mgt
import Session

/// 防睡保跑(ADR-0017 第 5 条前半句)的断言底座:建一个、放一个,成不成都不抛。
/// 真实现调 IOKit;测试给假的,不真的建
protocol PowerAsserting {
    /// 建一个「阻止系统空闲睡眠」断言;建成了交回句柄,系统拒绝(返回码非 0)交回 nil
    func acquire() -> UInt32?
    /// 放掉 `acquire` 交回的句柄
    func release(_ assertion: UInt32)
}

/// 真实现:IOKit 的电源断言。只拦「空闲睡眠」——合盖、手动睡眠、熄屏都不拦
struct IOKitPowerAssertion: PowerAsserting {
    func acquire() -> UInt32? {
        var assertion = IOPMAssertionID()
        // IOKit 的常量导入 Swift 后是 String / Int,按函数签名转成 CFString 与 IOPMAssertionLevel
        let result = IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
                                                 IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                                 "Vela 有任务在跑" as CFString, &assertion)
        guard result == kIOReturnSuccess else { return nil }
        return assertion
    }

    func release(_ assertion: UInt32) {
        _ = IOPMAssertionRelease(assertion)
    }
}

/// 断言的持有者:同一时刻最多持一个,要不要持由组装根算好发过来;反复(一件结束另一件开始)不重建,
/// 建失败只记日志(任务照跑),全空闲、退出即放——绝不常驻
@MainActor
final class PowerAssertionKeeper {
    private let asserting: any PowerAsserting
    /// 当前持着的断言;nil = 没持(建失败也停在这里:下次信号变化再试)
    private var held: UInt32?

    init(asserting: any PowerAsserting) {
        self.asserting = asserting
    }

    /// 在跑就持,全空闲就放
    func setActive(_ active: Bool) {
        guard active != (held != nil) else { return }
        guard active else {
            drop(why: "没有在跑的事了")
            return
        }
        guard let assertion = asserting.acquire() else {
            DebugLog.write("电源断言:建立失败,不阻止空闲睡眠(任务照跑)")
            return
        }
        held = assertion
        DebugLog.write("电源断言:持上,阻止系统空闲睡眠(有任务在跑)")
    }

    /// 应用退出前放掉(进程没了系统也会收走,这里显式放)
    func releaseForExit() {
        drop(why: "应用退出")
    }

    private func drop(why: String) {
        guard let assertion = held else { return }
        held = nil
        asserting.release(assertion)
        DebugLog.write("电源断言:放掉(\(why))")
    }
}
