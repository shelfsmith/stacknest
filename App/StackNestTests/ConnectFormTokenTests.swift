// SPDX-License-Identifier: MIT
import Testing
@testable import StackNest

/// 接続の画面のトークン。伏せて表示するので、貼り付けて付いた空白や改行は画面では分からない。
@MainActor
@Suite("接続の画面のトークン")
struct ConnectFormTokenTests {
    @Test("前後の空白と改行を落とし、中は変えない", arguments: [
        ("abc", "abc"), ("  abc\n", "abc"), ("\r\n\tabc ", "abc"), ("a b", "a b"), (" \n\t ", ""), ("", ""),
    ])
    func surroundingWhitespaceIsRemoved(_ input: String, _ expected: String) {
        #expect(ConnectFormView.trimmedToken(input) == expected)
    }
}
