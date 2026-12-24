#!/usr/bin/env python3
"""找出改动牵连到的 Swift 测试 — 被 feat-test.sh 调用,不单独用。

编译器每次编译都会留下一份索引(谁在哪一行定义、哪个函数用到了谁)。这里读它:
改动的行 → 所在的函数 / 类型 → 沿「谁用到它」一路往外找 → 哪几条测试。

    affected-tests.py <worktree> <起点提交> <输出文件> <改动清单文件>

输出一行一批,制表符分开三列:
  testing  模块名  过滤用的正则(对着「模块.套件/测试()」匹配)
  xctest   模块名  XCTest 的类名,逗号隔开(老写法只认到类)
退出码:0 = 写好了;3 = 该全部跑(原因在标准错误);其他 = 出错,调用方同样全部跑。
只用系统自带的 python3(3.9)与 Xcode 自带的 libIndexStore,不装任何东西。跑完即止,时限由调用方套。

调用关系里看不出来的几种:
- 经协议、父类调用的:测试既走到了协议那个方法、又用到了这个实现所在的类型,才算;
- 实现系统协议的(界面的 body 之类)、没有任何地方直接用到的成员:用到这个类型就算;
- 属性:读它的、新建这个类型的都算(初始值在新建时算出来);
- 能编解码、能列举全部、带原始值的类型:改一个属性或枚举项就算改了整个类型(编译器自动生成的代码不进索引);
- 直接读仓库里文件的测试(源码里用 #filePath 定位仓库的):每次都跑。同一行末尾写了「feat-test 读:目录 目录…」的,
  只在改动落在这些路径下时才因此跑(用到的代码改了,照常按调用关系挑中);
- 删掉的声明:这份文件里的、同名的都算改了(重载、协议的默认实现、编译器自动生成的会顶上来);
- 改了签名的函数:同名的都算改了(原来的调用可能换到另一个上);写在声明上面的标注、多行的 @Test 参数表,算到下面那个声明;
- 给系统类型加的实现:看不出谁用了这个系统类型,走到协议那个方法的都算;没有任何地方直接用到的,全部跑;
- 影响全局的文件(Package.swift 等)、索引缺失或比源码旧:全部跑。
"""
import collections
import os
import re
import subprocess
import sys

sys.dont_write_bytecode = True
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from swift_index import (ACCESSOR_OF, BASE_OF, CALLED_BY, CHILD_OF, CONTAINED_BY, DEF, EXTENDED_BY,  # noqa: E402
                         IMPLICIT, OVERRIDE_OF, REF, SYNTHESIZED, RunAll, read_index)

TYPES = {5, 6, 7, 8, 9}  # 枚举、结构体、类、协议、扩展
FUNCTION, ENUM_CASE, PROPERTY, INITIALIZER, DEINITIALIZER, PARAMETER = 12, 15, 19, 22, 23, 25
METHODS = {16, 17, 18}  # 实例的、class 的、static 的
# 改了就全部跑:依赖、模块划分变了,逐个函数的关系说明不了问题
GLOBAL_FILES = {"Package.swift", "Package.resolved"}
DECLARATION = re.compile(
    r"(?<![.\w])(?:(?:(?:static|class)\s+)?(func|class|struct|enum|actor|protocol|extension|typealias|associatedtype|case|let|var)\s+`?([-+*/%=<>!&|^~?]+|[^\s(<:={`]+)"
    r"|(init|deinit|subscript)\b)")
XCTEST_CLASS = re.compile(r"class\s+(\w+)\s*:\s*XCTestCase")
READS_REPO = re.compile(r"URL\((?:fileURLWithPath|filePath):\s*#filePath(?:.*feat-test 读:(.*))?")


# ── 谁用到了谁 ──

