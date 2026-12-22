// SPDX-License-Identifier: MIT
import Darwin
import Testing
@testable import AppCore

@Suite("File descriptor limit")
struct FileDescriptorLimitTests {
    private static let unlimited = rlim_t.max >> 1   // RLIM_INFINITY

    /// 上げる先だけを確かめる。このプロセスの上限は変えない。
    @Test(arguments: [
        (soft: 256, hard: unlimited, expected: 1_024),
        (soft: 256, hard: 512, expected: 512),
        (soft: 512, hard: 512, expected: nil),
        (soft: 1_024, hard: unlimited, expected: nil),
        (soft: 2_048, hard: unlimited, expected: nil),
    ] as [(soft: rlim_t, hard: rlim_t, expected: rlim_t?)])
    func target(soft: rlim_t, hard: rlim_t, expected: rlim_t?) {
        #expect(FileDescriptorLimit.target(soft: soft, hard: hard, wanted: 1_024) == expected)
    }
}
