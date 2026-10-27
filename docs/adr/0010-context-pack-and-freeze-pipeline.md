# ADR-0010:上下文包每轮重采 + 圈选冻结帧管线(ScreenCaptureKit)

- 状态:已接受(2026-10-16,票 04 + 票 10)
- 部分被 ADR-0011 取代:每轮观察 = AX ref 快照(不带图),截图仅在 look 工具里按需采集
- 冻结帧管线部分被 ADR-0019 取代(2026-10-26):指点走 AX → ref 符号路线,图像只作圈选裁剪图与截图工具的补充,不再是手势的权威上下文
- 关联:spike `spikes/gesture-capture/`(端到端验证);CONTEXT.md 词条「上下文包」「冻结帧」「圈选手势」

## 背景

Agent 每轮决策需要屏幕上下文。工具执行后屏幕已变,上一轮截图不可复用;圈选手势需要「闭合瞬间的干净帧 + 墨迹 + badge」合成图。上下文尺寸必须可控(glm-5.3-flash 视觉模型)。

## 决策

**上下文包**(每轮重采,采集物与预算):

| 采集物 | 规格 | 上限 |
|---|---|---|
| 整屏截图 | ≤1600px 长边 JPEG q85 | 图永不裁剪 |
| 焦点窗口 AX 摘要 | role/name/value 层级压平 | ≤6K 字符 |
| 选中文本 | 焦点元素选区 | ≤2K 字符 |
| 环境四件套 | 前台 app、窗口标题、光标坐标、时间 | — |

超预算裁剪顺序:**压 AX → 截断 AX → 丢选中文本,图永不裁**。不做 Cmd+C 选中回退。全程 glm-5.3-flash 每轮带图(无混合路由);`request_screenshot` 按需截图优化留待 token 瓶颈时评估。

**冻结帧管线**(圈选,票 10 实测结论):

- 手势闭合 → `SCScreenshotManager.captureImage` 一次一拍(排除自身窗口的干净帧;常驻热帧缓存 1.5s/4s 帧年龄 + NSWorkspace 前台切换失效为真版机制);
- 窗口识别:与圈选框重叠占圈面积比例最高且 ≥0.5 → 按窗口边界裁剪;否则圈选框 +140px;
- 合成:**不做 CTM 翻转**,墨迹/badge 坐标 `y_up = outH − y_topdown` 一次性换算(翻转后 draw(CGImage) 会 180° 颠倒——票 10 像素实验实锤);badge(圆片+数字)NSImage 预渲染贴左上角;
- `scale = cg.width / display.frame.width` 实测,不假设 @2x;`SCWindow.frame` 全局左上原点,`local = frame − display.frame.origin`;
- 常量:REGION_PAD=140、MAX_SHOTS=8、JPEG q85。

## 后果

- 正面:每轮上下文新鲜、尺寸可控;冻结帧坐标对齐已验证(内容正立/墨迹居中/badge 就位)。
- 负面:每轮截图 token 成本固定——接受,瓶颈出现再优化;TCC:录屏授权记在**宿主进程**头上(本机 Terminal 拒绝记录的教训:有拒绝记录永不弹窗,只能系统设置手动开)。
