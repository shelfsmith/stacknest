// SPDX-License-Identifier: MIT
import Foundation

/// 人向けの出力（端末）に出す文字列から制御文字を落とす。
///
/// C0（タブを除く）・DEL・C1（U+0080〜U+009F）を落とす。`multiline == false` なら改行
/// （`\n`・`\r`・`\r\n`）を空白 1 つに、`true` なら `\n` 1 つにそろえて残す。
/// `--json` とサーバの JSON をそのまま出す命令には使わない。
func terminalSafe(_ s: String, multiline: Bool = false) -> String {
    var out = String.UnicodeScalarView()
    var previousWasCR = false
    for scalar in s.unicodeScalars {
        let v = scalar.value
        if v == 0x0A || v == 0x0D {
            // Treat CR LF as a single line break.
            let isLFAfterCR = v == 0x0A && previousWasCR
            previousWasCR = v == 0x0D
            if !isLFAfterCR { out.append(multiline ? "\n" : " ") }
            continue
        }
        previousWasCR = false
        if v == 0x09 { out.append(scalar); continue }
        if v < 0x20 || v == 0x7F || (0x80...0x9F).contains(v) { continue }
        out.append(scalar)
    }
    return String(out)
}
