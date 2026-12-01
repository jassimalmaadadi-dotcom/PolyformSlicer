import Darwin
import Foundation

public enum FTPControlError: String, Error {
    case inputRejected = "input_rejected"
    case responseMalformed = "response_malformed"
    case responseLimit = "response_limit"
    case unsolicitedResponse = "unsolicited_response"
    case stateRejected = "state_rejected"
}

public struct FTPControlInput: Decodable {
    public let host: String
    public let serial: String
    public let sourceDERPaths: [String]
    public let authenticate: Bool
    public let accessCode: String?

    enum CodingKeys: String, CodingKey { case host, serial, sourceDERPaths, authenticate, accessCode }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        host = try c.decode(String.self, forKey: .host)
        serial = try c.decode(String.self, forKey: .serial)
        sourceDERPaths = try c.decode([String].self, forKey: .sourceDERPaths)
        authenticate = try c.decodeIfPresent(Bool.self, forKey: .authenticate) ?? false
        accessCode = try c.decodeIfPresent(String.self, forKey: .accessCode)
    }

    public static func decode(_ data: Data) throws -> Self {
        guard !data.isEmpty, data.count <= 16_384 else { throw FTPControlError.inputRejected }
        try uniqueTopLevelKeys(data)
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              Set(object.keys).isSubset(of: Set(["host", "serial", "sourceDERPaths", "authenticate", "accessCode"])),
              !(object["authenticate"] is NSNull), !(object["accessCode"] is NSNull) else {
            throw FTPControlError.inputRejected
        }
        let input = try JSONDecoder().decode(Self.self, from: data)
        var address = in_addr()
        guard input.host.withCString({ inet_pton(AF_INET, $0, &address) }) == 1 else { throw FTPControlError.inputRejected }
        var normalized = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        guard inet_ntop(AF_INET, &address, &normalized, socklen_t(normalized.count)) != nil,
              String(cString: normalized) == input.host,
              (1...63).contains(input.serial.utf8.count),
              input.serial.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) }),
              (1...16).contains(input.sourceDERPaths.count),
              input.sourceDERPaths.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 4096 && $0.hasPrefix("/") && !$0.utf8.contains(0) }),
              Set(input.sourceDERPaths).count == input.sourceDERPaths.count else { throw FTPControlError.inputRejected }
        if let code = input.accessCode {
            guard validAccessCode(code), input.authenticate else { throw FTPControlError.inputRejected }
        }
        guard !input.authenticate || input.accessCode != nil else { throw FTPControlError.inputRejected }
        return input
    }

    public static func validAccessCode(_ code: String) -> Bool {
        !code.isEmpty && code.utf8.count <= 256 && code.utf8.allSatisfy { (33...126).contains($0) }
    }

    // JSONDecoder accepts duplicate keys. Reject them, including escaped-key
    // aliases, before deciding whether credential transmission was requested.
    private static func uniqueTopLevelKeys(_ data: Data) throws {
        let b = Array(data)
        var i = 0, depth = 0
        var seen = Set<String>()
        while i < b.count {
            if b[i] == 34 {
                let start = i
                i += 1
                var closed = false
                while i < b.count {
                    if b[i] == 92 { i += 2; continue }
                    if b[i] == 34 { i += 1; closed = true; break }
                    i += 1
                }
                guard closed, i <= b.count else { throw FTPControlError.inputRejected }
                var next = i
                while next < b.count && [9, 10, 13, 32].contains(b[next]) { next += 1 }
                if depth == 1 && next < b.count && b[next] == 58 {
                    let key = try JSONDecoder().decode(String.self, from: Data(b[start..<i]))
                    guard seen.insert(key).inserted else { throw FTPControlError.inputRejected }
                }
            } else {
                if b[i] == 123 { depth += 1 }
                if b[i] == 125 { depth -= 1 }
                i += 1
            }
        }
    }
}

