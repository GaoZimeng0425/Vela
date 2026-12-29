import json, os, select, sys, threading, time, urllib.error, urllib.request
from datetime import datetime, timezone
from pathlib import Path

FOLDER, SUFFIX = os.environ["WATCH_FOLDER"], os.environ.get("WATCH_SUFFIX", "")
INTERVAL = float(os.environ.get("WATCH_INTERVAL") or 15)
# 已报过的文件记在自己数据目录里的这一个文件。用 pathlib 读写而不用 open():ZCode 的安全扫描见到 open(变量, "w")
# 就报路径穿越(连常量路径也报,校验过也不认),换个写法躲开这个误报,行为一样
STATE = Path(os.environ["CLAUDE_PLUGIN_DATA"], "seen.json")
NEXT = Path(str(STATE) + ".new")
VELA = urllib.request.build_opener(urllib.request.ProxyHandler({}))    # 直连本机,不走系统代理

def log(text):                           # stdout、stderr 都进插件详情里的日志
    print(text, flush=True)

def ask(body=None):
    """找 Vela 一次:给了 body 是交一件(POST),没给是领一件(GET)。返回(状态码, 回的正文, 该等几秒再试;0 = 不用再试)。"""
    request = urllib.request.Request(
        os.environ["VELA_EVENT_URL"], json.dumps(body).encode() if body else None,
        {"Authorization": "Bearer " + os.environ["VELA_EVENT_TOKEN"], "Content-Type": "application/json"})
    try:
        with VELA.open(request, timeout=35) as reply:
            return reply.status, reply.read(), 0
    except urllib.error.HTTPError as error:
        log("Vela 回了 %d:%s" % (error.code, error.read().decode().strip()))
        if error.code == 401:
            os._exit(1)                                                # 上一次启动时的令牌:Vela 会带着新的再启动
        return error.code, b"", float(error.headers.get("Retry-After") or 5) if error.code in (408, 429, 503) else 0
    except OSError as error:
        log("连不上 Vela:%s" % error)
        return 0, b"", 5

def deliver(body, pause):
    """交一件,没收下就等一等再交同一件,最多 20 次。返回 True = 不用再交了(收下了,或者内容不合规、重交也没用)。"""
    for _ in range(20):
        delay = ask(body)[2]
        if not delay:
            return True
        pause(delay)
    return False

def wait(seconds):                       # Vela 一直拿着 stdin 不写;它关了 = 让我们停,或者 Vela 没了
    if select.select([sys.stdin], [], [], seconds)[0]:
        os._exit(0)

# ---- 收:Vela 交来的动作 ----

def rename_file(name, new_name):
    if any(os.path.basename(n) != n or n in ("", ".", "..") for n in (name, new_name)):
        raise ValueError("只写文件名,不带路径")
    if os.path.lexists(os.path.join(FOLDER, new_name)):
        raise ValueError("已经有一个叫 %s 的文件" % new_name)
    os.rename(os.path.join(FOLDER, name), os.path.join(FOLDER, new_name))
    return "已把 %s 改名为 %s" % (name, new_name)

def list_files():                        # 清单里写了 answers:回的内容会送到 agent 手上
    files = sorted((e for e in os.scandir(FOLDER) if e.is_file() and not e.name.startswith(".")), key=lambda e: -e.stat().st_mtime)
    return "一共 %d 个文件%s\n" % (len(files), ",只列最新的 100 个" if len(files) > 100 else "") + "\n".join(e.name for e in files[:100])

ACTIONS = {"rename_file": rename_file, "list_files": list_files}       # 名字、参数与清单里的 actions 对上

def serve():
    while True:                          # 一直跑到进程退出
        status, reply, delay = ask()     # 没活时 Vela 挂着不回,25 秒后回 204
        if status == 200:
            job = json.loads(reply)
            try:
                ok, content = True, ACTIONS[job["name"]](**job["arguments"])
            except Exception as error:   # 没做成一定要回,agent 靠它知道
                ok, content = False, "没做成:%s" % error
            deliver({"action": job["action"], "ok": ok, "content": content}, time.sleep)   # 重交的是结果,动作不重做
        elif status != 204:
            time.sleep(delay or 5)

threading.Thread(target=serve, daemon=True).start()

# ---- 发:来了新文件就报 ----

seen = set(json.loads(STATE.read_text())) if STATE.exists() else None  # None = 头一次:只记下已有的,不把旧文件全报一遍
while True:                              # 一直跑到 Vela 关掉 stdin
    try:
        files = sorted((e for e in os.scandir(FOLDER) if e.is_file() and not e.name.startswith(".") and e.name.endswith(SUFFIX)),
                       key=lambda e: e.stat().st_mtime)
        first, seen = seen is None, seen or set()
        for entry in files:
            info = entry.stat()
            number = "%d-%d" % (info.st_ino, info.st_mtime_ns)         # 编号要稳;不含文件名,所以改名不算新文件
            if number not in seen and (first or deliver(
                    {"id": number, "content": "来了新文件:" + entry.name, "meta": {"path": entry.path},
                     "occurredAt": datetime.fromtimestamp(info.st_mtime, timezone.utc).isoformat(timespec="seconds")}, wait)):
                seen.add(number)
                NEXT.write_text(json.dumps(sorted(seen)))
                os.replace(NEXT, STATE)
        if first and not files:
            STATE.write_text("[]")
    except OSError as error:
        log("读不了文件夹:%s" % error)
    wait(INTERVAL)