class Graph:
    def __init__(self, files):
        self.parent, self.kind, self.name = {}, {}, {}
        self.extension_of = {}
        self.definitions = collections.defaultdict(list)  # 文件 → [(行, 符号)],只含写在源码里的
        self.defined_in = collections.defaultdict(set)
        self.users = collections.defaultdict(set)  # 符号 → 直接用到它的
        self.dispatch = collections.defaultdict(set)  # 实现 → {(协议或父类里的那个, 实现所在的类型)}
        self.synthesized, self.implicit, overrides = set(), set(), []
        for path, (_, _, items) in files.items():
            for line, _, usr, name, kind, roles, relations in items:
                for role, other in relations:
                    if role & EXTENDED_BY:
                        self.extension_of[other] = usr
                    if role & BASE_OF and usr in SYNTHESIZED:
                        self.synthesized.add(other)
                    if role & OVERRIDE_OF:  # 实现写在扩展里、协议声明在别处的,记在引用上而不是定义上
                        overrides.append((usr, other))
                if roles & DEF:
                    self.define(path, line, usr, name, kind, roles, relations)
        for path, (_, _, items) in files.items():
            self.add_references(path, items)
        for usr, base in overrides:
            if usr not in self.defined_in:
                continue
            owner = self.owner(usr)
            if base in self.defined_in and owner in self.defined_in:
                self.dispatch[self.whole(usr)].add((self.whole(base), owner))
            elif base in self.defined_in:
                self.uses(base, usr)
            else:
                self.uses(owner, usr)
        self.synthesized = {self.whole(usr) for usr in self.synthesized}
        self.add_unnamed_uses()

    def define(self, path, line, usr, name, kind, roles, relations):
        self.defined_in[usr].add(path)
        self.name[usr], self.kind[usr] = name, kind
        if roles & IMPLICIT:
            self.implicit.add(usr)
        elif not name.startswith("$"):  # 宏展开出来的,行号落在写宏的那一行
            self.definitions[path].append((line, usr))
        for role, other in relations:
            if role & (CHILD_OF | ACCESSOR_OF):
                self.parent[usr] = other

    def add_unnamed_uses(self):
        """没有点名、却用到了的"""
        initializers = collections.defaultdict(list)
        for usr, kind in self.kind.items():
            if kind == INITIALIZER:
                initializers[self.owner(usr)].append(usr)
        for usr in list(self.defined_in):
            owner = self.owner(usr)
            if not owner:
                continue
            if self.name[usr].startswith(("getter:", "setter:")):
                self.uses(owner, usr)
                self.uses(usr, owner)
                continue
            if self.kind[usr] == PROPERTY:  # 属性的初始值在新建时算出来,没人读它也会执行
                for user in initializers.get(owner) or [owner]:
                    self.uses(user, usr)
            if owner in self.synthesized and self.kind[usr] in (PROPERTY, ENUM_CASE):
                self.uses(owner, usr)
            elif self.in_tests(usr):
                # 套件的存储属性、init、deinit 每条测试都会跑一遍;测试函数自己没人点名用到,不能因此算到整个套件头上
                if self.kind[usr] in (PROPERTY, INITIALIZER, DEINITIALIZER) or self.kind[usr] not in METHODS and not self.users.get(usr):
                    self.uses(owner, usr)
            elif not self.users.get(usr):
                self.uses(owner, usr)

    def in_tests(self, usr):
        return any(path.startswith("Tests/") for path in self.defined_in.get(usr, ()))

    def add_references(self, path, items):
        definitions, position, enclosing = self.definitions[path], 0, None
        for line, _, usr, _, _, roles, relations in items:
            while position < len(definitions) and definitions[position][0] <= line:
                enclosing = definitions[position][1]
                position += 1
            if not roles & REF or usr not in self.defined_in:
                continue
            containers = [other for role, other in relations if role & (CONTAINED_BY | CALLED_BY)]
            for container in containers or [enclosing]:
                self.uses(container, usr)

    def uses(self, user, used):
        user, used = self.whole(user), self.whole(used)
        if user and used and user != used:
            self.users[used].add(user)

    def whole(self, usr):
        """扩展算在它扩展的类型上"""
        return self.extension_of.get(usr, usr)

    def owner(self, usr):
        return self.whole(self.parent.get(usr))

    def tests(self, files):
        """测试模块里每个函数都当作候选(不是测试的,过滤时自然匹配不上):[(符号, 模块, 外层类型的名字)]"""
        found = []
        for usr, paths in self.defined_in.items():
            path = next(iter(paths))
            name = self.name[usr]
            if not path.startswith("Tests/") or usr in self.implicit or self.kind[usr] not in METHODS | {FUNCTION}:
                continue
            if name.endswith(")") and not name.startswith(("$", "getter:", "setter:")):
                found.append((usr, files[path][1], self.enclosing_types(usr)))
        return found

    def enclosing_types(self, usr):
        found, owner = [], self.owner(usr)
        while owner and len(found) < 20:
            found.insert(0, owner)
            owner = self.owner(owner)
        return found

    def reach(self, tests):
        """每个符号有哪几条测试走得到,用二进制位表示。从测试出发往里推,推到不再变为止"""
        mask, uses = collections.defaultdict(int), collections.defaultdict(list)
        for position, (usr, _, types) in enumerate(tests):
            for symbol in [usr] + types:  # 套件本身变了:里面的每一条都算
                mask[symbol] |= 1 << position
        for used, users in self.users.items():
            for user in users:
                uses[user].append(used)
        by_base, by_type = collections.defaultdict(list), collections.defaultdict(list)
        for usr, pairs in self.dispatch.items():
            for base, owner in pairs:
                by_base[base].append((usr, owner))
                by_type[owner].append((usr, base))
        queue = collections.deque(mask)
        waiting = set(queue)

        def add(symbol, bits):
            if bits & ~mask[symbol]:
                mask[symbol] |= bits
                if symbol not in waiting:
                    waiting.add(symbol)
                    queue.append(symbol)

        while queue:
            symbol = queue.popleft()
            waiting.discard(symbol)
            bits = mask[symbol]
            for used in uses.get(symbol, ()):
                add(used, bits)
            for usr, other in by_base.get(symbol, []) + by_type.get(symbol, []):
                add(usr, bits & mask[other])
        return mask

    def at(self, path, line):
        """这一行改了,算哪些符号改了:这一行上定义的;没有就是它所在的那一个,连同外层的函数、属性"""
        definitions = self.definitions[path]
        here = {usr for defined, usr in definitions if defined == line}
        if not here:
            before = [usr for defined, usr in definitions if defined < line]
            here = set(before[-1:])
        found = set()
        for usr in here:
            found.add(self.whole(usr))
            while self.kind.get(usr) not in TYPES and self.parent.get(usr):
                usr = self.parent[usr]
                if self.kind.get(usr) not in TYPES:
                    found.add(usr)
        return found

    def before(self, path, line):
        """这一行或它前面最近的一个定义在哪一行(参数不算);没有就是 0"""
        lines = [defined for defined, usr in self.definitions[path] if defined <= line and self.kind[usr] != PARAMETER]
        return max(lines, default=0)

    def after(self, path, line):
        """这一行之后的第一个定义"""
        following = [(defined, usr) for defined, usr in self.definitions[path] if defined > line]
        return {self.whole(usr) for defined, usr in following if defined == following[0][0]}

    def innermost_is_type(self, path, line):
        return any(defined == line and self.kind[usr] in TYPES for defined, usr in self.definitions[path])

    def unseen(self, usr):
        """给系统类型加的、没有任何地方直接用到的:说不清谁会走到它"""
        owner = self.owner(usr)
        return owner and owner not in self.defined_in and not self.users[usr] & self.defined_in.keys()


