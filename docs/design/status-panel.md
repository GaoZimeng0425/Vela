# 状态浮窗

原则与组件见仓库根的 `DESIGN.md`;这里只写这个界面怎么由它们拼成。令牌名指 `DESIGN.md` 文件头里的令牌。

## 卡

- 浮在桌面上的小卡:第 1 层玻璃面(`components.glass-panel`,圆角 24),固定深色;留白按 `DESIGN.md`「Layout」里浮在桌面上的小卡那一档。
- 按内容决定大小,宽不超过主屏的 60%,底边离屏幕底 48pt。

## 内容

- 主文案是浮窗里的一句话(`components.floating-line`):那一句回复或提示。
- 等人放行时是放行的形态,见 `approval-card.md`。
- 收 Agent 音时玻璃卡旁浮出指点工具栏,见 `pointing-toolbar.md`。

## 动效

- 出现不加动画,直接出现;空闲后淡出是退场(`motion.surface-fade`)。
- 工具列表增减一行用状态切换(`motion.state-change`)。
- 不加布局动画:有测试盯着尺寸,加了会让它失效。
- 听写时声纹的跳动、思考时星芒的脉动、执行时齿轮的呼吸是符号动画,不改变任何尺寸。
