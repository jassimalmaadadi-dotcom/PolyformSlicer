import Foundation
import CPakePairing

public enum StudioPakeError: Error, LocalizedError { case refused
    public var errorDescription: String? { "Pairing couldn't be checked. Create a new code on your computer and try again." }
}
public struct StudioPakeHello: Sendable { public let publicValue: Data; public let nonce: Data
    public init(publicValue: Data, nonce: Data) { self.publicValue = publicValue; self.nonce = nonce }
}
public struct StudioPakeChallenge: Sendable { public let salt: Data; public let publicValue: Data; public let nonce: Data
    public init(salt: Data, publicValue: Data, nonce: Data) { self.salt = salt; self.publicValue = publicValue; self.nonce = nonce }
}
public struct StudioPakeSealed: Sendable { public let proof: Data; public let nonce: Data; public let ciphertext: Data; public let tag: Data
    public init(proof: Data, nonce: Data, ciphertext: Data, tag: Data) { self.proof = proof; self.nonce = nonce; self.ciphertext = ciphertext; self.tag = tag }
}
private func bytes<T>(_ data: Data, _ body: (UnsafePointer<UInt8>) -> T) -> T {
    data.withUnsafeBytes { body($0.bindMemory(to: UInt8.self).baseAddress!) }
}
private func mutable<T>(_ data: inout Data, _ body: (UnsafeMutablePointer<UInt8>) -> T) -> T {
    data.withUnsafeMutableBytes { body($0.bindMemory(to: UInt8.self).baseAddress!) }
}
public enum StudioPakeCrypto {
    public static let suite = "SRP6a3072-SHA1/HKDF-SHA256/AES256GCM"
    public static let maximumPayload = 196_608
    public static func generateCode() throws -> String {
        var output = [CChar](repeating: 0, count: 7)
        defer { _ = output.withUnsafeMutableBytes { $0.initializeMemory(as: UInt8.self, repeating: 0) } }
        guard sp_generate_code(&output) == 1 else { throw StudioPakeError.refused }
        return String(cString: output)
    }
    public static func generateSessionID() throws -> String {
        var output = Data(count: 16)
        guard mutable(&output, { sp_random($0, 16) }) == 1 else { throw StudioPakeError.refused }
        return output.map { String(format: "%02x", $0) }.joined()
    }
    public static func validateCode(_ code: String) -> Bool { code.utf8.count == 6 && code.utf8.allSatisfy { (48...57).contains($0) } }
    private static func session(_ value: String) throws -> Data {
        guard value.range(of: "^[0-9a-f]{32}$", options: .regularExpression) != nil else { throw StudioPakeError.refused }
        let chars = Array(value.utf8); var data = Data()
        for index in stride(from: 0, to: 32, by: 2) {
            guard let byte = UInt8(String(decoding: chars[index..<index + 2], as: UTF8.self), radix: 16) else { throw StudioPakeError.refused }
            data.append(byte)
        }
        return data
    }
    fileprivate static func inputs(_ code: String, _ sessionID: String) throws -> Data {
        guard validateCode(code) else { throw StudioPakeError.refused }; return try session(sessionID)
    }
}

