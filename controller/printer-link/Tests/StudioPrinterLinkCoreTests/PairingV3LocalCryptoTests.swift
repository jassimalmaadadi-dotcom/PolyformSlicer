import Darwin
import Foundation
import StudioPairingCrypto
import XCTest

final class PairingV3LocalCryptoTests: XCTestCase {
    private enum FixtureError: Error {
        case socketUnavailable, incorrectCodeAccepted, unauthenticatedOfferSealed, incorrectOffer
    }

    func testAcceptedCodeAndRefusedCodeOverLocalSocketPair() throws {
        var fds: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else {
            throw FixtureError.socketUnavailable
        }
        let sockets = fds.map { FileHandle(fileDescriptor: $0, closeOnDealloc: true) }
        defer { sockets.forEach { try? $0.close() } }

        func pass(_ data: Data, from side: Int) throws -> Data {
            try sockets[side].write(contentsOf: data)
            var received = Data()
            while received.count < data.count {
                guard let part = try sockets[1 - side].read(upToCount: data.count - received.count), !part.isEmpty else {
                    throw CocoaError(.fileReadUnknown)
                }
                received.append(part)
            }
            return received
        }

        let code = "234567"
        for entered in [code, "345678"] {
            let session = try StudioPakeCrypto.generateSessionID()
            let client = try StudioPakeClient(code: entered, sessionID: session)
            let hello = StudioPakeHello(publicValue: try pass(client.hello.publicValue, from: 0),
                                        nonce: try pass(client.hello.nonce, from: 0))
            let server = try StudioPakeServer(code: code, sessionID: session, hello: hello)
            let challenge = StudioPakeChallenge(salt: try pass(server.challenge.salt, from: 1),
                                                publicValue: try pass(server.challenge.publicValue, from: 1),
                                                nonce: try pass(server.challenge.nonce, from: 1))
            let proof = try pass(client.proof(for: challenge), from: 0)
            let offer = Data("synthetic pairing offer".utf8)
            if entered != code {
                do {
                    try server.authenticate(proof)
                    throw FixtureError.incorrectCodeAccepted
                } catch StudioPakeError.refused {}
                do {
                    _ = try server.seal(offer)
                    throw FixtureError.unauthenticatedOfferSealed
                } catch StudioPakeError.refused {}
                continue
            }
            try server.authenticate(proof)
            let sealed = try server.seal(offer)
            let transmitted = StudioPakeSealed(proof: try pass(sealed.proof, from: 1),
                                              nonce: try pass(sealed.nonce, from: 1),
                                              ciphertext: try pass(sealed.ciphertext, from: 1),
                                              tag: try pass(sealed.tag, from: 1))
            guard try client.open(transmitted) == offer else { throw FixtureError.incorrectOffer }
            try server.acknowledge(pass(client.acknowledgement(), from: 0))
        }
    }
}
