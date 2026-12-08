// SPDX-License-Identifier: MIT
import Foundation
import AppCore
import EPUBAdapter
import RemoteClient

/// G74: ローカル（`AppState`）とオフライン（`OfflineLibraryView`）で内蔵ビューアを開く途中の
/// await の結果を分ける。取り消し（`Cancellation.isCancellation(error)` または呼んだ側の
/// `Task.isCancelled`）を「開けない本」と分け、呼び手が外部ビューアへ逃がさず・窓も出さずに
/// やめられるようにする。窓を出す・外部ビューアへ渡すのは呼び手で、ここは分けるだけ。
enum BuiltInOpenSteps {
    /// `EPUBReading.openImageBook` の結果。
    enum ImageBookProbe {
        /// 全ページ画像の EPUB。判定で開いた handle をそのまま使う。
        case imageBook(any EPUBImageBookReading)
        /// 画像本ではない（テキストを含む EPUB）。
        case notImageBook
        /// 判定に失敗した（取り消しではない）。呼び手は今までどおり EPUB の窓へ回す。
        case failed(any Error)
        /// 取り消された（handle が返った後で取り消されていた場合も含む）。
        case cancelled
    }

    /// 画像本 EPUB かを判定する。取り消しは `.cancelled` に分ける。
    static func probeImageBook(reader: any EPUBReading, url: URL) async -> ImageBookProbe {
        do {
            let handle = try await reader.openImageBook(url: url)
            // 取り消しに気づかない読み手が遅れて返しても、後から窓を開かない。
            if Task.isCancelled { return .cancelled }
            guard let handle else { return .notImageBook }
            return .imageBook(handle)
        } catch {
            // ViewerWindowController の `catch is CancellationError` → 総称の catch で `Task.isCancelled` と同じ形。
            if Cancellation.isCancellation(error) || Task.isCancelled { return .cancelled }
            return .failed(error)
        }
    }

    /// 内蔵ビューアに載せる前のページ数の確かめの結果。
    enum PageCountCheck {
        case ready(pageCount: Int, damageNote: String?)
        /// ページ数を読めなかった（取り消しではない）。呼び手は今までどおり外部ビューアへ。
        case threw(any Error)
        /// 0 ページ。呼び手は今までどおり外部ビューアへ。
        case noPages
        /// 取り消された（ページ数が返った後で取り消されていた場合も含む）。
        case cancelled
    }

    /// ページ数と破損の注意文を読む。取り消しは `.cancelled` に分ける。
    static func checkPageCount(of content: any BookContent) async -> PageCountCheck {
        let pageCount: Int
        do {
            pageCount = try await content.pageCount
        } catch {
            if Cancellation.isCancellation(error) || Task.isCancelled { return .cancelled }
            return .threw(error)
        }
        // 取り消された後の 0 ページ・遅い成功も「開けない本」にせず、窓も出さない。
        if Task.isCancelled { return .cancelled }
        guard pageCount > 0 else { return .noPages }
        // G26: 破損（打ち切り読み）の注意文は content と一緒に確定させてビューアへ渡す。
        let damageNote = await content.damageNote
        if Task.isCancelled { return .cancelled }
        return .ready(pageCount: pageCount, damageNote: damageNote)
    }

    /// EPUB の窓の reader の用意（`makeReaderView` など）の結果。
    enum ReaderPreparation {
        case ready(EPUBReaderWindowController.PreparedBook)
        /// 用意に失敗した（取り消しではない）。呼び手は今までどおり外部ビューアへ。
        case failed(any Error)
        /// 取り消された。用意ができた後で取り消されていたら、ここで reader を外してから返す（後から窓を開かない）。
        case cancelled
    }

    /// EPUB の窓の reader を用意する。取り消しは `.cancelled` に分ける。
    @MainActor
    static func prepareReader(_ prepare: () async throws -> EPUBReaderWindowController.PreparedBook) async
        -> ReaderPreparation {
        do {
            let prepared = try await prepare()
            // 取り消しに気づかない用意が遅れて終わっても、窓に載せずに外す（後から窓を開かない）。
            if Task.isCancelled {
                prepared.reader.tearDown()
                return .cancelled
            }
            return .ready(prepared)
        } catch {
            if Cancellation.isCancellation(error) || Task.isCancelled { return .cancelled }
            return .failed(error)
        }
    }
}