# ── 改了哪些 ──

class Change:
    def __init__(self):
        self.hunks, self.deleted = [], False  # 每一块:(新的行号, 删掉的行, 是不是只删没加);只删没加的,行号是它前面那一行


def git(root, *arguments):
    done = subprocess.run(["git", "-c", "core.quotePath=false", "-C", root] + list(arguments),
                          capture_output=True, text=True, errors="replace", timeout=60)
    if done.returncode != 0:
        raise RunAll("git %s 出错:%s" % (arguments[0], done.stderr.strip()[:200]))
    return done.stdout


def changes(root, base):
    """相对起点改了什么(连同还没提交的)"""
    found, current, line, old = {}, None, 0, ""
    out = git(root, "diff", "--no-renames", "--no-color", "--no-ext-diff", "--src-prefix=a/", "--dst-prefix=b/", "-U0", base, "--")
    in_header = False
    for row in out.split("\n"):
        if row.startswith("diff --git "):
            in_header, current = True, None
            old = ""
        elif in_header and row.startswith("--- "):
            old = row[6:].rstrip("\t")
        elif in_header and row.startswith("+++ "):
            path = row[6:].rstrip("\t")
            deleted = row == "+++ /dev/null"
            current = found.setdefault(old if deleted else path, Change())
            current.deleted = deleted
        elif row.startswith("@@ "):
            in_header = False
            start = re.match(r"@@ -\S+ \+(\d+)(?:,(\d+))?", row)
            line = int(start.group(1))
            count = int(start.group(2) or 1)
            current.hunks.append((list(range(line, line + max(count, 1))), [], count == 0))
        elif not in_header and current and row.startswith("-"):
            current.hunks[-1][1].append(row[1:])
    # 没有内容行的改动(二进制、只改权限)与没跟踪的新文件
    for path in git(root, "diff", "--no-renames", "--name-only", base, "--").splitlines():
        found.setdefault(path, Change())
    for path in git(root, "ls-files", "--others", "--exclude-standard").splitlines():
        found[path] = Change()
        if path.endswith(".swift"):
            with open(os.path.join(root, path), errors="replace") as handle:
                found[path].hunks = [(list(range(1, len(handle.read().split("\n")) + 1)), [], False)]
    return found


