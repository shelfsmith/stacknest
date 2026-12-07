// SPDX-License-Identifier: MIT
import Testing
import Foundation
@testable import AppCore

/// G72（B12）: パッケージのディレクトリ（`.app`・書庫など）の判定。
/// URL はディレクトリを作った**後に**組む（作る前の URL に resource value が残るのを避ける）。
@Suite("PackageDirectory")
struct PackageDirectoryTests {
    @Test("x.app はパッケージ、普通のフォルダとファイルと存在しないものは違う")
    func detectsPackageDirectories() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("g72-pkg-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root.appendingPathComponent("x.app"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("plain"), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: root.appendingPathComponent("a.cbz"))

        #expect(PackageDirectory.isPackage(root.appendingPathComponent("x.app")))
        #expect(!PackageDirectory.isPackage(root.appendingPathComponent("plain")))
        #expect(!PackageDirectory.isPackage(root.appendingPathComponent("a.cbz")))
        #expect(!PackageDirectory.isPackage(root.appendingPathComponent("missing.app")))
    }
}