public struct FTPControlReply: Equatable {
    public let code: Int
    // Raw text remains in memory only; never included in the receipt.
    let lines: [String]

    public var knownFeatures: [String] {
        guard code == 211, lines.count > 1 else { return [] }
        let known: Set<String> = ["AUTH", "PBSZ", "PROT", "UTF8", "SIZE", "MDTM", "MLST", "MLSD", "EPSV", "EPRT", "REST", "TVFS"]
        return Set(lines.dropFirst().dropLast().compactMap { line -> String? in
            guard line.hasPrefix(" "), let token = line.split(whereSeparator: { $0 == " " || $0 == "\t" }).first else { return nil }
            let value = token.uppercased()
            return known.contains(value) ? value : nil
        }).sorted()
    }
}

public struct FTPControlParser {
    private var buffer = Data()
    private var multilineCode: Int?
    private var lines: [String] = []
    public private(set) var totalBytes = 0
    public private(set) var totalLines = 0
    public private(set) var totalResponses = 0
    public var hasPartialReply: Bool { !buffer.isEmpty || multilineCode != nil }
    public init() {}

    public mutating func append(_ data: Data) throws -> [FTPControlReply] {
        guard data.count <= 16_384 - totalBytes else { throw FTPControlError.responseLimit }
        totalBytes += data.count
        buffer.append(data)
        var replies: [FTPControlReply] = []
        while let lf = buffer.firstIndex(of: 10) {
            let prefix = buffer[..<lf]
            guard prefix.last == 13, prefix.count <= 4097 else { throw FTPControlError.responseMalformed }
            let bytes = prefix.dropLast()
            guard bytes.allSatisfy({ $0 == 9 || (32...126).contains($0) }) else { throw FTPControlError.responseMalformed }
            totalLines += 1
            guard totalLines <= 64 else { throw FTPControlError.responseLimit }
            let line = String(decoding: bytes, as: UTF8.self)
            buffer.removeSubrange(...lf)
            if let code = multilineCode {
                lines.append(line)
                if line.hasPrefix("\(code) ") {
                    replies.append(try completed(code))
                }
            } else {
                let b = Array(bytes)
                guard b.count >= 4, (49...53).contains(b[0]), (48...53).contains(b[1]),
                      (48...57).contains(b[2]), b[3] == 32 || b[3] == 45 else { throw FTPControlError.responseMalformed }
                let code = Int(b[0] - 48) * 100 + Int(b[1] - 48) * 10 + Int(b[2] - 48)
                lines = [line]
                if b[3] == 45 { multilineCode = code }
                else { replies.append(try completed(code)) }
            }
        }
        // A trailing CR may be fragmented from LF; no other control byte is legal.
        guard buffer.count <= 4097 else { throw FTPControlError.responseLimit }
        for (offset, byte) in buffer.enumerated() {
            guard byte == 9 || (32...126).contains(byte) || (byte == 13 && offset == buffer.count - 1) else {
                throw FTPControlError.responseMalformed
            }
        }
        return replies
    }

    private mutating func completed(_ code: Int) throws -> FTPControlReply {
        totalResponses += 1
        guard totalResponses <= 8 else { throw FTPControlError.responseLimit }
        let reply = FTPControlReply(code: code, lines: lines)
        lines.removeAll(keepingCapacity: false)
        multilineCode = nil
        return reply
    }
}

public enum FTPControlCommand: String, Equatable {
    case feat = "FEAT", syst = "SYST", pwd = "PWD", quit = "QUIT", user = "USER", pass = "PASS"
    public func wire(accessCode: String?) throws -> Data {
        switch self {
        case .user: return Data("USER bblp\r\n".utf8)
        case .pass:
            guard let accessCode, FTPControlInput.validAccessCode(accessCode) else { throw FTPControlError.inputRejected }
            return Data("PASS \(accessCode)\r\n".utf8)
        default: return Data("\(rawValue)\r\n".utf8)
        }
    }
}

