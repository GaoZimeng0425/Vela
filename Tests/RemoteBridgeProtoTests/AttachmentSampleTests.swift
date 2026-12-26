import Foundation
import RemoteBridgeProto
import SwiftProtobuf
import Testing

/// 附件与消息时刻的跨端样例(ADR-0036 第 7 节):每种消息一份,两种写法——给人看的 proto3 JSON,与序列化后的 base64。
/// Android 端的 `AttachmentSampleTest` 读同一份 `proto/vela/remote/v1/testdata/attachments.json` 的 base64。
/// 平时比对,对不上就红;契约有意变了带 `VELA_WRITE_ATTACHMENT_SAMPLES=1` 重写
struct AttachmentSampleTests {
    private static let sampleURL = URL(fileURLWithPath: #filePath) // feat-test 读:proto/
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("proto/vela/remote/v1/testdata/attachments.json")

    /// 2026-12-25 14:32:05.250(UTC+8)
    private static let sentAt: Int64 = 1_798_180_325_250

    private static let photo = Vela_Remote_V1_Attachment.with {
        $0.kind = .image
        $0.name = "IMG_0412.jpg"
        $0.thumbnailID = "thumb-photo"
    }

    private static func userRow(id: Int64, text: String, plain: String, attachments: [Vela_Remote_V1_Attachment]) -> Vela_Remote_V1_Row {
        .with {
            $0.id = id
            $0.user.text = text
            $0.user.plainText = plain
            $0.user.source = .phone
            $0.user.sourceLabel = "手机"
            $0.user.attachments = attachments
            $0.grouping.placement = .shown
            $0.grouping.turnID = id
            $0.timeMs = sentAt
        }
    }

    private static let samples: [(name: String, message: any SwiftProtobuf.Message)] = [
        ("upload_header", Vela_Remote_V1_UploadRequest.with {
            $0.header.clientUploadID = "5f0c1b9e-2f7a-4a57-9b35-2d6f0f3a1c11"
            $0.header.name = "IMG_0412.jpg"
            $0.header.mimeType = "image/jpeg"
            $0.header.sizeBytes = 2_481_152
        }),
        ("upload_chunk", Vela_Remote_V1_UploadRequest.with { $0.chunk = Data([0xFF, 0xD8, 0xFF, 0xE0]) }),
        ("upload_reply", Vela_Remote_V1_UploadReply.with {
            $0.attachmentID = "att-1"
            $0.name = "IMG_0412.jpg"
            $0.kind = .image
        }),
        ("discard_by_attachment_id", Vela_Remote_V1_DiscardRequest.with { $0.attachmentID = "att-1" }),
        ("discard_by_client_upload_id", Vela_Remote_V1_DiscardRequest.with {
            $0.clientUploadID = "5f0c1b9e-2f7a-4a57-9b35-2d6f0f3a1c11"
        }),
        ("send_only_attachments", Vela_Remote_V1_SendRequest.with {
            $0.clientRequestID = "0d1f6a52-6c0a-4a6e-8a55-8a0f4a1f7c22"
            $0.attachmentIds = ["att-1", "att-2"]
        }),
        ("row_text_and_attachments", userRow(id: 12, text: "看看这两样\n附件:IMG_0412.jpg、报价单.pdf", plain: "看看这两样", attachments: [
            photo,
            .with { $0.kind = .file; $0.name = "报价单.pdf" },
        ])),
        ("row_only_attachments", userRow(id: 13, text: "附件:IMG_0412.jpg", plain: "", attachments: [photo])),
        ("row_reply_with_time", Vela_Remote_V1_Row.with {
            $0.id = 14
            $0.assistant.markdown = "收到了。"
            $0.grouping.placement = .shown
            $0.grouping.turnID = 13
            $0.timeMs = sentAt + 4_000
        }),
        ("thumbnail_request", Vela_Remote_V1_ThumbnailRequest.with { $0.thumbnailID = "thumb-photo"; $0.maxEdge = 512 }),
    ]

    /// 这一节新加的错误:前缀与 gRPC 状态码(`common.proto` 的错误表)
    private static let errors: [[String: String]] = [
        ["reason": "attachment_unavailable", "code": "FAILED_PRECONDITION", "metadata_key": "attachment_ids"],
        ["reason": "attachment_too_large", "code": "INVALID_ARGUMENT"],
        ["reason": "attachment_space_full", "code": "RESOURCE_EXHAUSTED"],
        ["reason": "too_many_requests", "code": "RESOURCE_EXHAUSTED"],
        ["reason": "upload_stalled", "code": "UNAVAILABLE"],
        ["reason": "upload_superseded", "code": "ABORTED"],
        ["reason": "thumbnail_unavailable", "code": "NOT_FOUND"],
    ]

    @Test("附件与时刻的样例与 testdata/attachments.json 一致")
    func samplesMatchTheFile() throws {
        let messages: [[String: Any]] = try Self.samples.map { sample in
            ["name": sample.name,
             "message": try JSONSerialization.jsonObject(with: Data(sample.message.jsonString().utf8)),
             "message_b64": try sample.message.serializedData().base64EncodedString()]
        }
        let tree: [String: Any] = ["scenario": "phone-attachments", "messages": messages, "errors": Self.errors]
        let fresh = try JSONSerialization.data(withJSONObject: tree, options: [.prettyPrinted, .sortedKeys]) + Data("\n".utf8)
        if ProcessInfo.processInfo.environment["VELA_WRITE_ATTACHMENT_SAMPLES"] != nil {
            return try fresh.write(to: Self.sampleURL)
        }
        #expect(try Data(contentsOf: Self.sampleURL) == fresh, "契约有意变了,就带 VELA_WRITE_ATTACHMENT_SAMPLES=1 重跑")
    }

    @Test("错误表里写着样例列的每一种,状态码一致")
    func errorsAreInTheContractTable() throws {
        let table = try String(contentsOf: Self.sampleURL.deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("common.proto"), encoding: .utf8)
        for error in Self.errors {
            let reason = try #require(error["reason"]), code = try #require(error["code"])
            let row = table.split(separator: "\n").first { $0.hasPrefix("//   \(reason) ") }
            #expect(row?.contains("→ \(code) ") == true, "common.proto 的错误表:\(reason)")
        }
    }
}