/// Every C handle access is serialized. cancel is idempotent and terminal.
public final class StudioPakeClient: @unchecked Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let hello: StudioPakeHello
    private let lock = NSLock()
    private var handle: OpaquePointer?
    public var description: String { "<private Studio pairing client>" }; public var debugDescription: String { description }
    public init(code: String, sessionID: String) throws {
        let session = try StudioPakeCrypto.inputs(code, sessionID)
        var A = Data(count: 384), nonce = Data(count: 32)
        let made = code.withCString { code in bytes(session) { session in mutable(&A) { A in mutable(&nonce) { nonce in
            sp_client_create(code, session, A, nonce)
        } } } }
        guard let made else { throw StudioPakeError.refused }
        handle = made; hello = .init(publicValue: A, nonce: nonce)
    }
    public func proof(for challenge: StudioPakeChallenge) throws -> Data {
        lock.lock(); defer { lock.unlock() }
        guard let handle, challenge.salt.count == 16, challenge.publicValue.count == 384, challenge.nonce.count == 32 else { throw StudioPakeError.refused }
        var proof = Data(count: 32)
        let result = bytes(challenge.salt) { salt in bytes(challenge.publicValue) { B in bytes(challenge.nonce) { nonce in mutable(&proof) { proof in
            sp_client_prove(handle, salt, B, nonce, proof)
        } } } }
        guard result == 1 else { throw StudioPakeError.refused }; return proof
    }
    public func open(_ sealed: StudioPakeSealed) throws -> Data {
        lock.lock(); defer { lock.unlock() }
        guard let handle, sealed.proof.count == 32, sealed.nonce.count == 12, sealed.tag.count == 16,
              !sealed.ciphertext.isEmpty, sealed.ciphertext.count <= StudioPakeCrypto.maximumPayload else { throw StudioPakeError.refused }
        var plaintext = Data(count: sealed.ciphertext.count)
        let result = bytes(sealed.proof) { proof in bytes(sealed.nonce) { nonce in bytes(sealed.ciphertext) { cipher in bytes(sealed.tag) { tag in mutable(&plaintext) { plaintext in
            sp_client_open(handle, proof, nonce, cipher, sealed.ciphertext.count, tag, plaintext)
        } } } } }
        guard result == 1 else { throw StudioPakeError.refused }; return plaintext
    }
    public func acknowledgement() throws -> Data {
        lock.lock(); defer { lock.unlock() }; guard let handle else { throw StudioPakeError.refused }
        var ack = Data(count: 32)
        guard mutable(&ack, { sp_client_acknowledgement(handle, $0) }) == 1 else { throw StudioPakeError.refused }; return ack
    }
    public func cancel() { lock.lock(); defer { lock.unlock() }; sp_client_free(handle); handle = nil }
    deinit { sp_client_free(handle) }
}

public final class StudioPakeServer: @unchecked Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let challenge: StudioPakeChallenge
    private let lock = NSLock()
    private var handle: OpaquePointer?
    public var description: String { "<private Studio pairing server>" }; public var debugDescription: String { description }
    public init(code: String, sessionID: String, hello: StudioPakeHello) throws {
        let session = try StudioPakeCrypto.inputs(code, sessionID)
        guard hello.publicValue.count == 384, hello.nonce.count == 32 else { throw StudioPakeError.refused }
        var salt = Data(count: 16), B = Data(count: 384), nonce = Data(count: 32)
        let made = code.withCString { code in bytes(session) { session in bytes(hello.publicValue) { A in bytes(hello.nonce) { cn in
            mutable(&salt) { salt in mutable(&B) { B in mutable(&nonce) { sn in sp_server_create(code, session, A, cn, salt, B, sn) } } }
        } } } }
        guard let made else { throw StudioPakeError.refused }
        handle = made; challenge = .init(salt: salt, publicValue: B, nonce: nonce)
    }
    public func authenticate(_ proof: Data) throws {
        lock.lock(); defer { lock.unlock() }; guard let handle, proof.count == 32 else { throw StudioPakeError.refused }
        guard bytes(proof, { sp_server_authenticate(handle, $0) }) == 1 else { throw StudioPakeError.refused }
    }
    public func seal(_ plaintext: Data) throws -> StudioPakeSealed {
        lock.lock(); defer { lock.unlock() }
        guard let handle, !plaintext.isEmpty, plaintext.count <= StudioPakeCrypto.maximumPayload else { throw StudioPakeError.refused }
        var proof = Data(count: 32), nonce = Data(count: 12), cipher = Data(count: plaintext.count), tag = Data(count: 16)
        let result = bytes(plaintext) { input in mutable(&proof) { proof in mutable(&nonce) { nonce in mutable(&cipher) { cipher in mutable(&tag) { tag in
            sp_server_seal(handle, input, plaintext.count, proof, nonce, cipher, tag)
        } } } } }
        guard result == 1 else { throw StudioPakeError.refused }
        return .init(proof: proof, nonce: nonce, ciphertext: cipher, tag: tag)
    }
    public func acknowledge(_ proof: Data) throws {
        lock.lock(); defer { lock.unlock() }; guard let handle, proof.count == 32 else { throw StudioPakeError.refused }
        guard bytes(proof, { sp_server_acknowledge(handle, $0) }) == 1 else { throw StudioPakeError.refused }
    }
    public func cancel() { lock.lock(); defer { lock.unlock() }; sp_server_free(handle); handle = nil }
    deinit { sp_server_free(handle) }
}
