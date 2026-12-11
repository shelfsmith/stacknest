// SPDX-License-Identifier: MIT
import Testing
import Foundation
import StackNestL10n
@testable import StackNestCLI

/// Human-readable output drops control characters from server-provided strings.
@Suite("Terminal-safe human output")
struct TerminalSafeTests {
    @Test func dropsC0ExceptTabAndDELAndC1() {
        #expect(terminalSafe("a\u{1B}[31mb") == "a[31mb")
        #expect(terminalSafe("a\u{07}b") == "ab")
        #expect(terminalSafe("a\u{7F}b") == "ab")
        #expect(terminalSafe("a\u{9B}b\u{80}c\u{9F}") == "abc")
        #expect(terminalSafe("a\u{00}b") == "ab")
        #expect(terminalSafe("a\tb") == "a\tb")
    }

    @Test func libraryArgumentErrorsDropControlCharacters() {
        L10nLang.$requestOverride.withValue(.ja) {
            let notFound = libraryNotFoundLine("x\u{1B}]2;t\u{07}\u{9B}y")
            #expect(notFound == "エラー: ライブラリ「x]2;ty」が見つかりません。\n")
            let ambiguous = ambiguousLibraryLine("a\u{1B}[31mb\nc")
            #expect(!ambiguous.contains("\u{1B}"))
            #expect(ambiguous.contains("「a[31mb c」"))
        }
    }

    @Test func fullScanModeErrorDropsControlCharacters() {
        L10nLang.$requestOverride.withValue(.ja) {
            let line = fullScanModeErrorLine("x\u{1B}]2;t\u{07}\u{9B}y")
            #expect(line == "エラー: --mode は unchecked/all/damaged のいずれかです（指定値: x]2;ty）\n")
        }
    }

    @Test func singleLineTurnsLineBreaksIntoSpaces() {
        #expect(terminalSafe("a\nb") == "a b")
        #expect(terminalSafe("a\rb") == "a b")
        #expect(terminalSafe("a\r\nb") == "a b")
    }

    @Test func multilineKeepsLineBreaks() {
        #expect(terminalSafe("a\nb\u{1B}c", multiline: true) == "a\nbc")
        #expect(terminalSafe("a\r\nb", multiline: true) == "a\nb")
        #expect(terminalSafe("a\rb", multiline: true) == "a\nb")
        #expect(terminalSafe("a\tb", multiline: true) == "a\tb")
    }

    @Test func leavesOrdinaryTextAlone() {
        #expect(terminalSafe("日本語の書名 📚 第1巻") == "日本語の書名 📚 第1巻")
        #expect(terminalSafe("日本語\n📚", multiline: true) == "日本語\n📚")
        #expect(terminalSafe("") == "")
    }

    @Test func listLinesFromResponseHaveNoControlCharacters() throws {
        let json = #"{"items":[{"id":1,"title":"A\u001b]0;x\u0007B","author":"C\nD","rating":0,"unseen":false,"#
            + #""bookType":0,"dateAdded":"2026-01-01T00:00:00Z","hasCover":false}],"#
            + #""total":1,"page":1,"perPage":100}"#
        let lines = try L10nLang.$requestOverride.withValue(.ja) {
            try List.humanLines(from: Data(json.utf8))
        }
        #expect(lines.first == "1\tA]0;xB\tC D")
    }

    @Test func detailLinesKeepMemoLineBreaks() throws {
        let json = #"{"id":2,"title":"T\u009b2J","memo":"m1\nm2\u001b","rating":0,"unseen":false,"#
            + #""bookType":0,"fileType":0,"dateAdded":"2026-01-01T00:00:00Z"}"#
        let lines = try Detail.humanLines(from: Data(json.utf8))
        #expect(lines.contains("title:    T2J"))
        #expect(lines.contains("memo:     m1\nm2"))
    }
}
