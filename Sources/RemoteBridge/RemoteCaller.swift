import CryptoKit
import Foundation

/// 这次调用是拿哪份配对来的。只有过了令牌与准入的调用才有:由 ``AuthServerInterceptor`` 设上,一元调用与客户端流的
/// 处理函数里读得到(服务端流的产出在拦截器返回之后才跑,读不到)
enum RemoteCaller {
    @TaskLocal static var pairing: String?

    /// 令牌 → 配对的记号。全机只有一份令牌,换了就是另一份配对。记的是散列,令牌原文不多放一处
    static func pairing(of token: String) -> String {
        SHA256.hash(data: Data(token.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}
