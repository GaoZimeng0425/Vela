# 18: 热键可自定义

**What to build:** 听写、Agent、免提三个热键不再写死(fn / ⌃⌥ / ⌘⌥Space),改为用户在设置窗口里录制的全局组合键(sindresorhus/KeyboardShortcuts,与 NemoNoise / NemoNotch 同一个库);不设默认,没录时菜单引导去设置。按住说话保留确认式按下与点按打断。

**Blocked by:** None (can start immediately)

**Status:** resolved

- [x] 三个热键用 KeyboardShortcuts 注册(Carbon 全局热键,独占、无需权限),不设初始组合
- [x] 按住手势纯逻辑:确认式按下 / 点按 / tick 迟到补确认 / 免提按下即切换;单测覆盖
- [x] 录制校验:三个热键不得重复(纯函数单测);与系统快捷键、菜单的冲突由库检查
- [x] 确认阈值存进用户默认值(0…600ms,缺省 150),设置里改即时生效;存储单测
- [x] 删除 CGEventTap 热键层(fn 双路去重、修饰键追踪、tap watchdog)、作废语义、「重启以启用热键」
- [x] ADR-0012 记录决策,ADR-0006 标为被取代
- [x] 松开丢了的兜底:下一次按下先补松开;改绑 / 清除组合时 `releaseAll`(单测覆盖)
- [x] 全量测试连跑 3 轮全绿(283)

## Comments

来源:用户真机反馈「按 fn 看到的不是 vela,而是微信听写,以后不用 fn 做快捷键了」,要求「可以在 setting 里自定义」。

过程(2026-10-19 → 20):
1. 先做了「只按修饰键」的绑定(默认 右⌘ / ⌃⌥,菜单里选预设,保留 CGEventTap)。用户试用后反馈「现在修改快捷键很差,我希望有 setting view」,并点名看 NemoNotch / NemoNoise 用的库。
2. 查明 KeyboardShortcuts 录不了纯修饰键;给出三选一(只按修饰键 + 自写录制控件 / 改用组合键 / 两者都支持),用户选**改用 KeyboardShortcuts 组合键**,免提也用它录,**三个都不设默认**。修饰键方案未提交,整体替换。
3. 设置窗口见 17。

后续可清理:Permissions 里 🌐键检测项已不展示(`menuOrder` 移除),检测代码与相关测试仍在,可整体删除。

2026-10-20 真机验证：三个热键录制后，按住听写、按住 Agent 都能正常出字(听写此前出不来字是收音转换的 bug,见 `e9f7718`,与热键无关);录重复组合会被拒绝。
