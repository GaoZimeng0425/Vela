#!/bin/sh
# feat-test.sh 与 affected-tests.py 的测试:在临时目录造一个小 Swift 工程,真编译,逐个改动,
# 核对挑出来的测试正好是该跑的那几条。
#
# 怎么跑:  sh .githooks/tests/affected-tests-test.sh
# 要多久:  约 1 分钟;总时限 VELA_TEST_LIMIT 秒(默认 400),到点停掉、清理并返回 124。
# 依赖:    Xcode(swift、索引读取库、系统自带 python3)、git、perl。
# 反证:    VELA_TEST_SRC=<改坏的 .githooks 副本> 指定被测脚本来源,应当出现 FAIL。
# 生命期:  长期在仓库里;跑完即止,临时目录退出时删掉。
set -u
SRC="${VELA_TEST_SRC:-$(cd "$(dirname "$0")/.." && pwd -P)}"
if [ -z "${VELA_TEST_INNER:-}" ]; then
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/vela-affected.XXXXXX") || exit 1
  trap 'rm -rf "$tmp"' EXIT
  trap 'exit 130' INT TERM HUP
  . "$SRC/limits.sh"
  VELA_TEST_INNER=$(cd "$tmp" && pwd -P) VELA_TEST_SRC=$SRC vela_limit "${VELA_TEST_LIMIT:-400}" "挑测试的整套用例" sh "$0"
  exit $?
fi
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR GIT_PREFIX VELA_FULL_TESTS
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
cd "$VELA_TEST_INNER" || exit 1
mkdir -p Sources/Lib Tests/LibTests

cat >Package.swift <<'EOF'
// swift-tools-version: 6.0
import PackageDescription
let package = Package(name: "Lab", targets: [.target(name: "Lib"), .testTarget(name: "LibTests", dependencies: ["Lib"])])
EOF
printf '.build/\n' >.gitignore
cat >Sources/Lib/Animals.swift <<'EOF'
public protocol Speaker {
    func line() -> String
}

public struct Cat: Speaker {
    public init() {}
    public func line() -> String {
        sound()
    }

    func sound() -> String {
        "meow"
    }
}

public struct Dog: Speaker {
    public init() {}
    public func line() -> String {
        "woof"
    }
}

public struct Bird: Speaker {
    public init() {}
}

extension Bird {
    public func line() -> String {
        "tweet"
    }
}

public func announce(_ speaker: any Speaker) -> String {
    speaker.line()
}

public final class Cage {
    private let lock = Lock()
    public init() {}
}

struct Lock {
    let turns: Int
    init() {
        turns = 3
    }
}
EOF
cat >Sources/Lib/Values.swift <<'EOF'
public struct Box: Codable {
    public var width = 1
    public var note = "x"
}

public enum Kind: String, CaseIterable {
    case first
    case second
}

extension Int {
    public var doubled: Int {
        self * 2
    }
}

// 没有测试走到
public func lonely() -> Int {
    1
}
EOF
cat >Tests/LibTests/LibTests.swift <<'EOF'
import Foundation
@testable import Lib
import Testing