def is_quiet(row):
    return not row.strip() or row.strip().startswith("//")


def string_lines(rows):
    """多行字符串占着的行:里面的空行、// 开头的也是内容"""
    found, inside = set(), False
    for number, row in enumerate(rows, 1):
        if inside:
            found.add(number)
        if row.count('"""') % 2:
            inside = not inside
    return found


def indent(row):
    return len(row) - len(row.lstrip())


def declarations(rows):
    """这几行里声明了哪些:[(名字, 关键字, 那一行)]"""
    return [(nameless or name, keyword, row) for row in rows if not is_quiet(row)
            for keyword, name, nameless in DECLARATION.findall(row)]


def signature(row):
    return row.split("{")[0].strip()


def is_conditional(row):
    return row.strip().startswith(("#if", "#else", "#endif"))


def seeds_of(graph, root, path, change, by_name):
    """这个文件的改动落在哪些符号上"""
    rows, seeds = [], set()
    if not change.deleted:
        with open(os.path.join(root, path), errors="replace") as handle:
            rows = handle.read().split("\n")
    in_string, whole_file = string_lines(rows), {graph.whole(usr) for _, usr in graph.definitions[path]}
    for lines, removed, only_removed in change.hunks:
        fresh = [(line, rows[line - 1].strip()) for line in lines if 0 < line <= len(rows)]
        if all(map(is_quiet, removed)) and not in_string.intersection(lines):  # 空行、注释改了不影响行为
            fresh = [] if only_removed else [(line, row) for line, row in fresh if not is_quiet(row)]
        for line, row in fresh:
            if row.startswith("import ") and line not in in_string:
                continue
            found = graph.at(path, line)
            previous = graph.before(path, line)
            # 写在声明上面的标注(@MainActor、多行的 @Test 参数表):从 @ 开头那一行起,都算到下一个声明上
            if any(each.strip().startswith("@") for each in rows[previous:line]):
                found = found | graph.after(path, line)
            # 条件编译、说不清在哪(包括系统类型的扩展那一行,那个类型不是这里定义的):整份文件
            seeds |= whole_file if is_conditional(row) or not found & graph.defined_in.keys() else found
        if any(map(is_conditional, removed)):
            seeds |= whole_file
        if only_removed and any(row.strip().startswith("@") for row in removed):  # 删掉了声明上面的标注
            seeds |= graph.after(path, lines[0])
        # 删掉的声明。比前一个定义缩进得深、中间也没有退回来过的,是函数里的局部变量,不算
        previous = graph.before(path, lines[0]) if lines else 0
        inside = previous and graph.innermost_is_type(path, previous)
        depth = indent(rows[previous - 1]) if previous and not inside else None
        if depth is not None and any(row.strip() and indent(row) <= depth for row in rows[previous:lines[0]]):
            depth = None
        kept = [] if only_removed else declarations(rows[line - 1] for line in lines if 0 < line <= len(rows))
        for name, keyword, row in declarations(removed):
            if depth is not None and indent(row) > depth:
                continue
            same = [each for each in kept if each[0] == name]
            exact = [each for each in same if signature(each[2]) == signature(row)]
            if same:
                kept.remove((exact or same)[0])
            else:
                seeds |= whole_file
            if not exact and keyword and (keyword not in ("let", "var") or "{" in row):  # 签名改了,同名的也会顶上来
                seeds |= by_name.get(name, set())
    return seeds


