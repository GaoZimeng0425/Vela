# 10 冻结截图管线

Type: prototype
Status: resolved
Blocked by: 08

## Question

手势闭合瞬间的截图冻结管线(圈选机制的核心正确性):

- ScreenCaptureKit 干净帧管理:持续缓存帧 + 帧年龄(普通 1.5s / 按住 4s 上限)、stale 判定与重拍;
- AX 多数投票识别被圈中的窗口,按窗口边界裁剪;识别不到按圈选框 +140px 边距;
- badge 烙角(图角编号,「Screenshot N reads N」语义)+ 手势墨迹 PNG(`__exportInk` 等价物)合成到干净帧;
- 前台应用切换 → 帧失效(app-observer 等价:NSWorkspace 通知);
- 常量参考:GESTURE_FRAME_MAX_AGE_MS=1500 / HELD=4000 / REGION_PAD=140 / MAX_SHOTS=8。

产出:端到端原型:圈一下 → 产出带 badge 的裁剪 JPEG + 合成图。时间对齐标记(`[img N]` 按时刻插入转写)在 spec 阶段写,不在此票。

## Answer

**管线端到端打通,坐标对齐已验证**(spike:`spikes/gesture-capture/`,含 `--selftest` 自验模式)。用户初报「跟视觉上有偏差」的两个真 bug 均已修复:

1. **偏差根因 = 内容 180° 翻转**(像素实验实锤:1×4 红蓝条,`ctx.draw(CGImage)` 在恒等 CTM 下正立,但经 `translateBy(0,H)+scaleBy(1,-1)` 翻转后画图内容颠倒,而翻转空间里画的墨迹却正确落在顶部)→ 旧代码"内容倒立、墨迹正立",墨迹与屏幕内容不在同一坐标系。**修法:不做 CTM 翻转,图像直接画(天然正立),墨迹/badge 坐标一次性换算 `y_up = outH − y_topdown`**。
2. badge 数字飘到左下:改为圆片+数字先整体渲染成 NSImage、`cgImage` 后一次性贴到左上角(y-up 坐标 `y = outH − r*0.9 − h`),杜绝在翻转 context 里二次翻转画 NSAttributedString。

**验证方式**(`--selftest`):合成椭圆手势(64 点 × 22ms,整圈 2π 满足 ≥5.9rad 闭合判据)过**真实 GestureDetector** → 直接跑 FreezePipeline,不开覆盖窗。输出 `[freeze] scale=0.75 circle=(963,504 632x432) win=「Repository search results」 score=1.00 winRect=(0,31 2560x1409) crop=(0,31 2560x1409)` + 产物 `/tmp/voiceos-gesture-capture-99.jpg`;视觉核验:内容全部正立、badge「99」在左上角(约 5%/8%)、青色椭圆闭合墨迹圆心在画面正中(实测 48%/48%,理论 50%)、圈住内容与屏幕实况分毫不差。

**落库的关键结论**:
- **TCC 归因**:CLI 二进制的 SCK 请求归因到**宿主终端**——之前秒拒(-3801 永不弹窗)的真因是 **Terminal.app 的录屏授权是一条"拒绝"记录**(Zap 是开的,所以早期 Zap 里 `swift run` 能出图)。2026-10-16 已在系统设置帮用户打开「终端」开关;有拒绝记录的应用永远不会再弹授权框,只能手动开。
- `scale = cg.width / display.frame.width` 必须实测(外接屏 0.75,不能假设 @2x);`SCWindow.frame` 全局左上原点,`local = frame − display.frame.origin`,与 AX window bounds 同一坐标系(数值可直接比对)。
- swift build 增量陷阱:源码改了但二进制可能没重编(rtk 压缩输出吞了编译错误行;用 `strings 二进制 | grep` 验证新代码在不在,不在就 `rm -rf .build` 干净重建)。Swift 6 下 `cond ? A() : B()` 两个 delegate 类型会塌缩成 NSObject,需显式 `any NSApplicationDelegate`。
- 覆盖窗全流程此前已由用户真机验证(4 个产物 `/tmp/voiceos-gesture-capture-{1..4}.jpg`),与本修复共用同一 capture 代码路径。

**Spike 简化项(真版须补,进 spec 模块验收标准)**:一拍一截(无常驻热帧缓存/帧年龄 1.5s/4s 管理)、NSWorkspace 前台切换帧失效未做、窗口识别用重叠占圈面积比例(真版 = AX 多数投票)、MAX_SHOTS=8 未限、JPEG 质量 0.92(真版按 04 定的 JPEG85/≤1600px)。
