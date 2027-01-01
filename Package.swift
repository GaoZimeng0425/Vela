// swift-tools-version:6.4
import PackageDescription

let package = Package(
    name: "Vela",
    platforms: [.macOS(.v27)],
    products: [
        .executable(name: "Vela", targets: ["Vela"]),
        .library(name: "HotkeyCenter", targets: ["HotkeyCenter"]),
        .library(name: "AudioIn", targets: ["AudioIn"]),
        .library(name: "Transcriber", targets: ["Transcriber"]),
        .library(name: "StatusSurface", targets: ["StatusSurface"]),
        .library(name: "Permissions", targets: ["Permissions"]),
        .library(name: "Session", targets: ["Session"]),
        .library(name: "Speaker", targets: ["Speaker"]),
        .library(name: "UsageStats", targets: ["UsageStats"]),
        .library(name: "ShortcutsBridge", targets: ["ShortcutsBridge"]),
        .library(name: "ProcessRunner", targets: ["ProcessRunner"]),
        .library(name: "ACPClient", targets: ["ACPClient"]),
        .library(name: "Provider", targets: ["Provider"]),
        .library(name: "CommonTools", targets: ["CommonTools"]),
        .library(name: "ComputerUse", targets: ["ComputerUse"]),
        .library(name: "ScreenContext", targets: ["ScreenContext"]),
        .library(name: "AgentCore", targets: ["AgentCore"]),
        .library(name: "SessionCore", targets: ["SessionCore"]),
        .library(name: "EventCore", targets: ["EventCore"]),
        .library(name: "TaskBoard", targets: ["TaskBoard"]),
        .library(name: "Memory", targets: ["Memory"]),
        .library(name: "SecretVault", targets: ["SecretVault"]),
        .library(name: "MCPServer", targets: ["MCPServer"]),
        .library(name: "Plugins", targets: ["Plugins"]),
        .library(name: "RemoteBridgeProto", targets: ["RemoteBridgeProto"]),
        .library(name: "RemoteBridge", targets: ["RemoteBridge"]),
        .library(name: "WebAccess", targets: ["WebAccess"]),
    ],
    dependencies: [
        // 全局热键 + 录制控件(Carbon 注册,无需权限;工单 18 / ADR-0012)
        .package(url: "https://github.com/sindresorhus/KeyboardShortcuts", exact: "3.1.0"),
        // 对话窗口里回复的 markdown 渲染(列表 / 标题 / 代码块 / 表格;ADR-0021)
        .package(url: "https://github.com/gonzalezreal/swift-markdown-ui", exact: "2.4.1"),
        // 复制回复时的富文本口味从同一棵 cmark 语法树转(ADR-0059 第一批):版本由 swift-markdown-ui 钉死,
        // 这里只把已解析的库显式列为依赖,Package.resolved 不动
        .package(url: "https://github.com/swiftlang/swift-cmark", from: "0.4.0"),
        // 事件日志库(SQLite):EventCore 的投递记录、处理位置与查询导出(ADR-0023 第 10 节)
        .package(url: "https://github.com/groue/GRDB.swift", exact: "7.12.1"),
        // MCP 客户端(官方 SDK,与 Apple 协作维护;ADR-0018):MCPServer 的协议、客户端与两种传输
        .package(url: "https://github.com/modelcontextprotocol/swift-sdk", exact: "0.12.1"),
        // 测试里解析源码,扫出写死的样式数值(ADR-0029):只给测试目标;版本跟着工具链走(604 对应 Swift 6.4)
        .package(url: "https://github.com/apple/swift-syntax", exact: "604.0.0"),
        // 手机遥控的 Mac 端远程服务(ADR-0036):gRPC 服务端一族,版本照 herdr-chat-bridge 的组合起步。
        // swift-protobuf 与 grpc-swift-protobuf 不低于本机生成器的版本(protoc-gen-swift 1.44.0、protoc-gen-grpc-swift-2 2.5.0):
        // 生成的代码提交进仓,换了插件先对一下版本(scripts/gen-proto.sh 每次打印)
        .package(url: "https://github.com/grpc/grpc-swift-2.git", exact: "2.4.4"),
        .package(url: "https://github.com/grpc/grpc-swift-nio-transport.git", exact: "2.13.1"),
        .package(url: "https://github.com/grpc/grpc-swift-protobuf.git", exact: "2.5.0"),
        .package(url: "https://github.com/apple/swift-protobuf.git", exact: "1.44.0"),
        // RemoteBridge 直接用 NIO 起服务端(此前 swift-nio 只经 MCP 的 SDK 间接进来):锁在已解析的版本上,不动既有的一批
        .package(url: "https://github.com/apple/swift-nio.git", exact: "2.106.1"),
    ],
    targets: [
        .executableTarget(name: "Vela", dependencies: [
            "HotkeyCenter", "AudioIn", "Transcriber",
            "StatusSurface", "Permissions", "Session",
            "Speaker", "UsageStats", "ShortcutsBridge",
            "Provider", "CommonTools", "ComputerUse", "ScreenContext", "AgentCore", "EventCore", "TaskBoard", "Memory", "SecretVault",
            "MCPServer", "RemoteBridge", "ProcessRunner", "Plugins", "WebAccess",
            .product(name: "MarkdownUI", package: "swift-markdown-ui"),
            // 复制回复时的富文本口味从 cmark 语法树转(ADR-0059 第一批);解析器与屏上的 markdown 是同一个
            .product(name: "cmark-gfm", package: "swift-cmark"),
            .product(name: "cmark-gfm-extensions", package: "swift-cmark"),
            // 菜单的键位列显示录下的热键(AppMenu)
            .product(name: "KeyboardShortcuts", package: "KeyboardShortcuts"),
        ]),
        .target(name: "HotkeyCenter", dependencies: ["KeyboardShortcuts"]),
        .target(name: "AudioIn"),
        .target(name: "Transcriber", dependencies: ["AudioIn"]),
        .target(name: "StatusSurface"),
        .target(name: "Permissions"),
        .target(name: "Session", dependencies: [
            "Transcriber", "ComputerUse", "StatusSurface",
            "Speaker", "UsageStats", "ScreenContext", "AgentCore",
            // 旧记录升级转换器(ADR-0033 第 6 节,地基第 4 步乙):旧解析器在本模块,
            // 新格式的日志与持久化在 SessionCore;转换后新文件与运行时走同一条写入路径
            "SessionCore",
            "ACPClient",
        ]),
        // 指挥外部编码 agent(ADR-0072):Agent Client Protocol 的客户端,一条连接一个子进程
        .target(name: "ACPClient", dependencies: ["ProcessRunner", "SessionCore"]),
        .target(name: "Speaker"),
        .target(name: "UsageStats"),
        .target(name: "ShortcutsBridge", dependencies: ["ProcessRunner"]),
        .target(name: "ProcessRunner"),
        .target(name: "Provider", dependencies: ["AgentCore"]),
        .target(name: "CommonTools", dependencies: ["AgentCore", "ShortcutsBridge", "ScreenContext", "ProcessRunner", "ComputerUse", "WebAccess"]),
        .target(name: "ComputerUse", dependencies: ["AgentCore"]),
        .target(name: "ScreenContext", dependencies: ["AgentCore"]),
        // 会话核心(ADR-0033):只追加的事件日志是唯一的事实,收件口、给模型的历史、界面都是它的投影。
        // 叶子,只依赖 Foundation,在 AgentCore 下面:循环的每个记录点往这里追加事件(切换,ADR 第 11.3 节)
        .target(name: "SessionCore"),
        .target(name: "AgentCore", dependencies: ["SessionCore"]),
        .target(name: "EventCore", dependencies: [.product(name: "GRDB", package: "GRDB.swift")]),
        // 任务看板(ADR-0024 4.6):叶子,只依赖 Foundation;事件以自己的值类型进来,节点适配器在组装根
        .target(name: "TaskBoard"),
        // 主 Agent 的记忆(ADR-0024 4.9):~/.vela/memory/ 下的 Markdown,写入由组装根接线;
        // 翻记录的全文检索索引也在这里(ADR-0053):一张 FTS5 表(GRDB,与事件库同一套)
        .target(name: "Memory", dependencies: [.product(name: "GRDB", package: "GRDB.swift")]),
        // 密钥金库(ADR-0040):叶子,只依赖 Foundation 与 Security;统一存取密钥,发给模型的文本里只留引用
        .target(name: "SecretVault"),
        // MCP 客户端(ADR-0018、ADR-0022 第 1 条:自带进程与网络两块基座,自成模块):官方 swift-sdk + 自管 server 进程,
        // server 的工具投影成 ToolSpec,与内建工具目录并列合成一份,不进注册表;只在组装根接线,Session 与 AgentCore 不认识它
        .target(name: "MCPServer", dependencies: ["AgentCore", "ProcessRunner", .product(name: "MCP", package: "swift-sdk")]),
        // 插件的清单、参数、目录、启停(ADR-0045):只依赖 Foundation 与 ProcessRunner,不认识 Session、AgentCore、MCPServer
        .target(name: "Plugins", dependencies: ["ProcessRunner"]),
        // 联网的搜索与读网页(ADR-0048):叶子,只依赖 Foundation;每家一个适配器
        .target(name: "WebAccess"),
        .testTarget(name: "WebAccessTests", dependencies: ["WebAccess"]),
        // 手机遥控的契约(ADR-0036 第 3.1 节):proto 生成的 Swift,单独一个 target,生成文件提交进仓(scripts/gen-proto.sh 重新生成)
        .target(name: "RemoteBridgeProto", dependencies: [
            .product(name: "GRPCCore", package: "grpc-swift-2"),
            .product(name: "GRPCProtobuf", package: "grpc-swift-protobuf"),
            .product(name: "SwiftProtobuf", package: "swift-protobuf"),
        ]),
        // 手机遥控的 Mac 端远程服务(ADR-0036):gRPC 服务端、鉴权与准入、多网络监听、令牌与配对码。
        // 不依赖任何 Vela 模块,只认识契约与自己定义的数据源协议;把 Vela 的数据接上来的适配器在组装根(Sources/Vela/Remote/)
        .target(name: "RemoteBridge", dependencies: [
            "RemoteBridgeProto",
            .product(name: "GRPCCore", package: "grpc-swift-2"),
            .product(name: "GRPCNIOTransportHTTP2", package: "grpc-swift-nio-transport"),
            .product(name: "GRPCProtobuf", package: "grpc-swift-protobuf"),
            .product(name: "SwiftProtobuf", package: "swift-protobuf"),
            .product(name: "NIOCore", package: "swift-nio"),
            .product(name: "NIOPosix", package: "swift-nio"),
            .product(name: "NIOHTTP1", package: "swift-nio"),
        ]),
        .testTarget(name: "RemoteBridgeProtoTests", dependencies: ["RemoteBridgeProto"]),
        .testTarget(name: "RemoteBridgeTests", dependencies: [
            "RemoteBridge", "RemoteBridgeProto", "TestWaits", "TestTempRoot",
            .product(name: "GRPCCore", package: "grpc-swift-2"),
            .product(name: "GRPCNIOTransportHTTP2", package: "grpc-swift-nio-transport"),
            .product(name: "GRPCProtobuf", package: "grpc-swift-protobuf"),
            .product(name: "NIOEmbedded", package: "swift-nio"),
        ]),
        .testTarget(name: "HotkeyCenterTests", dependencies: [
            "HotkeyCenter", "TestTempRoot", .product(name: "KeyboardShortcuts", package: "KeyboardShortcuts"),
        ]),
        .testTarget(name: "AudioInTests", dependencies: ["AudioIn", "TestWaits"]),
        .testTarget(name: "TranscriberTests", dependencies: ["Transcriber", "TestWaits", "TestTempRoot"]),
        .testTarget(name: "ComputerUseTests", dependencies: ["ComputerUse", "AgentCore", "TestWaits"]),
        .testTarget(name: "StatusSurfaceTests", dependencies: ["StatusSurface", "TestWaits"]),
        .testTarget(name: "PermissionsTests", dependencies: ["Permissions"]),
        // SessionTests 里多一个 Memory:切回旧对话的测试要接真正的密钥抹除器(ADR-0033 第 12 节)
        .testTarget(
            name: "SessionTests",
            dependencies: ["Session", "SessionCore", "ScreenContext", "AgentCore", "ComputerUse", "TestWaits", "TestTempRoot", "UsageStats", "Memory",
                           "ACPClient"]
        ),
        .testTarget(name: "SpeakerTests", dependencies: ["Speaker"]),
        .testTarget(name: "UsageStatsTests", dependencies: ["UsageStats", "TestTempRoot"]),
        .testTarget(name: "ShortcutsBridgeTests", dependencies: ["ShortcutsBridge", "ProcessRunner", "TestWaits"]),
        .testTarget(name: "ProcessRunnerTests", dependencies: ["ProcessRunner", "TestWaits", "TestTempRoot"]),
        .testTarget(name: "ProviderTests", dependencies: ["Provider", "AgentCore", "TestTempRoot"]),
        .testTarget(
            name: "CommonToolsTests",
            dependencies: ["CommonTools", "ScreenContext", "AgentCore", "ProcessRunner", "ShortcutsBridge", "ComputerUse", "TestWaits", "TestTempRoot",
                           "WebAccess"]
        ),
        .testTarget(name: "ScreenContextTests", dependencies: ["ScreenContext", "AgentCore", "TestWaits"]),
        .testTarget(name: "SessionCoreTests", dependencies: ["SessionCore", "TestWaits", "TestTempRoot"]),
        .testTarget(name: "AgentCoreTests", dependencies: ["AgentCore", "SessionCore", "TestWaits", "TestTempRoot"], exclude: ["Fixtures"]),
        .testTarget(name: "EventCoreTests", dependencies: ["EventCore", "TestWaits", "TestTempRoot", .product(name: "GRDB", package: "GRDB.swift")]),
        .testTarget(name: "TaskBoardTests", dependencies: ["TaskBoard", "TestWaits"]),
        .testTarget(name: "MemoryTests", dependencies: ["Memory", "TestTempRoot", "TestWaits"]),
        .testTarget(name: "SecretVaultTests", dependencies: ["SecretVault"]),
        .testTarget(name: "MCPServerTests", dependencies: ["MCPServer", "MCPLabServer", "TestWaits", "TestTempRoot"]),
        // Fixtures 是官方插件清单的原文,测试按路径读
        .testTarget(name: "PluginsTests", dependencies: ["Plugins", "TestTempRoot", "TestWaits"], exclude: ["Fixtures"]),
        // 测试用的 MCP server(客户端的端到端测试拿它当对端):stdio 与极简 HTTP 两种模式
        .executableTarget(name: "MCPLabServer", dependencies: [.product(name: "MCP", package: "swift-sdk")],
                          path: "Tests/Fixtures/MCPLabServer"),
        // 各测试包共用的等待:带上限、测试被取消就收(2026-12-18 用户定,逐处换掉会挂住的等待)。只给测试用,不进产品;
        // 它要用测试框架的「记一条失败」,所以是一个能 import Testing 的普通模块,哪个测试包要用就把自己加进 dependencies
        .target(name: "TestWaits", path: "Tests/TestWaits"),
        .testTarget(name: "TestWaitsTests", dependencies: ["TestWaits"]),
        // 各测试包共用的临时目录根(在所在检出的 .build/tmp 里):测试建的文件都在它底下,进程退出时整个删掉(ADR-0034 第 8 节)。只给测试用,不进产品
        .target(name: "TestTempRoot", path: "Tests/TestTempRoot"),
        .testTarget(name: "TestTempRootTests", dependencies: ["TestTempRoot"]),
        // 组装根里能脱离界面测的接线(看板节点适配器、启动补发与重放、MCP 的钩子)
        // 设计令牌的生成与源码扫描在这里(DesignTokensTests、DesignLiteralScanTests),所以只有它带 swift-syntax
        .testTarget(name: "VelaTests", dependencies: [
            "Vela", "EventCore", "TaskBoard", "Memory", "SecretVault", "Provider", "MCPServer", "Plugins", "TestWaits", "TestTempRoot", "CommonTools",
            .product(name: "GRDB", package: "GRDB.swift"),
            .product(name: "KeyboardShortcuts", package: "KeyboardShortcuts"),
            .product(name: "SwiftSyntax", package: "swift-syntax"),
            .product(name: "SwiftParser", package: "swift-syntax"),
            .product(name: "SwiftParserDiagnostics", package: "swift-syntax"),
            .product(name: "MCP", package: "swift-sdk"),
        ]),
    ]
)
