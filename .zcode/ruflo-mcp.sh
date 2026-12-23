#!/bin/sh
# ZCode 起 Ruflo 工具服务的启动脚本。.zcode/config.json 里只写 `command: /bin/sh` 加这一个参数,参数不含空格:
# 2026-12-22 新机器上两次看到 ZCode 把那个文件存回时,把含空格的参数按空格拆成了多段,拆开后 `sh -c` 只执行第一段,
# 服务起不来;那个服务还被标成停用,之后新开的会话里没有 Ruflo 的工具(什么触发了存回没抓到)。
# `git checkout -- .zcode/config.json` 复原,新开会话生效。
#
# 起的是与 .mcp.json 那边同一条 `ruflo mcp start`。多出来的两步都是为 ZCode 的环境:
# 1. 先挪到仓库主目录。ZCode 没有不自动启动的开关,会话开在工作树里也会起一份,而 Ruflo 的记忆库按进程所在目录找
#    (`.swarm/`),不挪的话开在工作树里的会话会把记忆写进工作树自己的库。「git 的公共目录」的上一层就是主检出;
#    仓库之外 git 找不到时原地不动。
# 2. PATH 上没有 node 时用 ZCode 自带的那个。`~/.bun/bin/ruflo` 的第一行是 `#!/usr/bin/env node`。ZCode 起服务时
#    PATH 里只有系统目录;读它 4.2.1 的程序包,PATH 上没有 node 时它会把自带 node 的目录放到 PATH 最前面,这里不依赖
#    那一步、自己补上。ZCode 自带的 node 在 `~/.zcode/server/releases/<版本>/runtime/node`,这里取修改时间最新的一份;
#    它换了目录这里要跟着改。
#
# 能活多久:脚本自己不等待、不重试,走到最后一行脚本就不在了,换成 Ruflo 的服务进程本身;它什么时候停由 ZCode 那头的
# 连接决定(没验过 ZCode 在会话结束时怎么停它),不归这个脚本管。
set -eu

P="${ZCODE_PROJECT_DIR:-${CLAUDE_PROJECT_DIR:-.}}"
cd "$P" 2>/dev/null || echo "ruflo-mcp: 进不去项目目录 $P,按当前目录起" >&2
G="$(git rev-parse --git-common-dir 2>/dev/null || true)"
[ -n "$G" ] && cd "$G/.." 2>/dev/null || true

if command -v node >/dev/null 2>&1; then
  exec "${HOME}/.bun/bin/ruflo" mcp start
fi

NODE="$(ls -t "$HOME"/.zcode/server/releases/*/runtime/node 2>/dev/null | head -n 1)"
[ -n "$NODE" ] || { echo "ruflo-mcp: PATH 上没有 node,也没找到 ZCode 自带的 node" >&2; exit 127; }
PATH="$(dirname "$NODE"):$PATH" exec "$NODE" "${HOME}/.bun/bin/ruflo" mcp start
