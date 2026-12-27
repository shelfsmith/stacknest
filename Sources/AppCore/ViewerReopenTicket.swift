// SPDX-License-Identifier: MIT
import CryptoKit
import Foundation
import StackNestViewerKitCore

/// 開き直しの券の中身。どの本を、どの外部ビューアに渡したか。
///
/// `description`・`dump` は値を伏せる（ログや試験の失敗の文に残さないため）。`Codable` の書き出しには値がそのまま入る。
public struct ViewerReopenClaim: Sendable, Hashable, Codable {
    public let libraryUUID: String
    public let bookID: Int
    /// 渡したときの本の印（`ViewerTokenRecord.bookStamp(dateAdded:)`）。本の番号は使い回されうるので、いっしょに照らす。
    public let bookStamp: String
    /// 渡した先の外部ビューアの bundle id。
    public let viewerBundleIdentifier: String

    public init(libraryUUID: String, bookID: Int, bookStamp: String, viewerBundleIdentifier: String) {
        self.libraryUUID = libraryUUID
        self.bookID = bookID
        self.bookStamp = bookStamp
        self.viewerBundleIdentifier = viewerBundleIdentifier
    }
}

extension ViewerReopenClaim: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public var description: String { "ViewerReopenClaim(<redacted>)" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: [("claim", "<redacted>")], displayStyle: .struct) }
}

/// 開き直しの券を作り、確かめる。
///
/// 券は、外部ビューアが前に渡された本を後で開き直すよう StackNest に頼むための文字列。一覧は保存せず、秘密
/// （`ServerPreferences.viewerReopenSecretIfPresent`）による署名で確かめる。秘密を作り直すと、前の券はどれも通らない。
///
/// 形は `base64url(中身の JSON) + "." + base64url(HMAC-SHA256)`。署名の対象は、用途を示す頭と前半の文字列。
/// 文字と長さは部品の `StackNestReopenTicket` の約束に収まる。
public struct ViewerReopenTicketSigner: Sendable {
    /// 署名の対象の頭（用途と作り方の版）。作り方を変えるときは別の頭にする。
    private static let context = "stacknest.viewer-reopen.v1\n"

    /// 秘密の長さ（バイト）。
    static let secretLength = 32

    /// 秘密の長さが違うときは nil で、券を作らず、どの券も通さない。
    private let key: SymmetricKey?

    /// `secret` は 32 バイト（`ServerPreferences.viewerReopenSecretIfPresent` の値）。
    public init(secret: Data) {
        key = secret.count == Self.secretLength ? SymmetricKey(data: secret) : nil
    }

    /// 券を作る。同じ中身からはいつも同じ券になる。部品が受け取れる長さ（2048 文字）を超えるときと、秘密の長さが違うときは nil。
    public func ticket(for claim: ViewerReopenClaim) -> String? {
        guard let key else { return nil }
        let encoder = JSONEncoder()
        // Fixed key order: the same claim must always produce the same ticket.
        encoder.outputFormatting = [.sortedKeys]
        guard let json = try? encoder.encode(claim) else { return nil }
        let payload = Self.base64URL(json)
        let code = HMAC<SHA256>.authenticationCode(for: Self.signedData(payload), using: key)
        let ticket = payload + "." + Self.base64URL(Data(code))
        return ticket.utf8.count <= StackNestReopenTicket.maxTokenLength ? ticket : nil
    }

    /// 券を確かめて中身を返す。長さ・形・署名のどれかが合わなければ nil（理由は区別しない）。
    /// 中身の JSON は、署名が合ってから読む。
    public func claim(from ticket: String) -> ViewerReopenClaim? {
        guard let key, ticket.utf8.count <= StackNestReopenTicket.maxTokenLength else { return nil }
        let parts = ticket.utf8.split(separator: UInt8(ascii: "."), omittingEmptySubsequences: false)
        guard parts.count == 2,
              let payload = String(parts[0]), let signature = String(parts[1]),
              let json = Self.data(base64URL: payload), let code = Self.data(base64URL: signature),
              // Constant-time comparison.
              HMAC<SHA256>.isValidAuthenticationCode(code, authenticating: Self.signedData(payload), using: key)
        else { return nil }
        return try? JSONDecoder().decode(ViewerReopenClaim.self, from: json)
    }

    private static func signedData(_ payload: String) -> Data { Data((context + payload).utf8) }

    private static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    /// 空でない base64url を読む。書き直した文字列が元と同じものだけを受ける（同じ値の別の書き方を通さない）。
    private static func data(base64URL text: String) -> Data? {
        guard !text.isEmpty else { return nil }
        let base64 = text
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let padding = String(repeating: "=", count: (4 - base64.utf8.count % 4) % 4)
        // Compare bytes: String equality would also accept canonically equivalent characters.
        guard let data = Data(base64Encoded: base64 + padding),
              base64URL(data).utf8.elementsEqual(text.utf8) else { return nil }
        return data
    }
}

/// 秘密を `print`・`dump`・`String(reflecting:)` に出さない。
extension ViewerReopenTicketSigner: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public var description: String { "ViewerReopenTicketSigner(secret: <redacted>)" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: [("secret", "<redacted>")], displayStyle: .struct) }
}
