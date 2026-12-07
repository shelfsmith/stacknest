// SPDX-License-Identifier: MIT
import Foundation

/// G72（B12）: パッケージのディレクトリ（`.app`・StackNest のライブラリ（`.stacknest`）など、Finder が 1 つのファイルとして見せるもの）の判定。
/// 取り込みの入口（`BookImporter.add`・監視フォルダの `.archive`・ドロップと読み込みのパネル）が
/// これを使い、パッケージを 1 冊のフォルダ本として取り込まない。
public enum PackageDirectory {
    /// `url` がパッケージのディレクトリなら true（`URLResourceValues.isPackage`）。読めないとき・存在しないときは false。
    public static func isPackage(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.isPackageKey]).isPackage) ?? false
    }
}
