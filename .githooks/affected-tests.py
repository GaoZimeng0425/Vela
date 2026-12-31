#!/usr/bin/env python3
"""找出改动牵连到的 Swift 测试 — 被 feat-test.sh 调用,不单独用。

编译器每次编译都会留下一份索引(谁在哪一行定义、哪个函数用到了谁)。这里读它:
改动的行 → 所在的函数 / 类型 → 沿「谁用到它」一路往外找 → 哪几条测试。

    affected-tests.py <worktree> <起点提交> <输出文件> <改动清单文件>

输出一行一批,制表符分开三列:
  testing  模块名  过滤用的正则(对着「模块.套件/测试()」匹配)
  xctest   模块名  XCTest 的类名,逗号隔开(老写法只认到类)
退出码:0 = 写好了(标准错误写一行「改动不牵连任何测试」时输出为空,调用方不跑);3 = 该全部跑(原因在标准错误);其他 = 出错,调用方同样全部跑。
只用系统自带的 python3(3.9)与 Xcode 自带的 libIndexStore,不装任何东西。跑完即止,时限由调用方套。

调用关系里看不出来的几种:
- 经协议、父类调用的:测试既走到了协议那个方法、又用到了这个实现所在的类型,才算;
- 实现系统协议的(界面的 body 之类)、没有任何地方直接用到的成员:用到这个类型就算;
- 属性:读它的、新建这个类型的都算(初始值在新建时算出来);
- 能编解码、能列举全部、带原始值的类型:改一个属性或枚举项就算改了整个类型(编译器自动生成的代码不进索引);
- 直接读仓库里文件的测试(源码里用 #filePath 定位仓库的):每次都跑。同一行末尾写了「feat-test 读:目录 目录…」的,
  只在改动落在这些路径下时才因此跑(用到的代码改了,照常按调用关系挑中);
- 删掉的声明:这份文件里的都算改了(编译器自动生成的会顶上来),外加下一条;
- 删掉的、改了签名的:原来的调用会换到同名的另一个上(重载、协议的默认实现)。点名用着同名的那些地方算改了,
  只看得见这份文件的才算(private 的只有这份文件里的);经协议调用的,走到那个方法、又用到这个类型才算;写在声明上面的标注、多行的 @Test 参数表,算到下面那个声明;
- 给系统类型加的实现:看不出谁用了这个系统类型,走到协议那个方法的都算;没有任何地方直接用到的,全部跑;
- 自己写的全局函数与系统的同名(比如 min),删掉后调用会悄悄换到系统的:看不出来,不会因此挑中;
- 影响全局的文件、索引缺失或比源码旧:全部跑。影响全局的文件只有 Package.resolved(依赖解析到的版本变了);
  Package.swift 不算,清单写错了编译自己会红,新加进来的代码照常按调用关系挑。
"""
import collections
import os
import re
import subprocess
import sys

sys.dont_write_bytecode = True
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from swift_graph import TYPES, Graph  # noqa: E402
from swift_index import RunAll, read_index  # noqa: E402

# 改了就全部跑:依赖解析到的版本变了,逐个函数的关系说明不了问题。
# Package.swift 不算:清单写错了编译自己会红,加进来的新代码只有显式用它的文件受影响,那些改动照常按调用关系挑。
GLOBAL_FILES = {"Package.resolved"}
DECLARATION = re.compile(
    r"(?<![.\w])(?:(?:(?:static|class)\s+)?(func|class|struct|enum|actor|protocol|extension|typealias|associatedtype|case|let|var)\s+`?([-+*/%=<>!&|^~?]+|[^\s(<:={`]+)"
    r"|(init|deinit|subscript)\b)")
# 语句里带出来的 let / var(guard let、if let、case let…)是局部的,外面用不到
STATEMENT = re.compile(r"\s*(?:\}\s*)?(?:else\s+)?(?:guard|if|while|for|switch|case|catch|return)\b")
HIDDEN = re.compile(r"\b(?:file)?private\s+(?:@?\w+(?:\([^)]*\))?\s+)*$")  # 紧挨着声明关键字的修饰词里有;private(set) 不算
STRING = re.compile(r'"(?:\\.|[^"\\])*"')
CONTINUED = ("->", "where", "{", "async", "throws", "rethrows")  # 签名换行接着写的开头
IMPORT = re.compile(r"\s*(?:@\w+(?:\([^)]*\))?\s+)*(?:(?:public|package|internal|private|fileprivate)\s+)?"
                    r"import\s+(?:(?:struct|class|enum|protocol|func|var|let|typealias)\s+)?(\w+)")
