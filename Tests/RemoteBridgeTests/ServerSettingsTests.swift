import Foundation
import RemoteBridgeProto
import Testing
@testable import RemoteBridge

/// 服务端在连接一开始报给客户端的 HTTP/2 设置。库里没有读回来的口子,这里直接连上去看它发的第一帧
@Suite("服务端的连接设置", .timeLimit(.minutes(1)))
struct ServerSettingsTests {
    @Test("一条连接上同时开着的调用有上限,报给客户端(多出来的在客户端排队)")
    func advertisesStreamLimit() async throws {
        let server = try await RemoteServer.start(
            host: "127.0.0.1", port: 0, services: [RemoteMetaService(version: AppVersion(version: "1", build: "1"))],
            auth: AuthServerInterceptor.Config(token: "t", admission: OpenAdmission()))
        defer { server.stop() }
        let settings = try Self.settings(port: server.port)
        #expect(settings[3] == 100) // 3 = SETTINGS_MAX_CONCURRENT_STREAMS(RFC 9113 第 6.5.2 节)
    }

    /// 发一份客户端的开场白,读回服务端的 SETTINGS 帧:编号 → 值。读最多等 5 秒
    private static func settings(port: Int) throws -> [UInt16: UInt32] {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        try #require(descriptor >= 0)
        defer { close(descriptor) }
        var limit = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = in_port_t(port).bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        try #require(connected == 0)
        let hello = Array("PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n".utf8) + [0, 0, 0, 4, 0, 0, 0, 0, 0] // 末尾是一帧空的 SETTINGS
        try #require(send(descriptor, hello, hello.count, 0) == hello.count)
        let head = try read(9, from: descriptor)
        try #require(head[3] == 4 && head[4] == 0) // SETTINGS,不是对我们那一帧的确认
        let body = try read(Int(head[0]) << 16 | Int(head[1]) << 8 | Int(head[2]), from: descriptor)
        return Dictionary(uniqueKeysWithValues: stride(from: 0, to: body.count - 5, by: 6).map { at in
            (UInt16(body[at]) << 8 | UInt16(body[at + 1]), body[(at + 2)..<(at + 6)].reduce(0) { $0 << 8 | UInt32($1) })
        })
    }

    private static func read(_ count: Int, from descriptor: Int32) throws -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: count)
        try #require(recv(descriptor, &bytes, count, MSG_WAITALL) == count)
        return bytes
    }
}