public enum FTPControlAction: Equatable {
    case send(FTPControlCommand)
    case finish(String)
}

public struct FTPControlSession {
    private enum State { case greeting, awaiting(FTPControlCommand), done }
    private var state: State = .greeting
    private let authenticate: Bool
    private var pending: FTPControlCommand?
    private var sawPreliminary = false
    private var completion = "control_metadata_received"
    public private(set) var authenticationAttempts = 0
    public private(set) var authenticationAccepted = false
    public private(set) var replyCodes: [Int] = []
    public private(set) var knownFeatures: [String] = []
    public init(authenticate: Bool = false) { self.authenticate = authenticate }

    public mutating func receive(_ replies: [FTPControlReply], hasPartialReply: Bool) throws -> FTPControlAction? {
        guard !replies.isEmpty else { return nil }
        // No pipelining. Only 120 followed by 220 can legitimately coalesce
        // before any request. Reject unsolicited complete OR partial suffixes
        // before returning a command that could carry credentials.
        let greetingBatch: Bool
        if case .greeting = state { greetingBatch = replies.count == 2 && replies[0].code == 120 && replies[1].code == 220 }
        else { greetingBatch = false }
        guard replies.count == 1 || greetingBatch else { throw FTPControlError.unsolicitedResponse }
        if hasPartialReply {
            guard replies.count == 1, replies[0].code == 120, case .greeting = state else {
                throw FTPControlError.unsolicitedResponse
            }
        }
        var action: FTPControlAction?
        for reply in replies {
            guard replyCodes.count < 8 else { throw FTPControlError.responseLimit }
            replyCodes.append(reply.code)
            if reply.code == 421 { state = .done; return .finish("service_unavailable") }
            switch state {
            case .greeting:
                if reply.code == 120 && !sawPreliminary { sawPreliminary = true; action = nil }
                else if reply.code == 220 { action = send(.feat) }
                else { throw FTPControlError.stateRejected }
            case .awaiting(let command):
                if command == .quit {
                    guard reply.code == 221 else { throw FTPControlError.stateRejected }
                    state = .done
                    action = .finish(completion)
                } else if command == .user {
                    if reply.code == 331 { action = send(.pass) }
                    else if reply.code == 230 { action = try authenticated() }
                    else { completion = "authentication_rejected"; action = send(.quit) }
                } else if command == .pass {
                    if reply.code == 230 { action = try authenticated() }
                    else { completion = "authentication_rejected"; action = send(.quit) }
                } else if reply.code == 530 {
                    if authenticate && authenticationAttempts == 0 {
                        authenticationAttempts = 1
                        pending = command
                        action = send(.user)
                    } else if authenticate {
                        completion = "authentication_rejected"
                        action = send(.quit)
                    } else {
                        completion = "authentication_required"
                        action = next(command)
                    }
                } else {
                    let accepted = (command == .feat && [211, 500, 502].contains(reply.code)) ||
                        (command == .syst && [215, 500, 502].contains(reply.code)) ||
                        (command == .pwd && reply.code == 257)
                    guard accepted else { throw FTPControlError.stateRejected }
                    if command == .feat { knownFeatures = reply.knownFeatures }
                    action = next(command)
                }
            case .done: throw FTPControlError.stateRejected
            }
        }
        // Do not issue an additional command once there is no reply budget.
        if replyCodes.count == 8, case .send? = action { throw FTPControlError.responseLimit }
        return action
    }

    private mutating func authenticated() throws -> FTPControlAction {
        guard authenticate, authenticationAttempts == 1, let pending else { throw FTPControlError.stateRejected }
        authenticationAccepted = true
        self.pending = nil
        return send(pending)
    }
    private mutating func send(_ command: FTPControlCommand) -> FTPControlAction {
        state = .awaiting(command)
        return .send(command)
    }
    private mutating func next(_ command: FTPControlCommand) -> FTPControlAction {
        send(command == .feat ? .syst : command == .syst ? .pwd : .quit)
    }
}
