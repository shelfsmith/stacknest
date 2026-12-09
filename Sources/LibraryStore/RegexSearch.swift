// SPDX-License-Identifier: MIT
import Foundation
import GRDB

/// 正規表現の検索で列名として書ける列（HTTP の DTO の項目名に合わせた camelCase）。
public enum RegexSearchField: String, CaseIterable, Sendable {
    case title, author, genre, series, keywordA, keywordB, keywordC, neta, memo, filename, path
}

/// 正規表現の検索の 1 項。
public struct RegexSearchTerm: Equatable, Sendable {
    /// nil = 列名なし（path を除く 10 列のどれか）。
    public let field: RegexSearchField?
    /// `\/` を `/` に戻した後の ICU のパターン（NFC）。
    public let pattern: String

    public init(field: RegexSearchField?, pattern: String) {
        self.field = field
        self.pattern = pattern
    }
}

/// 正規表現の検索のエラー。`code` は HTTP・CLI・MCP に出す機械向けの名前。
public enum SearchQueryError: Error, Equatable, Sendable {
    /// 壊れているパターン。中身は利用者が書いたその項のパターン（ICU の説明ではない）。
    case invalidPattern(String)
    /// 知らない列名。
    case unknownField(String)
    /// `//`。
    case emptyPattern
    /// 1 項 256 文字・全体 1,024 文字を超えた。
    case patternTooLong
    /// 2 秒を超えた。
    case timedOut
    /// この接続では path: を使えない。
    case pathNotAllowed

    public var code: String {
        switch self {
        case .invalidPattern: "invalid_pattern"
        case .unknownField: "unknown_field"
        case .emptyPattern: "empty_pattern"
        case .patternTooLong: "pattern_too_long"
        case .timedOut: "search_timed_out"
        case .pathNotAllowed: "path_not_allowed"
        }
    }
}

/// 正規表現の検索の構文（`/パターン/`・`列名:/パターン/` を空白区切りで並べ、AND で当てる）。
public enum RegexSearchQuery {
    /// 1 項のパターンの上限（文字数）。
    public static let maxPatternLength = 256
    /// 検索の文字列全体の上限（文字数）。
    public static let maxQueryLength = 1024

    /// 正規表現の扱いでなければ nil。扱いなのに読めなければ throw（普通の検索に戻さない）。
    public static func parse(_ trimmed: String) throws(SearchQueryError) -> [RegexSearchTerm]? {
        guard looksLikeRegex(trimmed) else { return nil }
        guard trimmed.count <= maxQueryLength else { throw .patternTooLong }

        let chars = Array(trimmed)
        var i = 0
        var terms: [RegexSearchTerm] = []
        while true {
            while i < chars.count, chars[i].isWhitespace { i += 1 }
            if i == chars.count { break }
            let termStart = i

            // Optional `<letters>:` prefix.
            var field: RegexSearchField?
            if chars[i] != "/" {
                let nameStart = i
                while i < chars.count, isASCIILetter(chars[i]) { i += 1 }
                guard i > nameStart, i + 1 < chars.count, chars[i] == ":", chars[i + 1] == "/" else {
                    throw .invalidPattern(leftover(chars, from: termStart))
                }
                let name = String(chars[nameStart..<i])
                guard let f = RegexSearchField.allCases.first(where: {
                    $0.rawValue.caseInsensitiveCompare(name) == .orderedSame
                }) else {
                    throw .unknownField(name)
                }
                field = f
                i += 1  // skip ':'
            }

            // Pattern body up to the closing unescaped '/'.
            i += 1  // skip opening '/'
            var pattern = ""
            var closed = false
            while i < chars.count {
                let c = chars[i]
                if c == "\\", i + 1 < chars.count {
                    let next = chars[i + 1]
                    if next == "/" {
                        pattern.append("/")
                    } else {
                        pattern.append(c)
                        pattern.append(next)
                    }
                    i += 2
                    continue
                }
                if c == "/" {
                    closed = true
                    i += 1
                    break
                }
                pattern.append(c)
                i += 1
            }
            guard closed else { throw .invalidPattern(pattern) }
            // A term must be followed by whitespace or the end.
            guard i == chars.count || chars[i].isWhitespace else {
                throw .invalidPattern(leftover(chars, from: termStart))
            }
            guard !pattern.isEmpty else { throw .emptyPattern }
            pattern = TextNormalize.nfc(pattern)
            guard pattern.count <= maxPatternLength else { throw .patternTooLong }
            do {
                _ = try NSRegularExpression(pattern: pattern, options: .caseInsensitive)
            } catch {
                throw .invalidPattern(pattern)
            }
            terms.append(RegexSearchTerm(field: field, pattern: pattern))
        }
        return terms
    }

