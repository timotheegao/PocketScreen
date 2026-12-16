import Foundation
import RFBProtocol
import Testing
@testable import PocketScreen

struct RFBPreflightTests {
    @Test func fragmentedAppleBannerAndSecurityOverride() async throws {
        let server = try LoopbackRFBServer(scripts: [
            .init(fragments: ["R", "FB 003.", "889\n"].map { Data($0.utf8) }, version: .apple,
                  securityTypes: [30, 33, 36, 35])
        ])
        let result = try await probe(server)
        #expect(result.version == .apple)
        #expect(result.types.map(\.rawValue) == [30, 33, 36, 35])
        #expect(try result.policy(for: .auto) == .macAuthentication)
        #expect(try result.policy(for: .ard30) == .apple30)
        #expect(try result.policy(for: .appleSRP36) == .appleSRP)
        #expect(server.receivedVersions == [ProtocolVersion.apple.wireBytes()])
    }

    @Test func rejectsUnexpectedBanner() async throws {
        let server = try LoopbackRFBServer(scripts: [.init(fragments: [Data("HTTP 123.45\n".utf8)])])
        await #expect(throws: SessionError.invalidBanner) { try await probe(server) }
    }

    @Test func rejectsUnsupportedSecurityAndUnofferedOverride() async throws {
        let server = try LoopbackRFBServer(scripts: [
            .init(fragments: [ProtocolVersion.apple.wireBytes()], version: .apple, securityTypes: [1, 35])
        ])
        let result = try await probe(server)
        #expect(throws: SessionError.unsupportedSecurity) { try result.policy(for: .auto) }
        let offer = RFBSecurityOffer(version: .apple, types: [.macAuthentication])
        #expect(throws: SessionError.unsupportedSecurity) { try offer.policy(for: .ard30) }
    }

    @Test func zeroLengthSecurityOfferIsTerminal() async throws {
        let server = try LoopbackRFBServer(scripts: [
            .init(fragments: [ProtocolVersion.v3_8.wireBytes()], securityTypes: [])
        ])
        await #expect(throws: SessionError.unsupportedSecurity) { try await probe(server) }
    }

    @Test func rejectsARDFieldsOver63UTF8Bytes() throws {
        let long = String(repeating: "密", count: 22)
        let limit = String(repeating: "密", count: 21)
        try RFBSecurityOffer.validate(username: limit, password: limit, policy: .apple30)
        #expect(throws: SessionError.fixedCredentialField) {
            try RFBSecurityOffer.validate(username: long, password: "valid", policy: .apple30)
        }
        #expect(throws: SessionError.fixedCredentialField) {
            try RFBSecurityOffer.validate(username: "valid", password: long, policy: .apple30)
        }
        try RFBSecurityOffer.validate(username: long, password: long, policy: .appleSRP)
    }

    @Test func version37RepliesWith37() async throws {
        let server = try LoopbackRFBServer(scripts: [.init(fragments: [ProtocolVersion.v3_7.wireBytes()], version: .v3_7)])
        #expect(try await probe(server).version == .v3_7)
        #expect(server.receivedVersions == [ProtocolVersion.v3_7.wireBytes()])
    }

    @Test func rejectsTruncatedType33AndEmbeddedNULFields() throws {
        for policy in [VNCSecurityPolicy.macAuthentication, .apple30] {
            for value in [String(repeating: "密", count: 22), "a\0b"] {
                #expect(throws: SessionError.fixedCredentialField) {
                    try RFBSecurityOffer.validate(username: "user", password: value, policy: policy)
                }
            }
        }
    }

    @Test func cancelWaitingForSecurityOfferClosesSocket() async throws {
        let banner = ProtocolVersion.v3_8.wireBytes()
        let server = try LoopbackRFBServer(scripts: [.init(fragments: [banner], holdOffer: true)])
        let pending = Task { try await probe(server) }
        defer { pending.cancel() }
        let deadline = ContinuousClock.now + .seconds(1)
        while server.receivedVersions.isEmpty && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(server.receivedVersions == [banner])
        pending.cancel()
        await #expect(throws: CancellationError.self) { try await pending.value }
        while !server.didClose && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(server.didClose)
    }

    private func probe(_ server: LoopbackRFBServer) async throws -> RFBSecurityOffer {
        try await RFBPreflightClient().probe(RouteEndpoint(kind: .lan, host: "127.0.0.1", port: server.port),
                                             deadline: ContinuousClock.now.advanced(by: .seconds(2)))
    }
}
