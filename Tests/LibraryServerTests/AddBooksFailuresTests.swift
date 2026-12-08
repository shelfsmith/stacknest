// SPDX-License-Identifier: MIT
import Testing
import Foundation
import Hummingbird
import HummingbirdTesting
import LibraryServerAPI
import AppCore
import StackNestL10n
@testable import LibraryServer

/// G74 §4.2: `add` の応答の `failures`（本ごとの失敗の理由）。
@Suite("POST /books failures (G74)")
struct AddBooksFailuresTests {
    private func makeApp(fixture: TestLibraryFixture) -> some ApplicationProtocol {
        LibraryServerCore(
            config: .init(port: 0, token: "R", editToken: "W", adminTier: true),
            dataSource: StaticLibraryDataSource(libraries: [fixture.servedLibrary()])
        ).buildApplication()
    }

    private func containsJapanese(_ s: String) -> Bool {
        s.unicodeScalars.contains { (0x3040...0x30FF).contains($0.value) || (0x4E00...0x9FFF).contains($0.value) }
    }

    /// 存在しないパス・`.app` のパッケージ・画像の無いフォルダを送り、それぞれの code と英文を確かめる。
    @Test func eachFailureCarriesItsCodeAndEnglishMessage() async throws {
        let fixture = try TestLibraryFixture(name: "AddFailures", bookCount: 0)
        defer { fixture.cleanup() }
        let lib = fixture.servedLibrary()
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("g74-add-failures-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let missing = root.appendingPathComponent("missing.zip").path
        let package = root.appendingPathComponent("x.app")
        try FileManager.default.createDirectory(at: package, withIntermediateDirectories: true)
        let emptyFolder = root.appendingPathComponent("text-only")
        try FileManager.default.createDirectory(at: emptyFolder, withIntermediateDirectories: true)
        try Data("hello".utf8).write(to: emptyFolder.appendingPathComponent("readme.txt"))

        let body = try JSONEncoder().encode(AddBooksRequestDTO(paths: [missing, package.path, emptyFolder.path]))
        try await makeApp(fixture: fixture).test(.router) { client in
            try await client.execute(
                uri: "/api/v1/libraries/\(lib.uuid)/books",
                method: .post,
                headers: [.authorization: "Bearer W", .contentType: "application/json", .acceptLanguage: "en"],
                body: .init(bytes: Array(body))
            ) { response in
                #expect(response.status == .ok)
                let reply = try JSONDecoder().decode(AddBooksReplyDTO.self, from: Data(buffer: response.body))
                #expect(reply.failed == [missing, package.path, emptyFolder.path])
                #expect(reply.failures.map(\.path) == reply.failed)
                #expect(reply.failures.map(\.code) == ["file_not_found", "is_package", "folder_has_no_importable_pages"])
                for f in reply.failures {
                    #expect(!f.message.isEmpty)
                    #expect(!containsJapanese(f.message), "\(f.code): \(f.message)")
                }
                #expect(reply.failures[0].message == L10n.addBookFailureMessage(code: "file_not_found", lang: .en))
            }
            // 日本語を求めれば日本語の文（code は言語で変わらない）。
            try await client.execute(
                uri: "/api/v1/libraries/\(lib.uuid)/books",
                method: .post,
                headers: [.authorization: "Bearer W", .contentType: "application/json", .acceptLanguage: "ja"],
                body: .init(bytes: Array(body))
            ) { response in
                let reply = try JSONDecoder().decode(AddBooksReplyDTO.self, from: Data(buffer: response.body))
                #expect(reply.failures.map(\.code) == ["file_not_found", "is_package", "folder_has_no_importable_pages"])
                #expect(reply.failures.allSatisfy { containsJapanese($0.message) })
            }
        }
    }

    /// `BookImportError` 以外は `other` で、文は定型文（元の Error の文を載せない）。
    @Test func otherErrorsUseAFixedSentence() {
        struct Leaky: LocalizedError { var errorDescription: String? { "secret /private/detail" } }
        let f = LibraryServerCore.addBookFailure(path: "/a.zip", error: Leaky())
        #expect(f.path == "/a.zip")
        #expect(f.code == "other")
        #expect(!f.message.contains("secret"))
        #expect(f.message == L10n.addBookFailureMessage(code: "other"))
        #expect(LibraryServerCore.addBookFailure(path: "/b", error: BookImportError.fileNotFound).code == "file_not_found")
        #expect(LibraryServerCore.addBookFailure(path: "/b", error: BookImportError.isPackage).code == "is_package")
        #expect(LibraryServerCore.addBookFailure(path: "/b", error: BookImportError.folderHasNoImportablePages).code
                == "folder_has_no_importable_pages")
    }

    /// 古いサーバ（`failures` の無い応答）を decode すると `failures == []`。
    @Test func replyWithoutFailuresDecodesAsEmpty() throws {
        let json = #"{"addedIDs":[1],"alreadyPresent":[],"failed":["/x.zip"]}"#
        let reply = try JSONDecoder().decode(AddBooksReplyDTO.self, from: Data(json.utf8))
        #expect(reply.failed == ["/x.zip"])
        #expect(reply.failures == [])
    }

    /// 4 つの code の文は日英ともに空でなく、知らない code は `other` の文になる。
    @Test func messagesExistInBothLanguages() {
        for code in ["file_not_found", "folder_has_no_importable_pages", "is_package", "other"] {
            #expect(containsJapanese(L10n.addBookFailureMessage(code: code, lang: .ja)))
            let en = L10n.addBookFailureMessage(code: code, lang: .en)
            #expect(!en.isEmpty && !containsJapanese(en))
        }
        #expect(L10n.addBookFailureMessage(code: "nope", lang: .en) == L10n.addBookFailureMessage(code: "other", lang: .en))
    }
}