    /// `/` か `<英字>:/` で始まるか（アプリの検索欄の打ち終わり待ちに使う）。
    public static func looksLikeRegex(_ query: String) -> Bool {
        if query.hasPrefix("/") { return true }
        let letters = query.prefix(while: isASCIILetter)
        return !letters.isEmpty && query.dropFirst(letters.count).hasPrefix(":/")
    }

    private static func isASCIILetter(_ c: Character) -> Bool {
        c.isASCII && c.isLetter
    }

    /// The rest of the current token, for error messages.
    private static func leftover(_ chars: [Character], from start: Int) -> String {
        String(chars[start...].prefix(while: { !$0.isWhitespace }))
    }
}

// MARK: - SQLite の関数（G76 Task 2a）

/// 正規表現の検索で SQLite から呼ぶ関数と、その下のパターンの当て方。
///
/// 関数はどちらも**パターンが第 1 引数**の独自名で、`REGEXP` 演算子は使わない。
/// - `sn_regex(pattern, value)`: 値を NFC にして当てる。NULL は偽。
/// - `sn_regex_filename(pattern, path)`: `path` の最後の要素（ファイル名）だけを NFC にして当てる。
enum RegexSQLFunctions {
    static let valueFunctionName = "sn_regex"
    static let filenameFunctionName = "sn_regex_filename"

    /// 全ての開き方が共有する `makeConfiguration` の `prepareDatabase` から呼ぶ（登録はここ 1 か所）。
    /// `context` はその `Database` の時間の上限・締め切り・「時間切れ」の旗で、関数の閉包が捕まえる。
    static func register(in db: GRDB.Database, context: RegexSearchContext) {
        db.add(function: DatabaseFunction(valueFunctionName, argumentCount: 2, pure: true) { values in
            try evaluate(values, context: context, transform: { $0 })
        })
        db.add(function: DatabaseFunction(filenameFunctionName, argumentCount: 2, pure: true) { values in
            try evaluate(values, context: context, transform: filename(of:))
        })
    }

    static func evaluate(_ values: [DatabaseValue], context: RegexSearchContext,
                         transform: (String) -> String) throws -> Bool {
        guard let pattern = String.fromDatabaseValue(values[0]),
              let value = String.fromDatabaseValue(values[1]) else {
            // NULL は照合しないが、締め切りは見る（ほとんど空の列 memo を列名付きで探すと、
            // 照合を 1 度も通らずに上限を越えて走り続けるため）。
            _ = try context.deadlineOrThrowIfTimedOut()
            return false
        }
        return try matches(pattern: pattern, in: transform(value), context: context)
    }

    /// The last path component, with `NSString.lastPathComponent` semantics so a trailing slash
    /// (`/a/b/MySet/` → `MySet`) agrees with the `filename` the list DTO shows.
    static func filename(of path: String) -> String {
        (path as NSString).lastPathComponent
    }

    /// 値を NFC にしてパターンを当てる。最初の一致で止める。
    ///
    /// `context` に締め切りがあれば、ICU の 1 回の照合の中（`.reportProgress` のブロック）でも締め切りを見て、
    /// 過ぎたら旗を立てて止め `SearchQueryError.timedOut` を投げる。旗が既に立っていればすぐ投げる
    /// （1 回の検索の全行・全列が 1 つの締め切りを共有する）。
    static func matches(pattern: String, in value: String,
                        context: RegexSearchContext? = nil) throws -> Bool {
        let deadline = try context?.deadlineOrThrowIfTimedOut()
        let regex = try RegexCache.shared.regex(for: pattern)
        let target = TextNormalize.nfc(value)
        var found = false
        var expired = false
        regex.enumerateMatches(in: target, options: [.reportProgress],
                               range: NSRange(target.startIndex..., in: target)) { result, _, stop in
            if result != nil {
                found = true
                stop.pointee = true
            } else if let deadline, ProcessInfo.processInfo.systemUptime >= deadline {
                expired = true
                stop.pointee = true
            }
        }
        if found { return true }
        if expired {
            context?.markTimedOut()
            throw SearchQueryError.timedOut
        }
        return false
    }
}

