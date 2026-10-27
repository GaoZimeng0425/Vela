# ADR-0006:热键 = fn 双路监听 + ⌃⌥ 兜底 + ⌘⌥Space 免提,CGEventTap 自建

- 状态:已被 ADR-0012 取代(2026-10-20):热键改为用户在设置里录制的 KeyboardShortcuts 组合键,CGEventTap 热键层删除
- 关联:逆向报告 fn 机制;调研 `.scratch/voiceos-v1/research/`(目录已于 ab0dd99 删除,见 git 历史)(热键票)

## 背景

听写/Agent 两个模式各需要一个「按住说话」键。原版用 fn——但 fn 在 keyDown 通道(0xA0/0xB3/179 取决于机型)与 flagsChanged 通道(keycode 63)都可能冒出来,直接监听会双触发;且 fn 按键事件默认被系统吃掉弹出输入法切换。

## 决策

- **双路监听去重**:同时监听 flagsChanged(63)与 keyDown(0xB3/179),300ms 窗口内去重(原版机制)。
- **吞 fn 兜底**:要求用户在系统设置把「🌐键 → 无操作」(fn 吞键可靠性需开发时 spike 复验,社区证据冲突)。
- 三注册:**按住 fn 说话**(听写)/ **按住 ⌃⌥ 说话**(兜底,任何机器可用)/ **⌘⌥Space 免提切换**(Agent 模式免按住)。
- tap 由自建 CGEventTap 承载(ADR-0002 单进程):**固定 ad-hoc 签名、tap watchdog 重装、防自环**(吞掉自己注入的事件)、add­tive 模式只观察不拦截。

## 后果

- 正面:不依赖第三方热键库;与注入/手势共用 CGEvent 权限面。
- 负面:fn 通道机型差异 + 吞键依系统设置——首启动引导里显式检查并指路(Permissions 模块职责)。
