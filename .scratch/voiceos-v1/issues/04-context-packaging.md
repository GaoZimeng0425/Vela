# 04 上下文打包

Type: grilling
Status: resolved
Blocked by: 01

## Question

每次上行给大脑的上下文构成:

- 截图:整屏 vs 光标区 vs 两者;分辨率/压缩权衡;
- Accessibility 树:全树 vs 焦点窗口摘要 vs 仅焦点元素;裁剪到什么粒度;
- 选中文本、前台应用元数据(bundleId/窗口标题)、光标位置;
- token/字节预算与超预算时的裁剪顺序;
- 多模态消息格式(取决于 01 选定的模型/协议)。

参考原版 AgentInputService 采集清单(截图+光标区截图+AX 树+选中文本,`docs/research/voiceos-analysis.md`)。

产出:上下文构成清单 + 预算数字 + 裁剪策略。

## Comments

- 2026-10-16(来自 01 的结论):GLM 套餐内 glm-5.3 纯文本,截图必须走 glm-5.3-flash(视觉,1M 上下文);双适配器的 image 块已实现(Anthropic base64 source / OpenAI image_url data URL)。本票需定:含图轮次的模型路由策略(如文本轮 glm-5.3、含图轮 glm-5.3-flash)。

## Answer

五项拍板(用户 2026-10-16 确认):

1. **视觉模型路由:全程 glm-5.3-flash**。每个 LLM 轮重采上下文包并带图上行(工具执行会改屏幕,下一轮即新图)。理由:原版验证的路线;flash 为 320B/18B 激活 agentic 模型、支持 function calling,套餐内额度是 glm-5.3 的 3 倍;全程单模型彻底避免「历史图片块发给纯文本模型被拒」的混合路由坑。按需截图优化(request_screenshot 工具,仅文本轮走 5.3)进雾,v1 用出瓶颈再评估。
2. **截图**:每轮 1 张主屏整屏,长边 ≤1600px、JPEG q≈85(满足 GLM <5MB/≤6000px,视觉 token ~2K 级);「光标区截图」留给手势轮冻结帧,v1.0 不做双图;多屏只主屏(雾:多显示器)。
3. **AX 树**:焦点窗口摘要——深度 ≤6 层、控件数 ≤200、每个文本值截断 200 字符,缩进文本序列化。全系统全树/跨窗口留雾(原版 window-text-reader 的能力,token 成本高)。
4. **环境元数据与选中文本**:每轮四件套(前台 bundleId+应用名、窗口标题、光标坐标、当前时间)拼成「环境上下文」文本块,作每轮 user 消息前缀(system 只放固定人格);选中文本走 AX(`AXSelectedText`),取不到就空,**不做 Cmd+C 合成回退**(往用户剪贴板写内容有隐私/风险且慢,与原版不同是有意为之)。
5. **预算与裁剪顺序**:图 1 张永不裁 + AX 摘要 ≤6K 字符 + 选中文本 ≤2K 字符;超预算先压 AX 控件数(200→100→50)→ 再截断文本值 → 最后丢选中文本。数字 spec 阶段可调,「有预算 + 裁剪有先后」的机制锁定。

图片消息格式:双适配器 image 块已在 01 spike 实现(OpenAI `image_url` data URL / Anthropic base64 source),无需新协议工作。领域术语「上下文包」已入 CONTEXT.md。
