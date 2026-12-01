import Foundation
import FTPControlProtocol
import CryptoKit

public enum FTPListingError: String, Error {
    case inputRejected = "input_rejected", malformedReply = "malformed_reply"
    case controlLimit = "control_limit", unsolicitedReply = "unsolicited_reply"
    case stateRejected = "state_rejected", passiveEndpointRejected = "passive_endpoint_rejected"
    case dataLimit = "data_limit", malformedListing = "malformed_listing"
    case privateOutputRejected = "private_output_rejected"
}

public struct FTPListingInput {
    public let selection: FTPControlInput
    public let privateResultPath: String?
    public static func decode(_ data: Data) throws -> Self {
        guard !data.isEmpty, data.count <= 16_384 else { throw FTPListingError.inputRejected }
        // Reject duplicate decoded top-level keys before removing the one
        // listing-only key and reusing the existing strict selection validator.
        let bytes = Array(data)
        var i = 0, depth = 0
        var seen = Set<String>()
        while i < bytes.count {
            if bytes[i] == 34 {
                let start = i
                i += 1
                var closed = false
                while i < bytes.count {
                    if bytes[i] == 92 { i += 2; continue }
                    if bytes[i] == 34 { i += 1; closed = true; break }
                    i += 1
                }
                guard closed, i <= bytes.count else { throw FTPListingError.inputRejected }
                var next = i
                while next < bytes.count && [9, 10, 13, 32].contains(bytes[next]) { next += 1 }
                if depth == 1 && next < bytes.count && bytes[next] == 58 {
                    let key = try JSONDecoder().decode(String.self, from: Data(bytes[start..<i]))
                    guard seen.insert(key).inserted else { throw FTPListingError.inputRejected }
                }
            } else {
                if bytes[i] == 123 { depth += 1 }
                if bytes[i] == 125 { depth -= 1 }
                i += 1
            }
        }
        guard var object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw FTPListingError.inputRejected }
        let destination = object.removeValue(forKey: "privateResultPath")
        if let destination {
            guard let path = destination as? String, !path.isEmpty, path.hasPrefix("/"), path.utf8.count <= 4096,
                  !path.utf8.contains(0) else { throw FTPListingError.inputRejected }
        }
        let selection = try FTPControlInput.decode(JSONSerialization.data(withJSONObject: object))
        guard selection.authenticate, selection.accessCode != nil else { throw FTPListingError.inputRejected }
        return Self(selection: selection, privateResultPath: destination as? String)
    }
}

public struct FTPListingReply {
    public let code: Int
    let lines: [String]
    public func extendedPassivePort() throws -> UInt16 {
        guard code == 229, lines.count == 1, let line = lines.first,
              let opening = line.firstIndex(of: "("), let closing = line.firstIndex(of: ")"), opening < closing,
              line.filter({ $0 == "(" }).count == 1, line.filter({ $0 == ")" }).count == 1,
              line[line.index(after: closing)...].allSatisfy({ $0 == " " || $0 == "." }) else {
            throw FTPListingError.passiveEndpointRejected
        }
        let tuple = Array(line[line.index(after: opening)..<closing].utf8)
        guard tuple.count == 9, let delimiter = tuple.first, (33...126).contains(delimiter),
              !(48...57).contains(delimiter), delimiter != 40, delimiter != 41,
              tuple[1] == delimiter, tuple[2] == delimiter, tuple[8] == delimiter,
              tuple[3..<8].allSatisfy({ (48...57).contains($0) }),
              let port = UInt16(String(decoding: tuple[3..<8], as: UTF8.self)), (50000...50100).contains(port) else {
            throw FTPListingError.passiveEndpointRejected
        }
        return port // EPSV supplies no host. Transport always uses selected IP.
    }
}

