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
  here=$(cd "$(dirname "$0")/../.." && pwd -P)/.build/tmp # 临时文件一律在所在检出里,拆 worktree 时一起删
  mkdir -p "$here" && tmp=$(mktemp -d "$here/vela-affected.XXXXXX") || exit 1
  export GIT_CEILING_DIRECTORIES="$here" # 临时仓库没建成时,git 不许往上找到真仓库
  trap 'rm -rf "$tmp"' EXIT
  trap 'exit 130' INT TERM HUP
  . "$SRC/limits.sh"
  VELA_TEST_INNER=$(cd "$tmp" && pwd -P) VELA_TEST_SRC=$SRC vela_limit "${VELA_TEST_LIMIT:-400}" "挑测试的整套用例" sh "$0"
  exit $?
fi
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR GIT_PREFIX VELA_FULL_TESTS
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
# 这里调的 feat-test.sh 不进全机的重活队(整套由外面的人决定排不排)
export VELA_SKIP_QUEUE=1
cd "$VELA_TEST_INNER" || exit 1
mkdir -p Sources/Base Sources/Lib Tests/BaseTests Tests/LibTests Tests/Helpers Tests/Tool

cat >Package.swift <<'EOF'
// swift-tools-version: 6.0
import PackageDescription
let package = Package(name: "Lab", targets: [
    .target(name: "Base"), .target(name: "Lib", dependencies: ["Base"]), .target(name: "Helpers", path: "Tests/Helpers"),
    .executableTarget(name: "Tool", path: "Tests/Tool"), .testTarget(name: "BaseTests", dependencies: ["Base"]),
    .testTarget(name: "LibTests", dependencies: ["Lib", "Base", "Helpers"]),
])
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

extension Int: Speaker {
    public func line() -> String {
        "\(self)"
    }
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
cat >Sources/Lib/Extras.swift <<'EOF'
public func weigh(_ value: Int) -> Int {
    1
}

public func weigh(_ value: Any) -> Int {
    2
}

@inline(never)
public func tagged() -> Int {
    3
}

#if DEBUG
public func gated() -> Int {
    4
}
#endif

public func last() -> Int {
    5
}
EOF
cat >Sources/Lib/Scales.swift <<'EOF'
public func base() -> Int {
    6
}

extension Int {
    // 整数单独一种
    public func scaled(_ by: Int) -> Int {
        by
    }
}

extension Int {
    public func scaled(_ by: Any) -> Int {
        8
    }
}
EOF
cat >Sources/Lib/Nested.swift <<'EOF'
public struct Nested {
    public init() {}

    public func other() -> Int {
        9
    }

    #if DEBUG
        // 整数单独一种
        public func pick(_ value: Int) -> Int {
            1
        }
    #endif

    public func pick(_ value: Any) -> Int {
        2
    }
}
EOF
cat >Sources/Lib/Sizes.swift <<'EOF'
extension Array where Element == Int {
    public var size: Int {
        count
    }
}
EOF
cat >Sources/Lib/Point.swift <<'EOF'
public struct Point: Equatable {
    public var x: Int
    public var y: Int
    public init(x: Int, y: Int) {
        self.x = x
        self.y = y
    }

    public func moved() -> Point {
        Point(x: x + 1, y: y)
    }

    public static func == (left: Point, right: Point) -> Bool {
        left.x == right.x
    }
}
EOF
cat >Sources/Base/Root.swift <<'EOF'
public struct Root {
    public init() {}
}
EOF
cat >Sources/Lib/Labels.swift <<'EOF'
import Base

public struct Ticket {
    public init() {}
    public func label() -> String {
        "ticket"
    }

