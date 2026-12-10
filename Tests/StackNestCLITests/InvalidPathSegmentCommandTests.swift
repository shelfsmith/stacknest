// SPDX-License-Identifier: MIT
import Testing
import Foundation
import ArgumentParser
@testable import StackNestCLI

/// Commands that put a value into a URL path segment reject an empty, "." or ".." value
/// before sending any request.
@Suite("Invalid path segments send no request")
struct InvalidPathSegmentCommandTests {
    private func runExpectingExit(_ args: [String], value: String, server: RedirectingServer) throws {
        var cmd = try Stacknest.parseAsRoot(
            args + ["--url", "http://127.0.0.1:\(server.port)", "--token", "t", "--", value])
        do {
            try cmd.run()
            Issue.record("expected an error for \(args)")
        } catch let e as ExitCode {
            #expect(e == ExitCode(2))
        }
    }

    @Test(arguments: ["", ".", ".."])
    func facetsSendsNoRequest(_ field: String) throws {
        let server = try RedirectingServer(redirectPath: "/unused")
        defer { server.stop() }
        try #require(server.port != 0)
        try runExpectingExit(["facets"], value: field, server: server)
        #expect(server.paths.isEmpty)
    }

    @Test(arguments: ["", ".", ".."])
    func grantCommandsSendNoRequest(_ id: String) throws {
        let server = try RedirectingServer(redirectPath: "/unused")
        defer { server.stop() }
        try #require(server.port != 0)
        try runExpectingExit(["grant", "rm"], value: id, server: server)
        try runExpectingExit(["grant", "update", "--label", "x"], value: id, server: server)
        #expect(server.paths.isEmpty)
    }
}