public struct FTPListingReplyParser {
    private var buffer = Data()
    private var multilineCode: Int?
    private var lines: [String] = []
    public private(set) var byteCount = 0
    private var lineCount = 0
    private var responseCount = 0
    public var hasPartialReply: Bool { !buffer.isEmpty || multilineCode != nil }
    public init() {}
    public mutating func append(_ data: Data) throws -> [FTPListingReply] {
        guard data.count <= 16_384 - byteCount else { throw FTPListingError.controlLimit }
        byteCount += data.count; buffer.append(data)
        var result: [FTPListingReply] = []
        while let lf = buffer.firstIndex(of: 10) {
            let prefix = buffer[..<lf]
            guard prefix.last == 13, prefix.count <= 4097 else { throw FTPListingError.malformedReply }
            let bytes = prefix.dropLast()
            guard bytes.allSatisfy({ $0 == 9 || (32...126).contains($0) }) else { throw FTPListingError.malformedReply }
            let line = String(decoding: bytes, as: UTF8.self)
            buffer.removeSubrange(...lf)
            lineCount += 1
            guard lineCount <= 64 else { throw FTPListingError.controlLimit }
            if let code = multilineCode {
                lines.append(line)
                if line.hasPrefix("\(code) ") { result.append(try completed(code)) }
            } else {
                let b = Array(bytes)
                guard b.count >= 4, (49...53).contains(b[0]), (48...53).contains(b[1]), (48...57).contains(b[2]),
                      b[3] == 32 || b[3] == 45 else { throw FTPListingError.malformedReply }
                let code = Int(b[0] - 48) * 100 + Int(b[1] - 48) * 10 + Int(b[2] - 48)
                lines = [line]
                if b[3] == 45 { multilineCode = code } else { result.append(try completed(code)) }
            }
        }
        guard buffer.count <= 4097 else { throw FTPListingError.controlLimit }
        for (offset, b) in buffer.enumerated() {
            guard b == 9 || (32...126).contains(b) || (b == 13 && offset == buffer.count - 1) else { throw FTPListingError.malformedReply }
        }
        return result
    }
    private mutating func completed(_ code: Int) throws -> FTPListingReply {
        responseCount += 1
        guard responseCount <= 12 else { throw FTPListingError.controlLimit }
        let result = FTPListingReply(code: code, lines: lines)
        lines.removeAll(); multilineCode = nil
        return result
    }
}

public enum FTPListingCommand: String, Equatable {
    case user, pass, pbsz, prot, epsv, nlstRoot, quit
    public func wire(accessCode: String?) throws -> Data {
        let text: String
        switch self {
        case .user: text = "USER bblp"
        case .pass:
            guard let accessCode, FTPControlInput.validAccessCode(accessCode) else { throw FTPListingError.inputRejected }
            text = "PASS \(accessCode)"
        case .pbsz: text = "PBSZ 0"
        case .prot: text = "PROT P"
        case .epsv: text = "EPSV"
        case .nlstRoot: text = "NLST /"
        case .quit: text = "QUIT"
        }
        return Data((text + "\r\n").utf8)
    }
}

public enum FTPListingAction: Equatable {
    case send(FTPListingCommand), openDataAndList(UInt16), closeDataWrite, finish(String)
}

public struct FTPListingSession {
    private enum State { case greeting, awaiting(FTPListingCommand), preliminary, final, waitingData, done }
    private var state: State = .greeting
    private var sawPreliminaryGreeting = false
    private var dataExpected = false
    private var dataReady = false
    private var dataEnded = false
    private var dataWriteCloseCompleted = false
    public private(set) var authenticationAccepted = false
    public private(set) var protectionAccepted = false
    public private(set) var listingPreliminaryAccepted = false
    public private(set) var listingFinalAccepted = false
    public private(set) var replyCodes: [Int] = []
    public var needsControlReply: Bool {
        switch state { case .waitingData, .done: return false; default: return true }
    }
    private var dataLifecycleActive: Bool {
        switch state { case .preliminary, .final, .waitingData: return true; default: return false }
    }
    public init() {}

