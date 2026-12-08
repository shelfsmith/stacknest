// SPDX-License-Identifier: MIT
import Testing
@testable import LibraryStore

@Suite("RegexSearchQuery")
struct RegexSearchQueryTests {
    // MARK: - not regex mode

    @Test func plainTextIsNotRegex() throws {
        #expect(try RegexSearchQuery.parse("abc") == nil)
        #expect(try RegexSearchQuery.parse("#12") == nil)
        #expect(try RegexSearchQuery.parse("a/b/") == nil)
    }

    // MARK: - terms

    @Test func bareTermHasNoField() throws {
        #expect(try RegexSearchQuery.parse("/^山/") == [.init(field: nil, pattern: "^山")])
    }

    @Test func fieldTermsAreANDedInOrder() throws {
        let terms = try RegexSearchQuery.parse("author:/^山/ genre:/漫画/")
        #expect(terms == [
            .init(field: .author, pattern: "^山"),
            .init(field: .genre, pattern: "漫画"),
        ])
    }

    @Test func fieldNameIsCaseInsensitive() throws {
        #expect(try RegexSearchQuery.parse("Author:/x/") == [.init(field: .author, pattern: "x")])
        #expect(try RegexSearchQuery.parse("KEYWORDA:/x/") == [.init(field: .keywordA, pattern: "x")])
    }

    @Test func escapedSlashIsUnescapedAndSpacesAreKept() throws {
        #expect(try RegexSearchQuery.parse("/a\\/b c/") == [.init(field: nil, pattern: "a/b c")])
    }

    @Test func otherBackslashesPassThrough() throws {
        #expect(try RegexSearchQuery.parse("/\\d+/") == [.init(field: nil, pattern: "\\d+")])
        // `\\` is one escaped backslash; the following `/` closes the term.
        #expect(try RegexSearchQuery.parse("/a\\\\/") == [.init(field: nil, pattern: "a\\\\")])
    }

    @Test func patternIsNFCNormalized() throws {
        let nfd = "\u{30CF}\u{309A}"  // ハ + combining semi-voiced mark
        #expect(try RegexSearchQuery.parse("/\(nfd)/") == [.init(field: nil, pattern: "\u{30D1}")])
    }

    // MARK: - errors

    @Test func emptyPatternThrows() {
        #expect(throws: SearchQueryError.emptyPattern) { try RegexSearchQuery.parse("//") }
    }

    @Test func unknownFieldThrows() {
        #expect(throws: SearchQueryError.unknownField("foo")) { try RegexSearchQuery.parse("foo:/x/") }
    }

    @Test func snakeCaseFieldIsNotAccepted() throws {
        // Only camelCase names are accepted; `_` is not a letter, so this is not regex syntax at all.
        #expect(try RegexSearchQuery.parse("keyword_a:/x/") == nil)
        #expect(throws: SearchQueryError.unknownField("keywordaa")) {
            try RegexSearchQuery.parse("keywordaa:/x/")
        }
    }

    @Test func urlLikeTextIsTreatedAsUnknownField() {
        // Design §4.1: `<letters>:/` enters regex mode, so a URL is an unknown field (accepted).
        #expect(throws: SearchQueryError.unknownField("http")) { try RegexSearchQuery.parse("http://x") }
    }

    @Test(arguments: ["/(ab/", "/abc", "/a/ xyz", "/a/b"])
    func malformedQueryThrowsInvalidPattern(_ query: String) {
        do {
            _ = try RegexSearchQuery.parse(query)
            Issue.record("expected throw for \(query)")
        } catch {
            guard case .invalidPattern = error else {
                Issue.record("expected invalidPattern, got \(error)")
                return
            }
        }
    }

    @Test func brokenPatternCarriesUserPattern() {
        #expect(throws: SearchQueryError.invalidPattern("(ab")) { try RegexSearchQuery.parse("/(ab/") }
    }

    @Test func termLongerThan256Throws() throws {
        let ok = String(repeating: "a", count: 256)
        #expect(try RegexSearchQuery.parse("/\(ok)/") == [.init(field: nil, pattern: ok)])
        let long = String(repeating: "a", count: 257)
        #expect(throws: SearchQueryError.patternTooLong) { try RegexSearchQuery.parse("/\(long)/") }
    }

    @Test func queryLongerThan1024Throws() throws {
        let term = "/" + String(repeating: "a", count: 250) + "/"  // 252 chars
        let base = Array(repeating: term, count: 4).joined(separator: " ")  // 1011 chars
        let ok = base + " /" + String(repeating: "b", count: 10) + "/"  // 1024
        #expect(ok.count == 1024)
        #expect(try RegexSearchQuery.parse(ok)?.count == 5)
        let tooLong = base + " /" + String(repeating: "b", count: 11) + "/"  // 1025
        #expect(tooLong.count == 1025)
        #expect(throws: SearchQueryError.patternTooLong) { try RegexSearchQuery.parse(tooLong) }
    }

    // MARK: - error codes

    @Test func errorCodes() {
        #expect(SearchQueryError.invalidPattern("x").code == "invalid_pattern")
        #expect(SearchQueryError.unknownField("x").code == "unknown_field")
        #expect(SearchQueryError.emptyPattern.code == "empty_pattern")
        #expect(SearchQueryError.patternTooLong.code == "pattern_too_long")
        #expect(SearchQueryError.timedOut.code == "search_timed_out")
        #expect(SearchQueryError.pathNotAllowed.code == "path_not_allowed")
    }

    // MARK: - looksLikeRegex

    @Test func looksLikeRegex() {
        #expect(RegexSearchQuery.looksLikeRegex("/a"))
        #expect(RegexSearchQuery.looksLikeRegex("title:/"))
        #expect(!RegexSearchQuery.looksLikeRegex("abc"))
        #expect(!RegexSearchQuery.looksLikeRegex("#1"))
    }
}
