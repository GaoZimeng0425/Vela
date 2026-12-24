"""读 Swift 编译器留下的索引 — 被 affected-tests.py 引入,不单独用。

经 Xcode 自带的 libIndexStore 读:每个源文件里谁在哪一行定义、哪一行用到了谁。
读过的记录存在 worktree 的 .build 里(记录名带内容散列,没变的不重读):第一次约 10 秒,之后约 2 秒。
"""
import ctypes as C
import os
import pickle
import subprocess

DEF, REF, IMPLICIT = 1 << 1, 1 << 2, 1 << 8
CHILD_OF, BASE_OF, OVERRIDE_OF, CALLED_BY = 1 << 9, 1 << 10, 1 << 11, 1 << 13
EXTENDED_BY, ACCESSOR_OF, CONTAINED_BY = 1 << 14, 1 << 15, 1 << 16
RECORD = 2  # indexstore_unit_dependency 的种类:记录
CACHE_VERSION = 3
# 编译器会替它们自动生成代码的:Decodable、Encodable、CaseIterable、CodingKey、RawRepresentable,以及枚举的原始值 String、Int
SYNTHESIZED = {"s:Se", "s:SE", "s:s12CaseIterableP", "s:s9CodingKeyP", "s:SY", "s:SS", "s:Si"}


class RunAll(Exception):
    """说不准牵连到哪些,该全部跑"""


class StringRef(C.Structure):
    _fields_ = [("data", C.c_void_p), ("length", C.c_size_t)]


def text(ref):
    return C.string_at(ref.data, ref.length).decode("utf-8", "replace") if ref.length else ""


class IndexStore:
    def __init__(self, path):
        developer = subprocess.run(["xcode-select", "-p"], capture_output=True, text=True, timeout=20).stdout.strip()
        library = developer + "/Toolchains/XcodeDefault.xctoolchain/usr/lib/libIndexStore.dylib"
        try:
            self.lib = C.CDLL(library)
        except OSError:
            raise RunAll("找不到 Xcode 的索引读取库(%s)" % library)
        pointer, uint64 = C.c_void_p, C.c_uint64
        self.on_string = C.CFUNCTYPE(C.c_bool, pointer, StringRef)
        self.on_item = C.CFUNCTYPE(C.c_bool, pointer, pointer)
        signatures = {
            "store_create": (pointer, C.c_char_p, C.POINTER(pointer)),
            "store_units_apply_f": (C.c_bool, pointer, C.c_uint, pointer, self.on_string),
            "store_get_unit_modification_time": (C.c_int, pointer, C.c_char_p, C.POINTER(C.c_int64), C.POINTER(C.c_int64)),
            "unit_reader_create": (pointer, pointer, C.c_char_p, C.POINTER(pointer)),
            "unit_reader_dispose": (None, pointer),
            "unit_reader_get_main_file": (StringRef, pointer),
            "unit_reader_get_module_name": (StringRef, pointer),
            "unit_reader_dependencies_apply_f": (C.c_bool, pointer, pointer, self.on_item),
            "unit_dependency_get_kind": (C.c_int, pointer),
            "unit_dependency_get_name": (StringRef, pointer),
            "record_reader_create": (pointer, pointer, C.c_char_p, C.POINTER(pointer)),
            "record_reader_dispose": (None, pointer),
            "record_reader_occurrences_apply_f": (C.c_bool, pointer, pointer, self.on_item),
            "occurrence_get_symbol": (pointer, pointer),
            "occurrence_get_roles": (uint64, pointer),
            "occurrence_get_line_col": (None, pointer, C.POINTER(C.c_uint), C.POINTER(C.c_uint)),
            "occurrence_relations_apply_f": (C.c_bool, pointer, pointer, self.on_item),
            "symbol_relation_get_roles": (uint64, pointer),
            "symbol_relation_get_symbol": (pointer, pointer),
            "symbol_get_usr": (StringRef, pointer),
            "symbol_get_name": (StringRef, pointer),
            "symbol_get_kind": (C.c_int, pointer),
        }
        for name, (result, *arguments) in signatures.items():
            function = getattr(self.lib, "indexstore_" + name)
            function.restype, function.argtypes = result, arguments
            setattr(self, name, function)
        self.store = self.store_create(path.encode(), C.byref(pointer()))
        if not self.store:
            raise RunAll("索引打不开(%s)" % path)

    def units(self, roots):
        """每个源文件最新的那一份:{绝对路径: (时间, 模块名, [记录名])}"""
        names = []

        @self.on_string
        def collect(_, name):
            names.append(text(name))
            return True

        self.store_units_apply_f(self.store, 0, None, collect)
        latest = {}
        for name in names:
            unit = self.unit_reader_create(self.store, name.encode(), C.byref(C.c_void_p()))
            if not unit:
                continue
            path = os.path.realpath(text(self.unit_reader_get_main_file(unit)) or "/")
            if path.startswith(roots):
                seconds, nanos = C.c_int64(), C.c_int64()
                self.store_get_unit_modification_time(self.store, name.encode(), C.byref(seconds), C.byref(nanos))
                stamp = seconds.value + nanos.value / 1e9
                if path not in latest or latest[path][0] < stamp:
                    latest[path] = (stamp, text(self.unit_reader_get_module_name(unit)), self.records(unit))
            self.unit_reader_dispose(unit)
        return latest

    def records(self, unit):
        found = []

        @self.on_item
        def collect(_, dependency):
            if self.unit_dependency_get_kind(dependency) == RECORD:
                found.append(text(self.unit_dependency_get_name(dependency)))
            return True

        self.unit_reader_dependencies_apply_f(unit, None, collect)
        return found

    def occurrences(self, record, is_ours):
        """一份记录里的定义与引用:[(行, 列, 符号, 名字, 种类, 角色, [(关系, 符号)])]"""
        reader = self.record_reader_create(self.store, record.encode(), C.byref(C.c_void_p()))
        if not reader:
            raise RunAll("索引缺了一份记录(%s)" % record)
        found, line, column = [], C.c_uint(), C.c_uint()
        relations = []

        @self.on_item
        def relate(_, relation):
            relations.append((self.symbol_relation_get_roles(relation),
                              text(self.symbol_get_usr(self.symbol_relation_get_symbol(relation)))))
            return True

        @self.on_item
        def collect(_, occurrence):
            roles = self.occurrence_get_roles(occurrence)
            symbol = self.occurrence_get_symbol(occurrence)
            usr = text(self.symbol_get_usr(symbol))
            if roles & (DEF | EXTENDED_BY) or is_ours(usr) or usr in SYNTHESIZED and roles & BASE_OF:
                relations.clear()
                self.occurrence_relations_apply_f(occurrence, None, relate)
                self.occurrence_get_line_col(occurrence, C.byref(line), C.byref(column))
                named = (text(self.symbol_get_name(symbol)), self.symbol_get_kind(symbol)) if roles & DEF else ("", 0)
                found.append((line.value, column.value, usr) + named + (roles, tuple(relations)))
            return True

        self.record_reader_occurrences_apply_f(reader, None, collect)
        self.record_reader_dispose(reader)
        found.sort(key=lambda item: item[:2])
        return found