# ── 挑测试 ──

def select(root, changed):
    """[(testing 或 xctest, 模块, 过滤)]"""
    for path in sorted(changed):
        if path in GLOBAL_FILES:
            raise RunAll("动了 %s" % path)
    files = read_index(root)
    graph = Graph(files)
    by_name = collections.defaultdict(set)
    for usr, name in graph.name.items():
        by_name[name.split("(")[0]].add(graph.whole(usr))

    seeds = set()
    for path, change in changed.items():
        if not path.endswith(".swift") or not path.startswith(("Sources/", "Tests/")):
            continue
        if not change.deleted:
            if path not in files:
                raise RunAll("索引里没有 %s" % path)
            if files[path][0] < os.stat(os.path.join(root, path)).st_mtime:
                raise RunAll("%s 的索引比源码旧" % path)
        seeds |= seeds_of(graph, root, path, change, by_name)
    if any(map(graph.unseen, seeds)):
        raise RunAll("改了给系统类型加的、没有地方直接用到的代码")
    old_style = set()
    for path in files:
        if path.startswith("Tests/"):
            with open(os.path.join(root, path), errors="replace") as handle:
                for number, row in enumerate(handle, 1):
                    old_style.update(XCTEST_CLASS.findall(row))
                    reads = READS_REPO.search(row)
                    if reads and (not reads.group(1) or any(each.startswith(tuple(reads.group(1).split())) for each in changed)):
                        seeds |= graph.at(path, number)

    tests = graph.tests(files)
    mask, chosen = graph.reach(tests), 0
    for seed in seeds:
        chosen |= mask.get(seed, 0)
    modules = collections.defaultdict(lambda: collections.defaultdict(set))
    for position, (usr, module, types) in enumerate(tests):
        if chosen >> position & 1:
            suite = "/".join(graph.name[each] for each in types)
            modules[module][suite].add(graph.name[usr].split("(")[0])
    chosen = []
    for module, suites in sorted(modules.items()):
        classes = sorted(old_style & set(suites))
        if classes:
            chosen.append(("xctest", module, ",".join(classes)))
        suites = {suite: names for suite, names in suites.items() if suite not in old_style}
        if suites:
            chosen.append(("testing", module, pattern(module, suites)))
    return chosen


def pattern(module, suites):
    parts = []
    for suite, functions in sorted(suites.items()):
        names = "(%s)\\(" % "|".join(re.escape(name) for name in sorted(functions))
        parts.append(re.escape(suite) + "/" + names if suite else names)
    return "^%s\\.(%s)" % (re.escape(module), "|".join(parts))


def main():
    if len(sys.argv) != 5:
        print(__doc__, file=sys.stderr)
        return 2
    root = os.path.realpath(sys.argv[1])
    try:
        changed = changes(root, sys.argv[2])
        with open(sys.argv[4], "w") as handle:
            handle.write("\n".join(sorted(changed)))
        chosen = select(root, changed)
    except RunAll as reason:
        print(reason, file=sys.stderr)
        return 3
    with open(sys.argv[3], "w") as handle:
        for row in chosen:
            handle.write("\t".join(row) + "\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())
