"""谁用到了谁:从编译索引建起来的关系图 — 被 affected-tests.py 调用,不单独用。"""
import collections
import functools
import operator

from swift_index import (ACCESSOR_OF, BASE_OF, CALLED_BY, CHILD_OF, CONTAINED_BY, DEF, EXTENDED_BY,
                         IMPLICIT, OVERRIDE_OF, REF, SYNTHESIZED)

TYPES = {5, 6, 7, 8, 9}  # 枚举、结构体、类、协议、扩展
PROTOCOL = 8
FUNCTION, ENUM_CASE, PROPERTY, INITIALIZER, DEINITIALIZER, PARAMETER = 12, 15, 19, 22, 23, 25
METHODS = {16, 17, 18}  # 实例的、class 的、static 的


class Graph:
    def __init__(self, files, sees):
        self.parent, self.kind, self.name = {}, {}, {}
        self.module = {path: module for path, (_, module, _) in files.items()}
        self.sees = sees  # 模块 → 它看得见的模块(含自己、含间接的)
        self.within = collections.defaultdict(int)  # 模块 → 看得见它的那些测试(二进制位):看不见的没有链接进去,走不到
        self.extension_of = {}
        self.definitions = collections.defaultdict(list)  # 文件 → [(行, 符号)],只含写在源码里的
        self.defined_in = collections.defaultdict(set)
        self.users = collections.defaultdict(set)  # 符号 → 直接用到它的
        self.dispatch = collections.defaultdict(set)  # 实现 → {(协议或父类里的那个, 实现所在的类型)}
        self.inherits = collections.defaultdict(set)  # 类型 → 它的父类、协议
        self.synthesized, self.implicit, overrides, inherited = set(), set(), [], []
        for path, (_, _, items) in files.items():
            for line, _, usr, name, kind, roles, relations in items:
                for role, other in relations:
                    if role & EXTENDED_BY:
                        self.extension_of[other] = usr
                    if role & BASE_OF:
                        inherited.append((other, usr))
                        if usr in SYNTHESIZED:
                            self.synthesized.add(other)
                    if role & OVERRIDE_OF:  # 实现写在扩展里、协议声明在别处的,记在引用上而不是定义上
                        overrides.append((usr, other))
                if roles & DEF:
                    self.define(path, line, usr, name, kind, roles, relations)
        for path, (_, _, items) in files.items():
            self.add_references(path, items)
        self.extended = set(self.extension_of.values())
        self.named = {usr: set(users) for usr, users in self.users.items()}  # 源码里点了名的;后面补的不算
        self.by_name = collections.defaultdict(set)
        for usr, name in self.name.items():
            self.by_name[name.split("(")[0]].add(self.whole(usr))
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
        for usr, base in inherited:
            self.inherits[self.whole(usr)].add(self.whole(base))
        self.bases = {base for pairs in self.dispatch.values() for base, _ in pairs}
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

    def tests(self, files, modules):
        """这几个测试模块里每个函数都当作候选(不是测试的,过滤时自然匹配不上):[(符号, 模块, 外层类型的名字)]"""
        found = []
        for usr, paths in self.defined_in.items():
            path = next(iter(paths))
            name = self.name[usr]
            if files[path][1] not in modules or usr in self.implicit or self.kind[usr] not in METHODS | {FUNCTION}:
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
        for position, (_, module, _) in enumerate(tests):
            for seen in self.sees[module]:
                self.within[seen] |= 1 << position
        by_base, by_type = collections.defaultdict(list), collections.defaultdict(list)
        for usr, pairs in self.dispatch.items():
            for base, owner in pairs:
                by_base[base].append((usr, owner))
                by_type[owner].append((usr, base))
        queue = collections.deque(mask)
        waiting = set(queue)

        def add(symbol, bits):
            paths = self.defined_in.get(symbol)
            if paths:
                bits &= functools.reduce(operator.or_, (self.within[self.module[path]] for path in paths))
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

    def replaced(self, name, path, hidden, owners):
        """这份文件里一个叫这个名字的声明没了或换了签名:同名的另一个会顶上来,哪些地方可能因此换了人。
        点名用着同名的、又看得见这份文件的(private 的只有这份文件里的);不点名、经协议或父类调用的:
        走到那个方法、又用到 owners(这份文件里的类型)的,记成一对。owners 里有不是这里定义的:只看走没走到"""
        found, module, above = set(), self.module_of(path), self.ancestors(owners)
        maybe_protocol = any(self.kind.get(owner, PROTOCOL) == PROTOCOL for owner in owners)
        # 说得清是哪几个类型的成员:别的类型里同名的顶不上来。运算符不按类型找,都算
        certain = all(self.kind.get(owner) in TYPES or owner in self.extended for owner in owners)
        related = certain and (name[:1].isalpha() or name[:1] == "_")
        for usr in self.by_name.get(name, ()):
            owner = self.owner(usr)
            if related and owner in self.defined_in and owner not in above and not owners & self.ancestors({owner}):
                continue
            # 点名用协议里那条要求的,本来就不是冲着具体类型去的,不会换人;给协议加的方法没了才可能换到它
            required = self.kind.get(self.parent.get(usr)) == PROTOCOL and owners and not maybe_protocol
            for user in () if required else self.named.get(usr, ()):
                if any(each == path if hidden else module in self.sees[self.module[each]] for each in self.defined_in.get(user, ())):
                    found.add(user)
            if usr in self.bases:
                paired = certain and owners and owners <= self.defined_in.keys()
                found |= {(usr, owner) for owner in owners} if paired else {usr}
        return found

    def types_named(self, name):
        """叫这个名字的类型;是别名的,换成它指的那些。有说不清的(系统的类型),连名字本身一起给出"""
        found = set()
        for usr in self.by_name.get(name) or {name}:
            types = {usr} if self.kind.get(usr) in TYPES or usr in self.extended else {
                used for used, users in self.named.items() if usr in users and self.kind.get(used) in TYPES}
            found |= types or {name}
        return found

    def module_of(self, path):
        return self.module.get(path) or path.split("/")[1]

    def ancestors(self, types):
        """这些类型,连同它们的父类、协议、外层类型,一直往上"""
        found, waiting = set(types), list(types)
        while waiting:
            usr = waiting.pop()
            fresh = (self.inherits.get(usr, set()) | {self.owner(usr)}) - found - {None}
            found |= fresh
            waiting += fresh
        return found

    def unseen(self, usr):
        """给系统类型加的、没有任何地方直接用到的:说不清谁会走到它"""
        owner = self.owner(usr)
        return owner and owner not in self.defined_in and not self.users[usr] & self.defined_in.keys()
