// SPDX-License-Identifier: MIT
import Testing
import Foundation
import Hummingbird
import HummingbirdTesting
import LibraryServerAPI
import StackNestL10n
@testable import LibraryServer

/// 口ごとの「ファイルの場所を指定する操作」の旗（`LibraryServerConfig.allowsPathOperations`）と、
/// それを `/me` で知らせる `pathOperationsAllowed`、許されていないときの 403 の形。
/// （HTTP の設定の道が旗の設定値を書き換えないことは、全体の取り込み既定を持つ
/// `ImportConfigEndpointTests` の側で確かめる。）
@Suite("Path operations switch")
struct PathOperationsGateTests {

    private func decodeMe(_ buffer: ByteBuffer) throws -> MeReply {
        try JSONDecoder().decode(MeReply.self, from: Data(buffer: buffer))
    }

    private func makeApp(_ allows: @escaping @Sendable () -> Bool = { false }, useDefault: Bool = false) -> some ApplicationProtocol {
        let config: LibraryServerConfig = useDefault
            ? .init(port: 0, token: "R", editToken: "W")
            : .init(port: 0, token: "R", editToken: "W", allowsPathOperations: allows)
        return LibraryServerCore(config: config, dataSource: StaticLibraryDataSource(libraries: [])).buildApplication()
    }

    /// 既定の config では `/me` が「許されていない」と返す。
    @Test func defaultConfigReportsPathOperationsClosed() async throws {
        try await makeApp(useDefault: true).test(.router) { client in
            try await client.execute(
                uri: "/api/v1/me", method: .get, headers: [.authorization: "Bearer R"]
            ) { response in
                #expect(response.status == .ok)
                let me = try decodeMe(response.body)
                #expect(me.pathOperationsAllowed == false)
            }
        }
    }

    /// 旗を開けた config では `/me` が「許されている」と返す。
    @Test func openConfigReportsPathOperationsOpen() async throws {
        try await makeApp({ true }).test(.router) { client in
            try await client.execute(
                uri: "/api/v1/me", method: .get, headers: [.authorization: "Bearer R"]
            ) { response in
                #expect(response.status == .ok)
                let me = try decodeMe(response.body)
                #expect(me.pathOperationsAllowed == true)
            }
        }
    }

    /// 旗は要求ごとに読む: 同じ app のまま値を変えると、次の `/me` に今の値が出る。
    @Test func meReadsSwitchOnEachRequest() async throws {
        let box = SwitchBox()
        try await makeApp({ box.value }).test(.router) { client in
            for expected in [false, true, false] {
                box.value = expected
                try await client.execute(
                    uri: "/api/v1/me", method: .get, headers: [.authorization: "Bearer R"]
                ) { response in
                    let me = try decodeMe(response.body)
                    #expect(me.pathOperationsAllowed == expected)
                }
            }
        }
    }

    /// 403 の形: `{"error":{"message","code"}}`、code `path_operations_disabled`、文は要求の言語。
    @Test(arguments: [
        ("en", "File location operations are not allowed in the shared server settings."),
        ("ja", "共有サーバの設定で、ファイルの場所を指定する操作が許可されていません"),
    ])
    func pathOperationsDisabledRendersCodedBody(language: String, message: String) async throws {
        let router = Router()
        router.add(middleware: LanguageMiddleware())
        router.get("gate") { _, _ -> String in throw LibraryServerCore.pathOperationsDisabled() }
        try await Application(router: router).test(.router) { client in
            try await client.execute(uri: "/gate", method: .get, headers: [.acceptLanguage: language]) { response in
                #expect(response.status == .forbidden)
                #expect(response.headers[.contentType] == "application/json; charset=utf-8")
                let body = try JSONDecoder().decode(SearchQueryErrorBody.self, from: Data(buffer: response.body))
                #expect(body.error.code == "path_operations_disabled")
                #expect(body.error.message == message)
            }
        }
    }
}

/// 試験で旗の値を要求の間に変えるための箱。
private final class SwitchBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored = false
    var value: Bool {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}