def read_index(root):
    """{相对路径: (模块, 出现列表)};读过的记录存在 .build 里,记录名带内容散列,没变的不重读"""
    build = os.path.join(root, ".build")
    path = next((p for p in (build + "/out", build + "/debug/index/store") if os.path.isdir(p + "/v5/units")), None)
    if not path:
        raise RunAll("还没有编译索引")
    store = IndexStore(path)
    units = store.units((root + "/Sources/", root + "/Tests/"))
    modules = {module for _, module, _ in units.values()}
    marks = tuple("%d%s" % (len(module), module) for module in modules)

    def is_ours(usr):
        return usr.startswith(("c:@M@", "s:e:")) or any(mark in usr for mark in marks)

    cache_path = build + "/vela-affected-tests.cache"
    key, cache = (CACHE_VERSION, sorted(modules)), {}
    try:
        with open(cache_path, "rb") as handle:
            saved_key, saved = pickle.load(handle)
        cache = saved if saved_key == key else {}
    except (OSError, ValueError, EOFError, pickle.PickleError, TypeError):
        pass
    files, used, fresh = {}, {}, False
    for source, (stamp, module, records) in units.items():
        if not os.path.exists(source):
            continue  # 删掉的文件留下的旧索引
        items = []
        for record in records:
            if record not in cache:
                cache[record], fresh = store.occurrences(record, is_ours), True
            used[record] = cache[record]
            items += cache[record]
        files[source[len(root) + 1:]] = (stamp, module, items)
    if fresh or len(used) != len(cache):
        temporary = "%s.%d" % (cache_path, os.getpid())
        with open(temporary, "wb") as handle:
            pickle.dump((key, used), handle, protocol=pickle.HIGHEST_PROTOCOL)
        os.replace(temporary, cache_path)
    return files