    public func price() -> Int {
        1
    }
}

extension Root {
    // 没人直接用
    public func twig() -> Int {
        1
    }
}
EOF
cat >Sources/Lib/Coupon.swift <<'EOF'
public struct Coupon {
    public init() {}
    public func label() -> String {
        "coupon"
    }
}

public func parse(_ text: String?) -> Int {
    guard let label = text else {
        return 0
    }
    return label.count
}
EOF
cat >Sources/Lib/Stamps.swift <<'EOF'
public func stamp(_ count: Int = 0) -> Int {
    count
}
EOF
cat >Sources/Lib/Seal.swift <<'EOF'
public func seal() -> Int {
    1
}

private func stamp(_ name: String) -> Int {
    2
}
EOF
cat >Sources/Lib/Greeter.swift <<'EOF'
public protocol Greeter {
    func greet() -> String
}

extension Greeter {
    public func greet() -> String {
        "hi"
    }
}

public struct Casual: Greeter {
    public init() {}
}

public func welcome(_ greeter: any Greeter) -> String {
    greeter.greet()
}
EOF
cat >Sources/Lib/Formal.swift <<'EOF'
public struct Formal: Greeter {
    public init() {}
    public func greet() -> String {
        "good day"
    }

    public func shout() -> String {
        greet()
    }
}
EOF
cat >Sources/Lib/Crate.swift <<'EOF'
public struct Crate {
    public init(size: Int, spare: Bool = false) {}
    public init(size: Double) {}
    public init() {}
}

public func spareCrate() -> Crate {
    Crate(size: 1, spare: true)
}
EOF
cat >Sources/Lib/Outer.swift <<'EOF'
public enum Outer {
    public struct Inner {
        public init() {}
        public func score(_ value: Any) -> Int {
            2
        }
    }

