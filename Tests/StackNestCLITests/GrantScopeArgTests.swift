// SPDX-License-Identifier: MIT
import Testing
import ArgumentParser
import Foundation
import LibraryServerAPI
@testable import StackNestCLI

@Suite("--scope-json はサーバと同じ厳しさで読む")
struct GrantScopeArgTests {
    private func resolve(json: String) throws -> GrantScope? {
        try GrantScopeArg.resolve(scope: nil, scopeLibraries: nil, scopeJSON: json)
    }

    @Test(arguments: [#"{"library":["x"]}"#, #"{"libraries":null}"#, #"{"libraries":["x"],"extra":1}"#, "not json"])
    func rejectsOtherShapes(_ json: String) {
        #expect(throws: ValidationError.self) { _ = try resolve(json: json) }
    }

    // 回帰: `{}` は全書庫・`libraries` の配列はその書庫。
    @Test func acceptsTheTwoShapes() throws {
        #expect(try resolve(json: "{}") == .all)
        #expect(try resolve(json: #"{"libraries":["a"]}"#) == .libraries(["a"]))
    }
}
