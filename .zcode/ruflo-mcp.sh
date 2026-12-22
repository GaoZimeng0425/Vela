#!/bin/sh
# ZCode 起 Ruflo 工具服务的启动脚本。.zcode/config.json 里只写 `command: /bin/sh` 加这一个参数,参数不含空格:
# ZCode 存回那个文件时会把含空格的参数按空格拆成多段,拆开后 `sh -c` 只执行第一段,服务起不来(2026-12-22 新机器实测)。
#
# 起的是与 .mcp.json 那边同一条 `ruflo mcp start`。多出来的两步都是为 ZCode 的环境:
# 1. 先挪到仓库主目录。ZCode 没有不自动启动的开关,会话开在工作树里也会起一份,而 Ruflo 的记忆库按进程所在目录找
#    (`.swarm/`),不挪的话开在工作树里的会话会把记忆写进工作树自己的库。「git 的公共目录」的上一层就是主检出;
#    仓库之外 git 找不到时原地不动。
# 2. PATH 上没有 node 时用 ZCode 自带的那个。`~/.bun/bin/ruflo` 的第一行是 `#!/usr/bin/env node`;ZCode 的服务进程
#    PATH 里只有系统目录,PATH 上没有 node 时它找不到就立刻退出。连接失败后 ZCode 会把这个服务标成停用并存回配置
#    (文件里出现 `enabled: false` 就是这个原因,`git checkout -- .zcode/config.json` 复原)。ZCode 自带的 node 在
#    `~/.zcode/server/releases/<版本>/runtime/node`,这里取修改时间最新的一份;它换了目录这里要跟着改。
set -eu

P="${ZCODE_PROJECT_DIR:-${CLAUDE_PROJECT_DIR:-.}}"
cd "$P" 2>/dev/null || true
G="$(git rev-parse --git-common-dir 2>/dev/null || true)"
[ -n "$G" ] && cd "$G/.." 2>/dev/null || true

if command -v node >/dev/null 2>&1; then
  exec "${HOME}/.bun/bin/ruflo" mcp start
fi

NODE="$(ls -t "$HOME"/.zcode/server/releases/*/runtime/node 2>/dev/null | head -n 1)"
[ -n "$NODE" ] || { echo "ruflo-mcp: PATH 上没有 node,也没找到 ZCode 自带的 node" >&2; exit 127; }
PATH="$(dirname "$NODE"):$PATH" exec "$NODE" "${HOME}/.bun/bin/ruflo" mcp start