    public struct Slot {
        public init() {}
    }
}

public struct Disc {
    public init() {}
    public func spin(_ turns: Any) -> Int {
        2
    }
}

public typealias Record = Disc

public struct Money {
    public init() {}
    public static func + (left: Money, right: Any) -> Int {
        2
    }
}

public enum Privacy {
    case `private`
}

public func grade(_ value: Any) -> Int {
    2
}

extension Int {
    public func rate(_ by: Any) -> Int {
        2
    }
}

public func pack(_ item: Any) -> Int {
    2
}

public func run(_ value: Any) -> Int {
    2
}

public func cram(_ item: Any) -> Int {
    2
}

public func quote(_ item: Any) -> Int {
    2
}
EOF
cat >Sources/Lib/InnerScore.swift <<'EOF'
extension Outer.Inner {
    public func score(_ value: Int) -> Int {
        1
    }
}
EOF
cat >Sources/Lib/SlotText.swift <<'EOF'
extension Outer.Slot: CustomStringConvertible {
    public var description: String {
        "slot"
    }
}
EOF
cat >Sources/Lib/RecordSpin.swift <<'EOF'
extension Record {
    public func spin(_ turns: Int) -> Int {
        1
    }
}
EOF
cat >Sources/Lib/Overloads.swift <<'EOF'
public func + (left: Money, right: Int) -> Int {
    1
}

public func grade(_ value: Int, privacy: Privacy = .private) -> Int {
    1
}

public func pack(
    _ item: Int,
    extra: Int = 0
) -> Int {
    1
}

public func run(_ value: Int, then: () -> Void = {}, extra: Int = 0) -> Int {
    1
}

public func cram(_ item: Int,
                 extra: Int = 0) -> Int
{
    1
}

public func quote(_ item: Int, text: String = """
) {
""",
    // 约束
    spare: Int = 0) -> Int {
    1
}
EOF
cat >Sources/Lib/Rates.swift <<'EOF'
public func origin() -> Int { 0 }

extension Int {
    public func rate(_ by: Int) -> Int {
        1
    }
}
EOF
echo 'print("tool")' >Tests/Tool/main.swift
cat >Tests/BaseTests/BaseTests.swift <<'EOF'
import Base
import Testing

@Test func root() { _ = Root() }
EOF
cat >Tests/Helpers/Helpers.swift <<'EOF'
public func patience() -> Int {
    10
}
EOF
cat >Tests/LibTests/LibTests.swift <<'EOF'
import Base
import Foundation
import Helpers
@testable import Lib
import Testing

@Suite struct AnimalTests {
    @Test func cat() { #expect(!announce(Cat()).isEmpty) }
    @Test func dog() { #expect(!announce(Dog()).isEmpty) }
    @Test func bird() { #expect(!announce(Bird()).isEmpty) }
    @Test func directBird() { #expect(!Bird().line().isEmpty) }
    @Test func number() { #expect(!announce(5).isEmpty) }
    @Test func cage() { _ = Cage() }
}

@Suite("值") struct ValueTests {
    @Test func decodes() throws { _ = try? JSONDecoder().decode(Box.self, from: Data("{}".utf8)) }
    @Test func lists() { #expect(!Kind.allCases.isEmpty) }
    @Test(arguments: [1, 2]) func doubles(value: Int) { #expect(value.doubled == value + value) }
    @Test func moves() { _ = Point(x: 1, y: 1).moved() }
    @Test func same() { #expect(Point(x: 1, y: 1) == Point(x: 1, y: 2)) }
}

@Suite struct ExtraTests {
    @Test func weighs() { #expect(weigh(3) > 0) }
    @Test func tags() { #expect(tagged() == 3) }
    @Test func gates() { #expect(gated() == 4) }
    @Test func ends() { #expect(last() == 5) }
    @Test func waits() { #expect(patience() > 0) }
    @Test(.disabled("平时跳过")) func skipped() { #expect(last() == 0) }
}

@Suite struct RemovalTests {
    @Test func bases() { #expect(base() == 6) }
    @Test func scales() { #expect(3.scaled(2) > 0) }
    @Test func others() { #expect(Nested().other() == 9) }
    @Test func picks() { #expect(Nested().pick(3) > 0) }
    @Test func sizes() { #expect([1, 2].size == 2) }
}

@Suite struct TableTests {
    @Test func before() {}

    @Test("表", arguments: [
        ("a", 1),
        ("b", 1),
    ])
    func table(name: String, count: Int) { #expect(name.count == count) }

    @Test static func fixed() {
        #expect(Bool(true))
    }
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

@Suite struct NameTests {
    @Test func ticket() { #expect(Ticket().price() == 1) }
    @Test func coupon() { #expect(!Coupon().label().isEmpty) }
    @Test func parses() { #expect(parse(nil) == 0) }
    @Test func stamps() { #expect(stamp() == 0) }
    @Test func seals() { #expect(seal() == 1) }
    @Test func roots() { _ = Root() }
    @Test func casual() { #expect(!welcome(Casual()).isEmpty) }
    @Test func formal() { #expect(!welcome(Formal()).isEmpty) }
    @Test func shouts() { #expect(!Formal().shout().isEmpty) }
    @Test func crate() { _ = Crate(size: 3) }
    @Test func spare() { _ = spareCrate() }
    @Test func empty() { _ = Crate() }
}

@Suite struct OverloadTests {
    @Test func nested() { #expect(Outer.Inner().score(3) == 1) }
    @Test func slots() { #expect("\(Outer.Slot())" == "slot") }
    @Test func records() { #expect(Disc().spin(3) == 1) }
    @Test func sums() { #expect(Money() + 3 == 1) }
    @Test func grades() { #expect(grade(3) == 1) }
    @Test func packs() { #expect(pack(3) == 1) }
    @Test func runs() { #expect(run(3) == 1) }
    @Test func crams() { #expect(cram(3) == 1) }
    @Test func quotes() { #expect(quote(3) == 1) }
    @Test func rates() { #expect(3.rate(2) == 1) }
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
  got=$(grep -E '^[A-Za-z]+Tests\.' out | sed 's/^LibTests\.//; s/(.*//' | grep -v '^reads$' | sort | tr '\n' ' ')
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
# change <文件> <原文> <新文>:只换第一处,找不到就停
change() {
  FROM=$2 TO=$3 perl -0pi -e 'my $n = s/\Q$ENV{FROM}\E/$ENV{TO}/; $n or die "没找到要改的: $ENV{FROM}\n"' "$1" || exit 1
}

expect "什么都没改:只有直接读仓库文件的" ""
change Sources/Lib/Animals.swift '"meow"' '"mew"'
expect "改一个实现:经协议走到它的跑,用别的实现的不跑" "AnimalTests/cat"
change Sources/Lib/Animals.swift 'speaker.line()' 'speaker.line() + "!"'
expect "改公用的函数:走到它的都跑" "AnimalTests/bird AnimalTests/cat AnimalTests/dog AnimalTests/number"
change Sources/Lib/Animals.swift '"tweet"' '"chirp"'
expect "实现写在扩展里:直接调的、经协议走到的都跑" "AnimalTests/bird AnimalTests/directBird"
change Sources/Lib/Animals.swift '"\(self)"' '"\(self)."'
expect "给系统类型加的实现:看不出谁用了这个类型,经协议走到的都跑" "AnimalTests/bird AnimalTests/cat AnimalTests/dog AnimalTests/number"
change Sources/Lib/Animals.swift 'turns = 3' 'turns = 4'
expect "属性初始值里新建的:没人读这个属性也算" "AnimalTests/cage"
change Sources/Lib/Values.swift 'note = "x"' 'note = "y"'
expect "改存储属性:没点名、只解码的也跑" "ValueTests/decodes"
change Sources/Lib/Values.swift '    case second' '    case second
    case third'
expect "加枚举项:列举全部的也跑" "ValueTests/lists"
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
change Sources/Lib/Extras.swift 'weigh(_ value: Int)' 'weigh(_ value: Double)'
expect "改签名:原来的调用换到了同名的另一个" "ExtraTests/weighs"
change Sources/Lib/Extras.swift '@inline(never)
' ''
expect "只删声明上面的标注:算到下面那个声明" "ExtraTests/tags"
change Sources/Lib/Extras.swift '#if DEBUG
public func gated() -> Int {
    4
}
#endif
' 'public func gated() -> Int {
    4
}
'
expect "只删条件编译:整份文件" "ExtraTests/ends ExtraTests/gates ExtraTests/skipped ExtraTests/tags ExtraTests/weighs"
change Sources/Lib/Scales.swift '    public func scaled(_ by: Int) -> Int {
        by
    }
' ''
expect "把系统类型的扩展删空,前面是顶层函数" "RemovalTests/bases RemovalTests/scales"
change Sources/Lib/Nested.swift '        public func pick(_ value: Int) -> Int {
            1
        }
' ''
expect "删条件编译里多缩进一层的成员" "RemovalTests/others RemovalTests/picks"
change Sources/Lib/Sizes.swift 'Element == Int' 'Element: Comparable'
expect "只改系统类型扩展的头一行" "RemovalTests/sizes"
change Tests/LibTests/LibTests.swift '("b", 1)' '("bb", 2)'
expect "改多行参数表中间的一行:这条自己要跑(顺带前一条)" "TableTests/before TableTests/table"
change Tests/LibTests/LibTests.swift '        #expect(Bool(true))' '        #expect(!Bool(false))'
expect "静态的测试函数" "TableTests/fixed"
change Tests/Helpers/Helpers.swift '    10' '    20'
expect "改共用的测试辅助代码:它自己不是测试模块,只跑用到它的" "ExtraTests/waits"
change Sources/Lib/Point.swift '
    public static func == (left: Point, right: Point) -> Bool {
        left.x == right.x
    }
' ''
expect "删掉自定义的相等比较:这份文件里的都算,比较过的也跑" "ValueTests/moves ValueTests/same"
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
expect "删掉实现、换成新文件里的默认实现:同名的、同一份文件的都跑" \
  "AnimalTests/bird AnimalTests/cage AnimalTests/cat AnimalTests/directBird AnimalTests/dog AnimalTests/number"

change Sources/Lib/Labels.swift '    public func label() -> String {
        "ticket"
    }

' ''
expect "删一个成员:别的类型里同名的不算" "NameTests/roots NameTests/ticket"
change Sources/Lib/Coupon.swift '    guard let label = text else {
        return 0
    }
    return label.count' '    text?.count ?? 0'
expect "删掉函数里的局部变量:外面同名的不算" "NameTests/parses"
change Sources/Lib/Seal.swift '
private func stamp(_ name: String) -> Int {
    2
}
' ''
expect "删 private 的:只有这份文件里的会换" "NameTests/seals"
change Sources/Lib/Labels.swift '    // 没人直接用
    public func twig() -> Int {
        1' '    public func twig() -> Int {
        2'
expect "给底层类型加的、没人直接用:看不见它的测试模块不算" "NameTests/roots"
change Sources/Lib/Formal.swift '    public func greet() -> String {' '    public func greet(_ loud: Bool = false) -> String {'
expect "改签名后不再满足协议,默认实现顶上来:经协议用到这个类型的要跑,别的类型不跑" "NameTests/formal NameTests/shouts"
change Sources/Lib/Crate.swift 'spare: Bool = false' 'spare: Bool'
expect "改 init 的签名:原来的调用会换到这个类型的另一个 init" "NameTests/crate NameTests/empty NameTests/spare"

rm Sources/Lib/InnerScore.swift
expect "删掉整份文件,里面是嵌套类型的扩展" "OverloadTests/nested"
rm Sources/Lib/SlotText.swift
expect "删掉的扩展实现的是系统协议:换回系统默认的" "OverloadTests/slots"
rm Sources/Lib/RecordSpin.swift
expect "扩展写的是别名:算到它指的类型" "OverloadTests/records"
change Sources/Lib/Overloads.swift 'right: Int)' 'right: Int8)'
expect "顶层的运算符改了签名:会换到类型里面那个" "OverloadTests/sums"
change Sources/Lib/Overloads.swift 'privacy: Privacy = .private' 'privacy: Privacy'
expect "签名里带 private 字样的不是私有" "OverloadTests/grades"
change Sources/Lib/Overloads.swift '    extra: Int = 0
' '    extra: Int
'
expect "签名写成好几行,改的不是头一行" "OverloadTests/packs"
change Sources/Lib/Overloads.swift '= {}, extra: Int = 0' '= {}, extra: Int'
expect "默认值是闭包,改的在它后面" "OverloadTests/runs"
change Sources/Lib/Overloads.swift 'cram(_ item: Int,
                 extra: Int = 0)' 'cram(_ item: Int, // 说明
                 extra: Int)'
expect "头一行只加了注释,下一行改了参数" "OverloadTests/crams"
printf '\npublic func cram(_ item: String) -> Int {\n    3\n}\n' >>Sources/Lib/Overloads.swift
expect "只新增一个函数:没人换过去,同名的老函数不算" ""
change Sources/Lib/Overloads.swift 'spare: Int = 0' 'spare: Int'
expect "默认值是多行字符串,改的在它后面" "OverloadTests/quotes"
change Sources/Lib/Rates.swift '
extension Int {
    public func rate(_ by: Int) -> Int {
        1
    }
}
' ''
expect "整段删掉的扩展前面是单行的函数" "OverloadTests/rates"

# whole <说明> <原因>:该全部跑
whole() {
  cases=$((cases + 1))
  sh "$SRC/feat-test.sh" --worktree "$PWD" --base "$(git rev-parse HEAD)" --list >out 2>&1
  if grep -q "跑全部 Swift 测试:.*$2" out; then echo "ok   $1"; else
    echo "FAIL $1"; tail -n 5 out | sed 's/^/   | /'; fails=$((fails + 1)); fi
  git checkout -q -- .
}
# kept <说明>:不该全部跑,--list 正常列出(至少有 reads)
kept() {
  cases=$((cases + 1))
  sh "$SRC/feat-test.sh" --worktree "$PWD" --base "$(git rev-parse HEAD)" --list >out 2>&1
  rc=$?
  if [ "$rc" = 0 ] && ! grep -q "跑全部 Swift 测试" out && grep -q '^LibTests\.reads' out; then echo "ok   $1"; else
    echo "FAIL $1"; tail -n 5 out | sed 's/^/   | /'; fails=$((fails + 1)); fi
  git checkout -q -- .
}
echo '// 改了' >>Package.swift
kept "只改 Package.swift 的注释:不算影响全局"
change Package.swift '.testTarget(name: "BaseTests", dependencies: ["Base"])' '.testTarget(name: "BaseTests", dependencies: ["Base"], swiftSettings: [.define("LAB")])'
kept "只改 Package.swift 的 swiftSettings:不算影响全局"
change Package.swift '.target(name: "Lib", dependencies: ["Base"])' '.target(name: "Lib", dependencies: ["Base", "Helpers"])'
kept "Package.swift 里改了模块依赖:也不全量(清单写错了编译会红)"
printf '{"pins": [], "version": 2}\n' >Package.resolved && git add Package.resolved && git commit -qm resolved
printf '{"pins": [], "version": 2, "originHash": "0"}\n' >Package.resolved
whole "动了 Package.resolved(依赖解析到的版本变了):全部跑" "动了 Package.resolved"
echo 'print("again")' >>Tests/Tool/main.swift
whole "测试当子进程启动的小程序:看不出谁在用,全部跑" "没有测试模块 import Tool"

cases=$((cases + 1))
change Sources/Lib/Animals.swift '"woof"' '""'
change Tests/LibTests/LibTests.swift '#expect(!announce(Dog()).isEmpty) }' '#expect(!announce(Dog()).isEmpty); for line in 1...100 { print("噪声", line) } }'
if sh "$SRC/feat-test.sh" --worktree "$PWD" --base "$(git rev-parse HEAD)" >out 2>&1; then
  echo "FAIL 测试没过时应返回失败"; fails=$((fails + 1))
elif grep -A 1 'LibTests 没过' out | grep -q 'dog().*announce(Dog())' && grep -q '噪声 1$' .build/feat-test-LibTests.log; then echo "ok   测试没过:返回失败,说出是哪条"
else echo "FAIL 测试没过时没说清"; tail -n 8 out | sed 's/^/   | /'; fails=$((fails + 1)); fi
git checkout -q -- .

cases=$((cases + 1))
change Sources/Lib/Animals.swift '"woof"' '""'
change Tests/LibTests/LibTests.swift '#expect(!announce(Dog()).isEmpty) }' 'for turn in 1...30 { #expect(announce(Dog()) == "\(turn)") }; for line in 1...100 { print("噪声", line) }; fatalError("崩在这") }'
if sh "$SRC/feat-test.sh" --worktree "$PWD" --base "$(git rev-parse HEAD)" >out 2>&1; then
  echo "FAIL 崩溃时应返回失败"; fails=$((fails + 1))
elif grep -q 'dog().*announce(Dog())' out && grep -q '共 30 处' out && grep -q 'Fatal error: 崩在这' out; then echo "ok   断言失败后又崩溃:两样都说,列不下时说共几处"
else echo "FAIL 断言失败后又崩溃时没说清"; tail -n 8 out | sed 's/^/   | /'; fails=$((fails + 1)); fi
git checkout -q -- .

cases=$((cases + 1))
change Sources/Lib/Extras.swift '    5
}' '    2 + 3
}'
if sh "$SRC/feat-test.sh" --worktree "$PWD" --base "$(git rev-parse HEAD)" >out 2>&1 && grep -q 'LibTests:Test run with 3 tests' out; then
  echo "ok   测试都过(含跳过的):返回成功,条数对得上"
else echo "FAIL 测试都过时应返回成功"; tail -n 8 out | sed 's/^/   | /'; fails=$((fails + 1)); fi
git checkout -q -- .

cases=$((cases + 1))
change Sources/Lib/Animals.swift '"woof"' 'woof'
if sh "$SRC/feat-test.sh" --worktree "$PWD" --base "$(git rev-parse HEAD)" >out 2>&1 || ! grep -q '编译没过' out; then
  echo "FAIL 编译没过时应返回失败"; fails=$((fails + 1))
else echo "ok   编译没过:返回失败"; fi

# 放最后:要把「读仓库文件的测试只在某目录改动时跑」的标注提交进去,之后 reads 不再每次跑
git checkout -q -- .
change Tests/LibTests/LibTests.swift '@Test func reads() { _ = URL(fileURLWithPath: #filePath) }' '@Test func reads() { _ = URL(fileURLWithPath: #filePath) } // feat-test 读:Docs/'
git add Tests/LibTests/LibTests.swift && git commit -qm "reads 只在 Docs 下改动时跑"
echo '// 改了' >>Package.swift
cases=$((cases + 1))
sh "$SRC/feat-test.sh" --worktree "$PWD" --base "$(git rev-parse HEAD)" --list >out 2>&1
if [ $? = 0 ] && grep -q '^🧪 改动不牵连任何测试,不跑$' out && ! grep -q '跑全部 Swift 测试' out && ! grep -q '^LibTests\.reads' out; then
  echo "ok   只改 Package.swift、没有别的测试读仓库文件:不牵连任何测试,不跑"; else
  echo "FAIL 只改 Package.swift、没有别的测试读仓库文件:不牵连任何测试,不跑"; tail -n 5 out | sed 's/^/   | /'; fails=$((fails + 1)); fi

echo "共 $cases 条,失败 $fails 条"
[ "$fails" = 0 ]