/// 1 つの `Database`（＝ 1 本の `DatabaseQueue`）の正規表現の検索の時間の上限・締め切り・「時間切れ」の旗。
///
/// SQLite の関数の閉包は `@Sendable` なので、値をロックで守ったクラスに入れて捕まえさせる。
/// 締め切りの設定・旗の読み取り・片付けは `searchBooks`／`distinctValues` の `q.read` の閉包の中だけで行う
/// （キューが直列なので、閉包の中では別の検索と取り合わない）。
/// GRDB は関数の中で投げた独自のエラーを文字列に落とすので、時間切れかどうかはエラーではなくこの旗で判断する。
final class RegexSearchContext: @unchecked Sendable {
    static let defaultTimeLimit: TimeInterval = 2.0

    private let lock = NSLock()
    private var _timeLimit: TimeInterval = RegexSearchContext.defaultTimeLimit
    /// `ProcessInfo.systemUptime` の秒。nil なら上限なし（検索の外で関数が呼ばれたとき）。
    private var deadline: TimeInterval?
    private var _timedOut = false

    var timeLimit: TimeInterval {
        get { lock.withLock { _timeLimit } }
        set { lock.withLock { _timeLimit = newValue } }
    }

    var timedOut: Bool { lock.withLock { _timedOut } }

    /// 1 回の検索を始める: 締め切りを `今 + 上限` にし、旗を下ろす。
    func begin() {
        lock.withLock {
            deadline = ProcessInfo.processInfo.systemUptime + _timeLimit
            _timedOut = false
        }
    }

    /// 1 回の検索を終える: 締め切りと旗を片付ける。
    func end() {
        lock.withLock {
            deadline = nil
            _timedOut = false
        }
    }

    func markTimedOut() {
        lock.withLock { _timedOut = true }
    }

    /// 旗が立っていれば（または締め切りを過ぎていれば旗を立てて）`.timedOut` を投げる。そうでなければ締め切りを返す。
    func deadlineOrThrowIfTimedOut() throws -> TimeInterval? {
        try lock.withLock {
            if _timedOut { throw SearchQueryError.timedOut }
            if let deadline, ProcessInfo.processInfo.systemUptime >= deadline {
                _timedOut = true
                throw SearchQueryError.timedOut
            }
            return deadline
        }
    }

    /// `q.read` の閉包の中で 1 回の検索を包む。失敗したときに旗が立っていれば `.timedOut` に写し、
    /// 旗が無ければ元のエラーをそのまま上げる。成功しても締め切りを過ぎていれば `.timedOut`
    /// （最後の照合の後に残った行の読み出しで上限を越えた検索を、成功として返さない）。
    func run<T>(_ body: () throws -> T) throws -> T {
        begin()
        defer { end() }
        let result: T
        do {
            result = try body()
        } catch {
            if timedOut { throw SearchQueryError.timedOut }
            throw error
        }
        _ = try deadlineOrThrowIfTimedOut()
        return result
    }
}

/// パターンの文字列をキーに `NSRegularExpression` を使い回す小さなキャッシュ（ロックで守る）。
final class RegexCache: @unchecked Sendable {
    static let shared = RegexCache()
    /// プロセス全体で 1 つ。満杯になったら全部消す（clear-on-full）。1 回の検索の項の数（全体 1,024 文字で高々およそ 256）
    /// より十分大きくしてあるが、別の検索と共有するので 1 回の検索の途中で 1 度消えることはある（そのときは項ごとに高々 1 回コンパイルし直す）。
    static let capacity = 512

    private let lock = NSLock()
    private var cache: [String: NSRegularExpression] = [:]

    func regex(for pattern: String) throws -> NSRegularExpression {
        lock.lock()
        defer { lock.unlock() }
        if let hit = cache[pattern] { return hit }
        let regex: NSRegularExpression
        do {
            regex = try NSRegularExpression(pattern: pattern, options: .caseInsensitive)
        } catch {
            throw SearchQueryError.invalidPattern(pattern)
        }
        if cache.count >= Self.capacity { cache.removeAll(keepingCapacity: true) }
        cache[pattern] = regex
        return regex
    }
}
