#!/bin/bash
#
# install-app-package-resolved.sh
#
# App/Package.resolved（App のプロジェクトが解決する全部の pin。Sparkle を含む）を、xcodegen が
# 生成したプロジェクトの workspace（App/StackNest.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/）へ写す。
#
# 生成したプロジェクトは git 管理外なので、workspace に Package.resolved が無い。そのままだと Xcode は
# ルートの Package.resolved を読み書きし、App だけが使う Sparkle の pin を足してルートを書き換える。
# 写しておけば Xcode はこちらを読み、`-onlyUsePackageVersionsFromResolvedFile` で版のずれを失敗にできる（G70）。
#
# 使い方: xcodegen generate の後に、引数なしで実行する（どこから実行してもリポジトリの根を基準にする）。
# 終了コード: 0 = 写した / 1 = プロジェクトが無い（xcodegen が先）か写せなかった。

set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
src="$root/App/Package.resolved"
project="$root/App/StackNest.xcodeproj"
dest_dir="$project/project.xcworkspace/xcshareddata/swiftpm"

if [ ! -d "$project" ]; then
    echo "install-app-package-resolved: run xcodegen first" >&2
    exit 1
fi
if [ ! -f "$src" ]; then
    echo "install-app-package-resolved: missing $src" >&2
    exit 1
fi

mkdir -p "$dest_dir"
cp "$src" "$dest_dir/Package.resolved"
echo "install-app-package-resolved: copied App/Package.resolved to ${dest_dir#"$root"/}/Package.resolved"