XCTEST_CLASS = re.compile(r"class\s+(\w+)\s*:\s*XCTestCase")
READS_REPO = re.compile(r"URL\((?:fileURLWithPath|filePath):\s*#filePath(?:.*feat-test 读:(.*))?")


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


Declared = collections.namedtuple("Declared", "name keyword row hidden")


def declarations(rows):
    """连着的几行里声明了哪些。比函数、属性缩进得深的,是写在它里面的局部,外面用不到,不算"""
    found, body = [], None
    for row in rows:
        if is_quiet(row) or body is not None and indent(row) > body:
            continue
        body, here = None, list(DECLARATION.finditer(row))
        for each in here:
            keyword, name, nameless = each.group(1) or "", each.group(2), each.group(3)
            if keyword == "extension":  # Outer.Inner 只看最后一段
                name = name.split(".")[-1]
            if keyword not in ("let", "var") or not STATEMENT.match(row):
                found.append(Declared(nameless or name, keyword, row, bool(HIDDEN.search(row[:each.start()]))))
        if here and here[0].group(1) in ("func", "let", "var", None):
            body = indent(row)
    return found


def signature(rows):
    """从声明那一行起、到函数体的 { 为止(括号里、字符串里的不算):(签名的字面, 占几行)"""
    depth, text, count, rows = 0, [], 0, rows[:80]
    in_string = string_lines(rows)
    for count, row in enumerate(rows, 1):
        if count in in_string:  # 默认值是多行字符串:里面的括号不算,只看收尾的引号后面
            row = "_" * (row.rfind('"""') + 3) + row[row.rfind('"""') + 3:] if '"""' in row else ""
        bare = STRING.sub(lambda found: "_" * len(found.group()), row).split("//")[0]
        for column, character in enumerate(bare):
            depth += (character in "([") - (character in ")]")
            if character == "{" and depth <= 0:
                return " ".join(text + [row[:column].strip()]), count
        text.append(row[:len(bare)].strip())
        following = next((each.strip() for each in rows[count:] if not is_quiet(each)), "")
        open_ended = text[-1].endswith((",", "<", "=", ":", "&", "->", "where"))
        if depth <= 0 and not is_quiet(row) and count not in in_string and not following.startswith(CONTINUED) and not open_ended:
            break
    return " ".join(text), count


def is_conditional(row):
    return row.strip().startswith(("#if", "#else", "#endif"))


class Sources:
    """要从源码的字面上看的几样,一遍读完"""

    def __init__(self, root, files):
        direct, modules = collections.defaultdict(set), {module for _, module, _ in files.values()}
        self.with_tests, self.old_style, self.readers = set(), set(), []  # 有测试的模块;XCTest 的类;读仓库文件的(文件, 行, 读哪些)
        for path, (_, module, _) in files.items():
            with open(os.path.join(root, path), errors="replace") as handle:
                for number, row in enumerate(handle, 1):
                    found = "import " in row and IMPORT.match(row)
                    if found and found.group(1) in modules:
                        direct[module].add(found.group(1))
                    if path.startswith("Tests/"):
                        self.read_test(path, module, number, row)
        self.sees = {}  # 模块 → 它看得见的模块:自己、import 的,连同间接的
        for module in modules:
            self.sees[module], waiting = {module}, [module]
            while waiting:
                fresh = direct[waiting.pop()] - self.sees[module]
                self.sees[module] |= fresh
                waiting += fresh

    def read_test(self, path, module, number, row):
        classes, reads = XCTEST_CLASS.findall(row), READS_REPO.search(row)
        self.old_style.update(classes)
        if classes or "@Test" in row and not is_quiet(row):
            self.with_tests.add(module)
        if reads:
            self.readers.append((path, number, reads.group(1)))


