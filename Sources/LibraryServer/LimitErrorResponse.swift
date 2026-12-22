// SPDX-License-Identifier: MIT
import HTTPTypes
import LibraryServerAPI
import StackNestL10n

/// 上限で断るときの応答を組む。文は呼んだ時点の言語で決まるので、ハンドラの中で呼ぶ。
/// - Parameters:
///   - limit: 文に出す上限。文に上限が入る code（条件・長さ・棚の数）では必ず渡す。
///   - retryAfter: `Retry-After` に載せる秒数。`busy` で渡す。
func limitError(_ code: RequestLimitCode, limit: Int? = nil, retryAfter: Int? = nil) -> CodedErrorResponse {
    let status: HTTPResponse.Status
    let message: String
    switch code {
    case .busy:
        status = .serviceUnavailable
        message = L10n.text("サーバが混み合っています。少し待ってからやり直してください。")
    case .tooManyValues:
        status = .badRequest
        message = L10n.text("絞り込みの値が多すぎます。")
    case .tooManyConditions:
        status = .badRequest
        message = L10n.format("スマート棚の条件が多すぎます（上限 %lld）。", required(limit, for: code))
    case .valueTooLong:
        status = .badRequest
        message = L10n.format("文字が長すぎます（上限 %lld 字）。", required(limit, for: code))
    case .tooManyShelves:
        status = .conflict
        message = L10n.format("棚が多すぎます（上限 %lld）。", required(limit, for: code))
    case .scanInProgress:
        status = .conflict
        message = L10n.text("このライブラリのスキャンがすでに進んでいます。")
    case .imageTooLarge:
        status = .contentTooLarge
        message = L10n.text("画像の画素数が多すぎます。")
    }
    var headers = HTTPFields()
    if let retryAfter { headers[.retryAfter] = String(retryAfter) }
    return CodedErrorResponse(status: status, code: code.rawValue, message: message, headers: headers)
}

/// 渡し忘れは開発中に止める。配布版では応答を返すことを優先する。
private func required(_ limit: Int?, for code: RequestLimitCode) -> Int {
    assert(limit != nil, "\(code.rawValue) needs a limit for its message")
    return limit ?? 0
}