@Suite struct AnimalTests {
    @Test func cat() { #expect(!announce(Cat()).isEmpty) }
    @Test func dog() { #expect(!announce(Dog()).isEmpty) }
    @Test func bird() { #expect(!announce(Bird()).isEmpty) }
    @Test func cage() { _ = Cage() }
}

@Suite("值") struct ValueTests {
    @Test func decodes() throws { _ = try? JSONDecoder().decode(Box.self, from: Data("{}".utf8)) }
    @Test func lists() { #expect(!Kind.allCases.isEmpty) }
    @Test(arguments: [1, 2]) func doubles(value: Int) { #expect(value.doubled == value + value) }
}

@Suite struct PreparedTests {
    let number = Prepared.start()
    @Test func one() { #expect(number > 0) }
    @Test func two() {}
}

enum Prepared {
    static func start() -> Int {
        1
    }

    static func stock() -> Int {
        7
    }
}

@Suite struct SetUpTests {
    let stock: Int
    init() {
        stock = Prepared.stock()
    }

    @Test func left() {}
    @Test func right() {}
}

@Test func reads() { _ = URL(fileURLWithPath: #filePath) }
EOF
git init -q -b develop . && git add -A && git commit -qm init || exit 1

fails=0
cases=0
# expect <说明> <该跑的测试,空格隔开>:reads 直接读仓库文件,每次都在,不用写
expect() {
  cases=$((cases + 1))
  sh "$SRC/feat-test.sh" --worktree "$PWD" --base "$(git rev-parse HEAD)" --list >out 2>&1
  got=$(grep '^LibTests\.' out | sed 's/^LibTests\.//; s/(.*//' | grep -v '^reads$' | sort | tr '\n' ' ')
  want=$(printf '%s\n' $2 | sort | tr '\n' ' ')
  [ -n "$2" ] || want=""
  if [ "$got" = "$want" ] && grep -q '^LibTests\.reads' out; then echo "ok   $1"; else
    echo "FAIL $1"
    echo "   | 该跑: $want"
    echo "   | 挑了: $got"
    grep -v '^LibTests\.' out | tail -n 8 | sed 's/^/   | /'
    fails=$((fails + 1))
  fi
  git checkout -q -- . && git clean -qfd Sources Tests
}
# change <文件> <原文> <新文>:原文要正好出现一次
change() {
  FROM=$2 TO=$3 perl -0pi -e 'my $n = s/\Q$ENV{FROM}\E/$ENV{TO}/; $n or die "没找到要改的: $ENV{FROM}\n"' "$1" || exit 1
}

expect "什么都没改:只有直接读仓库文件的" ""
change Sources/Lib/Animals.swift '"meow"' '"mew"'
expect "改一个实现:经协议走到它的跑,用别的实现的不跑" "AnimalTests/cat"
change Sources/Lib/Animals.swift 'speaker.line()' 'speaker.line() + "!"'
expect "改公用的函数:走到它的都跑" "AnimalTests/bird AnimalTests/cat AnimalTests/dog"
change Sources/Lib/Animals.swift '"tweet"' '"chirp"'
expect "实现写在扩展里,经协议走到" "AnimalTests/bird"
change Sources/Lib/Animals.swift 'turns = 3' 'turns = 4'
expect "属性初始值里新建的:没人读这个属性也算" "AnimalTests/cage"
change Sources/Lib/Values.swift 'note = "x"' 'note = "y"'
expect "改存储属性:没点名、只解码的也跑" "ValueTests/decodes"
change Sources/Lib/Values.swift 'case second' 'case third'
expect "改枚举项:列举全部的也跑" "ValueTests/lists"
change Sources/Lib/Values.swift 'self * 2' 'self + self'
expect "改系统类型的扩展:带参数的测试也认得" "ValueTests/doubles"
change Sources/Lib/Values.swift '    1
}' '    2
}'
expect "没有测试走到的函数" ""
change Sources/Lib/Values.swift '// 没有测试走到' '// 只改了注释'
expect "只改注释" ""
change Tests/LibTests/LibTests.swift '@Test func two() {}' '@Test func two() { #expect(Bool(true)) }'
expect "改测试自己:只跑这一条" "PreparedTests/two"
change Tests/LibTests/LibTests.swift '    static func start() -> Int {
        1' '    static func start() -> Int {
        2'
expect "套件的存储属性用到的:整个套件都跑" "PreparedTests/one PreparedTests/two"
change Tests/LibTests/LibTests.swift '        7' '        8'
expect "套件的 init 用到的:整个套件都跑" "SetUpTests/left SetUpTests/right"
change Sources/Lib/Animals.swift '    public func line() -> String {
        "woof"
    }
' ''
printf 'extension Speaker {\n    public func line() -> String {\n        "..."\n    }\n}\n' >Sources/Lib/Fallback.swift
expect "删掉实现、换成新文件里的默认实现:同名的都跑" "AnimalTests/bird AnimalTests/cat AnimalTests/dog"

# whole <说明> <原因>:该全部跑
whole() {
  cases=$((cases + 1))
  sh "$SRC/feat-test.sh" --worktree "$PWD" --base "$(git rev-parse HEAD)" --list >out 2>&1
  if grep -q "跑全部 Swift 测试:.*$2" out; then echo "ok   $1"; else
    echo "FAIL $1"; tail -n 5 out | sed 's/^/   | /'; fails=$((fails + 1)); fi
  git checkout -q -- .
}
echo '// 改了' >>Package.swift
whole "动了 Package.swift:全部跑" "动了 Package.swift"

cases=$((cases + 1))
change Sources/Lib/Animals.swift '"woof"' '""'
if sh "$SRC/feat-test.sh" --worktree "$PWD" --base "$(git rev-parse HEAD)" >out 2>&1; then
  echo "FAIL 测试没过时应返回失败"; fails=$((fails + 1))
elif grep -q 'LibTests 没过' out && grep -q 'announce(Dog())' out; then echo "ok   测试没过:返回失败,说出是哪条"
else echo "FAIL 测试没过时没说清"; tail -n 8 out | sed 's/^/   | /'; fails=$((fails + 1)); fi
git checkout -q -- .

cases=$((cases + 1))
change Sources/Lib/Animals.swift '"woof"' 'woof'
if sh "$SRC/feat-test.sh" --worktree "$PWD" --base "$(git rev-parse HEAD)" >out 2>&1 || ! grep -q '编译没过' out; then
  echo "FAIL 编译没过时应返回失败"; fails=$((fails + 1))
else echo "ok   编译没过:返回失败"; fi

echo "共 $cases 条,失败 $fails 条"
[ "$fails" = 0 ]
