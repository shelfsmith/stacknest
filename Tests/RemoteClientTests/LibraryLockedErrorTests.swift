// SPDX-License-Identifier: MIT
import Testing
import Foundation
@testable import RemoteClient

/// G25d: 403 のうち「施錠ゲートによる拒否」と「権限不足」を区別する。
///
/// 区別が要る理由: 施錠ゲートの 403 はクライアントが保持しているライブラリトークンが
/// **失効した**ことを意味するので、トークンを捨てて解錠フォームを出し直す必要がある。
/// 一方で権限不足（閲覧トークンで編集を試みた等）の 403 でトークンを捨てると、
/// 単に権限が無いだけのユーザーを解錠フォームへ飛ばしてしまう。
@Suite("403 の種別判定（施錠ゲート vs 権限不足）")
struct LibraryLockedErrorTests {
    @Test("施錠ゲートの印がある 403 は libraryLocked")
    func lockedGateIsDistinguished() {
        #expect(RemoteClientError.forbidden(headers: ["X-Library-Locked": "1"]) == .libraryLocked)
    }

    @Test("印が無い 403 は従来どおり forbidden（権限不足）")
    func plainForbiddenStaysForbidden() {
        #expect(RemoteClientError.forbidden(headers: [:]) == .forbidden)
        #expect(RemoteClientError.forbidden(headers: ["Content-Type": "application/json"]) == .forbidden)
    }

    @Test("ヘッダ名の大文字小文字を問わない")
    func headerLookupIsCaseInsensitive() {
        #expect(RemoteClientError.forbidden(headers: ["x-library-locked": "1"]) == .libraryLocked)
    }

    @Test("印の値が 1 以外なら施錠ゲートとみなさない")
    func onlyExplicitFlagCounts() {
        #expect(RemoteClientError.forbidden(headers: ["X-Library-Locked": "0"]) == .forbidden)
    }
    @Test("本文に code と message がある 403 は、それを持つ")
    func forbiddenErrorCarriesServerCode() {
        let body = Data(#"{"error":{"message":"not allowed here","code":"path_operations_disabled"}}"#.utf8)
        #expect(RemoteClientError.forbidden(headers: [:], body: body)
                == .forbiddenWithReason(code: "path_operations_disabled", message: "not allowed here"))
    }

    @Test("本文に code が無い・読めない 403 は今までどおり forbidden")
    func uncodedBodyStaysForbidden() {
        #expect(RemoteClientError.forbidden(headers: [:], body: Data(#"{"error":{"message":"Forbidden"}}"#.utf8)) == .forbidden)
        #expect(RemoteClientError.forbidden(headers: [:], body: Data("nope".utf8)) == .forbidden)
        #expect(RemoteClientError.forbidden(headers: [:], body: Data()) == .forbidden)
    }

    @Test("施錠ゲートの印は本文より先に見る")
    func lockedFlagWinsOverBody() {
        let body = Data(#"{"error":{"message":"m","code":"path_operations_disabled"}}"#.utf8)
        #expect(RemoteClientError.forbidden(headers: ["X-Library-Locked": "1"], body: body) == .libraryLocked)
    }

    @Test("パスワード違いの印がある 403 は wrongPassword（ヘッダ名の大文字小文字は問わない）")
    func passwordRefusalIsDistinguished() {
        #expect(RemoteClientError.refusalHeader == "X-StackNest-Refusal")
        #expect(RemoteClientError.forbidden(headers: ["X-StackNest-Refusal": "password"]) == .wrongPassword)
        #expect(RemoteClientError.forbidden(headers: ["x-stacknest-refusal": "password"], body: Data()) == .wrongPassword)
        #expect(RemoteClientError.forbidden(headers: ["X-StackNest-Refusal": "other"]) == .forbidden)
    }

    @Test("施錠ゲートの印が両方あれば libraryLocked")
    func lockedFlagWinsOverPasswordRefusal() {
        #expect(RemoteClientError.forbidden(headers: ["X-StackNest-Refusal": "password", "X-Library-Locked": "1"])
                == .libraryLocked)
    }
}
