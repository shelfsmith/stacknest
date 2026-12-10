// SPDX-License-Identifier: MIT
import Testing
import ArgumentParser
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