    public mutating func receive(_ replies: [FTPListingReply], hasPartialReply: Bool) throws -> FTPListingAction? {
        guard !replies.isEmpty else { return nil }
        let isGreeting: Bool
        let isPreliminary: Bool
        if case .greeting = state { isGreeting = true } else { isGreeting = false }
        if case .preliminary = state { isPreliminary = true } else { isPreliminary = false }
        let permitsPair = replies.count == 2 && ((isGreeting && replies[0].code == 120 && replies[1].code == 220) ||
            (isPreliminary && [125, 150].contains(replies[0].code) && (replies[1].code == 226 || replies[1].code >= 400)))
        guard replies.count == 1 || permitsPair else { throw FTPListingError.unsolicitedReply }
        if hasPartialReply {
            guard replies.count == 1 && ((isGreeting && replies[0].code == 120) ||
                (isPreliminary && [125, 150].contains(replies[0].code))) else { throw FTPListingError.unsolicitedReply }
        }
        var action: FTPListingAction?
        for reply in replies {
            guard replyCodes.count < 12 else { throw FTPListingError.controlLimit }
            replyCodes.append(reply.code)
            if reply.code >= 400 {
                state = .done
                return .finish(reply.code == 522 ? "server_refused_522" : "ftp_rejected")
            }
            switch state {
            case .greeting:
                if reply.code == 120 && !sawPreliminaryGreeting { sawPreliminaryGreeting = true }
                else if reply.code == 220 { action = send(.user) }
                else { throw FTPListingError.stateRejected }
            case .awaiting(let command):
                switch command {
                case .user:
                    if reply.code == 331 { action = send(.pass) }
                    else if reply.code == 230 { authenticationAccepted = true; action = send(.pbsz) }
                    else { throw FTPListingError.stateRejected }
                case .pass:
                    guard reply.code == 230 else { throw FTPListingError.stateRejected }
                    authenticationAccepted = true; action = send(.pbsz)
                case .pbsz:
                    guard reply.code == 200 else { throw FTPListingError.stateRejected }
                    action = send(.prot)
                case .prot:
                    guard reply.code == 200 else { throw FTPListingError.stateRejected }
                    protectionAccepted = true; action = send(.epsv)
                case .epsv:
                    let port = try reply.extendedPassivePort()
                    dataExpected = true; state = .preliminary; action = .openDataAndList(port)
                case .quit:
                    guard reply.code == 221, dataEnded, dataWriteCloseCompleted, dataReady, listingFinalAccepted else { throw FTPListingError.stateRejected }
                    state = .done; action = .finish("encrypted_root_listing_received")
                case .nlstRoot: throw FTPListingError.stateRejected
                }
            case .preliminary:
                guard [125, 150].contains(reply.code) else { throw FTPListingError.stateRejected }
                listingPreliminaryAccepted = true; state = .final
            case .final:
                guard reply.code == 226 else { throw FTPListingError.stateRejected }
                listingFinalAccepted = true
                if dataEnded && dataWriteCloseCompleted { action = send(.quit) } else { state = .waitingData }
            case .waitingData, .done: throw FTPListingError.stateRejected
            }
        }
        if replyCodes.count == 12, let action {
            switch action { case .send, .openDataAndList: throw FTPListingError.controlLimit; case .closeDataWrite, .finish: break }
        }
        return action
    }
    public mutating func dataTLSReady() throws {
        guard dataLifecycleActive, dataExpected, !dataReady else { throw FTPListingError.stateRejected }
        dataReady = true
    }
    public mutating func dataEOF() throws -> FTPListingAction? {
        guard dataLifecycleActive, dataExpected, dataReady, !dataEnded else { throw FTPListingError.stateRejected }
        dataEnded = true
        return .closeDataWrite
    }
    public mutating func dataWriteClosed(succeeded: Bool = true) throws -> FTPListingAction? {
        guard dataLifecycleActive, dataExpected, dataReady, dataEnded, !dataWriteCloseCompleted else { throw FTPListingError.stateRejected }
        guard succeeded else { state = .done; return .finish("data_write_close_failed") }
        dataWriteCloseCompleted = true
        if case .waitingData = state { return send(.quit) }
        return nil
    }
    private mutating func send(_ command: FTPListingCommand) -> FTPListingAction {
        state = .awaiting(command); return .send(command)
    }
}

public struct FTPRootNames {
    public static let maximumBytes = 131_072
    public static let maximumEntries = 512
    public private(set) var byteCount = 0
    public private(set) var names: [String] = []
    private var buffer = Data()
    private var ended = false
    public init() {}
    public mutating func append(_ data: Data) throws {
        guard !ended else { throw FTPListingError.stateRejected }
        guard data.count <= Self.maximumBytes - byteCount else { throw FTPListingError.dataLimit }
        byteCount += data.count; buffer.append(data)
        while let lf = buffer.firstIndex(of: 10) {
            let prefix = buffer[..<lf]
            guard prefix.last == 13 else { throw FTPListingError.malformedListing }
            let bytes = prefix.dropLast()
            guard !bytes.isEmpty, bytes.count <= 1024, bytes.allSatisfy({ $0 >= 32 && $0 != 127 }),
                  let name = String(data: Data(bytes), encoding: .utf8) else { throw FTPListingError.malformedListing }
            guard names.count < Self.maximumEntries else { throw FTPListingError.dataLimit }
            // Names are untrusted metadata, never filesystem destinations or commands.
            names.append(name); buffer.removeSubrange(...lf)
        }
        guard buffer.count <= 1025 else { throw FTPListingError.dataLimit }
    }
    public mutating func finish() throws {
        guard !ended, buffer.isEmpty else { throw FTPListingError.malformedListing }
        ended = true
    }
}

public enum FTPListingPeerBinding {
    /// Pure binding check only: both full chains must separately pass the
    /// unchanged vendor-root/serial policy before using this result.
    public static func exactLeafMatch(controlChain: [Data], dataChain: [Data]) -> Bool {
        guard let control = controlChain.first, let data = dataChain.first, !control.isEmpty, !data.isEmpty else { return false }
        return SHA256.hash(data: control) == SHA256.hash(data: data) && control == data
    }
}
