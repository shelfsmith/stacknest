// SPDX-License-Identifier: MIT
import Testing
import ArgumentParser
import Foundation
import StackNestL10n
@testable import StackNestCLI

@Suite("サブコマンドのパース健全性（--help が ArgumentParser 検証を通る）")
struct CommandParsingTests {
    /// 全 leaf サブコマンドのパス（`--help` を付けて parseAsRoot に渡す）。
    static let commands: [[String]] = [
        ["libraries"], ["list"], ["add"], ["rm"], ["set"], ["detail"], ["facets"],
        ["shelves"], ["me"], ["unlock"], ["relink"], ["dedup"],
        ["shelf", "create"], ["shelf", "rm"], ["shelf", "rename"],
        ["shelf", "conditions-get"], ["shelf", "conditions-set"],
        ["shelf", "add-books"], ["shelf", "remove-books"],
        ["watch", "get"], ["watch", "set"], ["watch", "scan-now"], ["watch", "import-existing"],
        ["lock", "set"], ["lock", "clear"],
        ["import-config", "get"], ["import-config", "set"],
        ["import-config-global", "get"], ["import-config-global", "set"],
        ["grant", "list"], ["grant", "create"], ["grant", "update"], ["grant", "rm"],
        ["stamp"], ["stamp-definitions", "get"], ["stamp-definitions", "set"],
        ["label", "get"], ["label", "set"],
    ]

    @Test(arguments: commands)
    func helpParsesWithoutValidationError(_ path: [String]) {
        do {
            _ = try Stacknest.parseAsRoot(path + ["--help"])
            // --help は通常 throw する（CleanExit）。例外なく返る場合も成功扱い。
        } catch {
            let code = Stacknest.exitCode(for: error)
            #expect(code == .success,
                    "サブコマンド \(path.joined(separator: " ")) のパースに失敗: \(Stacknest.fullMessage(for: error))")
        }
    }

    /// G72 B19②: `watch scan-now --library X` が解析できる。
    @Test func watchScanNowParsesLibrary() throws {
        let cmd = try Stacknest.parseAsRoot(["watch", "scan-now", "--library", "X"])
        let scan = try #require(cmd as? WatchScanNow)
        #expect(scan.common.library == "X")
    }

    /// G72 B19②: `watch import-existing --library X --folder-id F` が解析でき、--folder-id は必須。
    @Test func watchImportExistingParsesFolderID() throws {
        let cmd = try Stacknest.parseAsRoot(["watch", "import-existing", "--library", "X", "--folder-id", "F"])
        let ie = try #require(cmd as? WatchImportExisting)
        #expect(ie.common.library == "X")
        #expect(ie.folderID == "F")
        #expect(throws: (any Error).self) {
            _ = try Stacknest.parseAsRoot(["watch", "import-existing", "--library", "X"])
        }
    }
}

/// 管理者だけができるコマンドは、説明の末尾に (admin) を付ける。
@Suite("管理者のコマンドの説明")
struct AdminCommandAbstractTests {
    @Test func relinkAbstractSaysAdmin() {
        #expect(Relink.configuration.abstract.hasSuffix("(admin)"))
    }
}

@Suite("relink の新しいパス")
struct RelinkNewPathTests {
    private func expected(_ relative: String) -> String {
        URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent(relative).standardizedFileURL.path
    }

    @Test func relativePathIsSentAsAbsolute() throws {
        let cmd = try #require(try Stacknest.parseAsRoot(["relink", "7", "--new-path", "rel/x.cbz"]) as? Relink)
        #expect(cmd.requestNewPath.hasPrefix("/"))
        #expect(cmd.requestNewPath == expected("rel/x.cbz"))
    }

    @Test func dotSegmentsAreNormalized() throws {
        let cmd = try #require(try Stacknest.parseAsRoot(["relink", "7", "--new-path", "/a/b/../c.cbz"]) as? Relink)
        #expect(cmd.requestNewPath == "/a/c.cbz")
    }