def seeds_of(graph, root, path, change):
    """这个文件的改动落在哪些符号上"""
    rows, seeds = [], set()
    if not change.deleted:
        with open(os.path.join(root, path), errors="replace") as handle:
            rows = handle.read().split("\n")
    in_string, whole_file = string_lines(rows), {graph.whole(usr) for _, usr in graph.definitions[path]}
    owners = {graph.whole(usr) for _, usr in graph.definitions[path] if graph.kind[usr] in TYPES}
    for _, removed, _ in change.hunks:  # 整段删掉的扩展:它扩展的类型不一定还在这份文件里
        for gone in declarations(removed):
            if gone.keyword == "extension":
                owners |= graph.types_named(gone.name)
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
        # 签名写成好几行、改的不是头一行:头一行没变,也一样会换人
        first = graph.before(path, lines[0]) if lines else 0
        if first and first <= lines[0] < first + signature(rows[first - 1:])[1] - only_removed and (fresh or not all(map(is_quiet, removed))):
            for each in declarations([rows[first - 1]]):
                if (first < lines[0] + only_removed or removed and len(lines) > 1) and each.keyword in ("func", ""):
                    seeds |= graph.replaced(each.name, path, each.hidden, owners)
        # 删掉的声明。比前一个定义缩进得深的,是那个函数里的局部变量,不算,直到退回来为止
        inside = first and graph.innermost_is_type(path, first)
        depth = indent(rows[first - 1]) if first and not inside else None
        if depth is not None and not any(row.strip() and indent(row) <= depth for row in rows[first:lines[0]]):
            back = [number for number, row in enumerate(removed) if row.strip() and indent(row) <= depth]
            removed = removed[back[0]:] if back else []
        kept = [] if only_removed else declarations(rows[line - 1] for line in lines if 0 < line <= len(rows))
        for gone in declarations(removed):
            same = [each for each in kept if each.name == gone.name and indent(each.row) == indent(gone.row)]
            exact = [each for each in same if signature([each.row]) == signature([gone.row])]
            if same:
                kept.remove((exact or same)[0])
            else:
                seeds |= whole_file
            if gone.keyword == "extension" and not exact:
                seeds |= graph.types_named(gone.name)
            elif not exact and (gone.keyword not in ("let", "var") or "{" in gone.row):  # 删了、签名改了,同名的会顶上来
                seeds |= graph.replaced(gone.name, path, gone.hidden, owners)
    return seeds


# ── 挑测试 ──

def select(root, changed):
    """[(testing 或 xctest, 模块, 过滤)]"""
    for path in sorted(changed):
        if path in GLOBAL_FILES:
            raise RunAll("动了 %s" % path)
    files = read_index(root)
    sources = Sources(root, files)
    graph = Graph(files, sources.sees)
    tested = set().union(*(sources.sees[module] for module in sources.with_tests))

    seeds = []  # (改了的符号, 改动在哪个模块):看不见这个模块的测试不受影响
    for path, change in changed.items():
        if not path.endswith(".swift") or not path.startswith(("Sources/", "Tests/")):
            continue
        if not change.deleted:
            if path not in files:
                raise RunAll("索引里没有 %s" % path)
            if files[path][0] < os.stat(os.path.join(root, path)).st_mtime:
                raise RunAll("%s 的索引比源码旧" % path)
        module = graph.module_of(path)
        if module not in tested:  # 比如测试当子进程启动的小程序:编译关系里看不出谁在用
            raise RunAll("没有测试模块 import %s" % module)
        seeds += [(seed, module) for seed in seeds_of(graph, root, path, change)]
    if any(graph.unseen(seed) for seed, _ in seeds if not isinstance(seed, tuple)):
        raise RunAll("改了给系统类型加的、没有地方直接用到的代码")
    for path, number, places in sources.readers:
        if not places or any(each.startswith(tuple(places.split())) for each in changed):
            seeds += [(seed, graph.module_of(path)) for seed in graph.at(path, number)]
    if not seeds:  # 比如只改了 Package.swift 的一条设置:确实没有测试牵连,不是挑错了
        print("改动不牵连任何测试", file=sys.stderr)
        return []

    tests = graph.tests(files, sources.with_tests)
    mask, chosen = graph.reach(tests), 0
    for seed, module in seeds:
        both = seed if isinstance(seed, tuple) else (seed, seed)
        chosen |= mask.get(both[0], 0) & mask.get(both[1], 0) & graph.within[module]
    modules = collections.defaultdict(lambda: collections.defaultdict(set))
    for position, (usr, module, types) in enumerate(tests):
        if chosen >> position & 1:
            suite = "/".join(graph.name[each] for each in types)
            modules[module][suite].add(graph.name[usr].split("(")[0])
    chosen = []
    for module, suites in sorted(modules.items()):
        classes = sorted(sources.old_style & set(suites))
        if classes:
            chosen.append(("xctest", module, ",".join(classes)))
        suites = {suite: names for suite, names in suites.items() if suite not in sources.old_style}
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