    @Test func emptyNewPathIsAValidationError() {
        do {
            _ = try Stacknest.parseAsRoot(["relink", "7", "--new-path", ""])
            Issue.record("expected a validation error for an empty --new-path")
        } catch {
            #expect(Stacknest.exitCode(for: error) == .validationFailure)
            #expect(Stacknest.message(for: error).contains("--new-path"))
        }
    }

    @Test func emptyNewPathSendsNoRequest() throws {
        let server = try RedirectingServer(redirectPath: "/unused")
        defer { server.stop() }
        try #require(server.port != 0)
        #expect(throws: (any Error).self) {
            var cmd = try Stacknest.parseAsRoot(["relink", "7", "--new-path", "",
                                                 "--url", "http://127.0.0.1:\(server.port)", "--token", "t"])
            try cmd.run()
        }
        #expect(server.paths.isEmpty)
    }
}

@Suite("add の空のパス")
struct AddEmptyPathTests {
    @Test(arguments: [[""], ["a.zip", ""]])
    func emptyPathIsAValidationError(_ paths: [String]) {
        do {
            _ = try Stacknest.parseAsRoot(["add", "--"] + paths)
            Issue.record("expected a validation error for an empty path")
        } catch {
            #expect(Stacknest.exitCode(for: error) == .validationFailure)
        }
    }

    @Test func emptyPathSendsNoRequest() throws {
        let server = try RedirectingServer(redirectPath: "/unused")
        defer { server.stop() }
        try #require(server.port != 0)
        #expect(throws: (any Error).self) {
            var cmd = try Stacknest.parseAsRoot(["add", "--url", "http://127.0.0.1:\(server.port)",
                                                 "--token", "t", "--", ""])
            try cmd.run()
        }
        #expect(server.paths.isEmpty)
    }
}

@Suite("コマンド行の秘密の警告")
struct SecretArgumentWarningTests {
    @Test(arguments: [
        ["--token", "T", "me"], ["me", "--token=T"],
        ["unlock", "--password", "p"], ["unlock", "--password=p"],
        ["lock", "clear", "--current-password", "p"], ["lock", "set", "--current-password=p", "--password-stdin"],
    ])
    func secretOptionOnTheCommandLineWarns(_ args: [String]) {
        L10nLang.$requestOverride.withValue(.ja) {
            let text = secretArgumentWarnings(args)
            #expect(text.hasPrefix("警告: "))
            #expect(text.hasSuffix("\n"))
            #expect(text.split(separator: "\n").count == 1)
        }
    }

    @Test(arguments: [
        ["me"], ["unlock", "--password-stdin"], ["lock", "clear", "--current-password-stdin"],
        ["set", "1", "--title=--token"], ["add", "--", "--token"], ["list", "--tokens"],
    ])
    func otherArgumentsDoNotWarn(_ args: [String]) {
        #expect(secretArgumentWarnings(args) == "")
    }

    @Test func warningNamesTheOptionAndTheAlternative() {
        L10nLang.$requestOverride.withValue(.en) {
            let token = secretArgumentWarnings(["me", "--token", "T"])
            #expect(token.hasPrefix("Warning: "))
            #expect(token.contains("--token"))
            #expect(token.contains("STACKNEST_TOKEN"))
            let pw = secretArgumentWarnings(["lock", "set", "--password=p", "--current-password=c"])
            #expect(pw.contains("--password ") && pw.contains("--password-stdin"))
            #expect(pw.contains("--current-password ") && pw.contains("--current-password-stdin"))
            #expect(pw.split(separator: "\n").count == 2)
        }
    }

    @Test func eachOptionWarnsOnce() {
        #expect(secretArgumentWarnings(["--token", "a", "--token=b"]).split(separator: "\n").count == 1)
    }

    @Test func warningDoesNotRepeatTheValue() {
        #expect(!secretArgumentWarnings(["me", "--token=SECRETVALUE"]).contains("SECRETVALUE"))
    }
}
