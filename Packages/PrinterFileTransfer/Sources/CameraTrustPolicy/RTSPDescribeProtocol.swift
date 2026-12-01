import CryptoKit
import Foundation

public enum CameraDescribeError: String, Error {
    case invalidEndpoint, invalidInput, responseTooLarge, malformedResponse, wrongSequence
    case unexpectedResponseData, unsupportedChallenge, malformedChallenge, unsupportedDescription
}

public struct CameraDescribeEndpoint {
    public let host: String
    public let requestURI: String
    public init(host: String, serial: String, cameraURL: String) throws {
        _ = try CameraSelection(serial: serial, ip: host, generation: UUID())
        guard cameraURL.utf8.count <= 2048,
              cameraURL.utf8.allSatisfy({ (33...126).contains($0) }),
              cameraURL.hasPrefix("rtsps://\(host)/") || cameraURL.hasPrefix("rtsps://\(host):322/"),
              let parts = URLComponents(string: cameraURL), parts.scheme == "rtsps",
              parts.host == host, parts.user == nil, parts.password == nil,
              parts.port == nil || parts.port == 322, parts.fragment == nil,
              !parts.path.isEmpty, parts.path.first == "/",
              parts.percentEncodedPath.range(of: "%0[ad]", options: [.regularExpression, .caseInsensitive]) == nil,
              parts.percentEncodedQuery?.range(of: "%0[ad]", options: [.regularExpression, .caseInsensitive]) == nil else {
            throw CameraDescribeError.invalidEndpoint
        }
        self.host = host
        self.requestURI = cameraURL
    }

    public func request(cseq: Int, authorization: String? = nil) throws -> Data {
        guard cseq == 1 || cseq == 2,
              authorization?.utf8.allSatisfy({ (32...126).contains($0) }) ?? true else { throw CameraDescribeError.invalidInput }
        var lines = ["DESCRIBE \(requestURI) RTSP/1.0", "CSeq: \(cseq)", "Accept: application/sdp",
                     "User-Agent: POLYFORM-Native-Camera-Diagnostic/1.0"]
        if let authorization { lines.append("Authorization: \(authorization)") }
        return Data((lines.joined(separator: "\r\n") + "\r\n\r\n").utf8)
    }
}

public struct RTSPDescribeResponse {
    public let status: Int
    public let headers: [String: [String]]
    public let body: Data
}

public enum RTSPDescribeParser {
    public static let maximumHeaderBytes = 16_384
    public static let maximumBodyBytes = 65_536
    public static let maximumResponseBytes = maximumHeaderBytes + maximumBodyBytes

    /// nil means incomplete. This one-response probe rejects pipelining and
    /// unsolicited interleaved frames rather than accidentally interpreting them.
    public static func parse(_ bytes: Data, expectedCSeq: Int) throws -> RTSPDescribeResponse? {
        guard bytes.count <= maximumResponseBytes else { throw CameraDescribeError.responseTooLarge }
        guard let split = bytes.range(of: Data([13, 10, 13, 10])) else {
            guard bytes.count <= maximumHeaderBytes else { throw CameraDescribeError.responseTooLarge }
            return nil
        }
        guard split.upperBound <= maximumHeaderBytes else { throw CameraDescribeError.responseTooLarge }
        let headerData = bytes[..<split.lowerBound]
        guard headerData.allSatisfy({ $0 == 13 || $0 == 10 || (32...126).contains($0) }),
              let text = String(data: headerData, encoding: .ascii) else { throw CameraDescribeError.malformedResponse }
        let lines = text.components(separatedBy: "\r\n")
        guard (1...65).contains(lines.count), let statusLine = lines.first,
              !lines.contains(where: { $0.contains("\n") || $0.contains("\r") }) else { throw CameraDescribeError.malformedResponse }
        let statusParts = statusLine.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: false)
        guard statusParts.count >= 2, statusParts[0] == "RTSP/1.0", statusParts[1].count == 3,
              let status = Int(statusParts[1]), (100...599).contains(status) else { throw CameraDescribeError.malformedResponse }
        var headers: [String: [String]] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":"), colon != line.startIndex else { throw CameraDescribeError.malformedResponse }
            let name = String(line[..<colon]).lowercased()
            guard name.utf8.allSatisfy({ (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }) else {
                throw CameraDescribeError.malformedResponse
            }
            let value = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
            if headers[name] != nil && name != "www-authenticate" { throw CameraDescribeError.malformedResponse }
            headers[name, default: []].append(value)
            guard headers[name]!.count <= 4 else { throw CameraDescribeError.malformedResponse }
        }
        guard headers["transfer-encoding"] == nil else { throw CameraDescribeError.malformedResponse }
        guard let sequence = headers["cseq"]?.first, Int(sequence) == expectedCSeq,
              sequence.utf8.allSatisfy({ (48...57).contains($0) }) else { throw CameraDescribeError.wrongSequence }
        let length: Int
        if let declared = headers["content-length"]?.first {
            guard !declared.isEmpty, declared.utf8.allSatisfy({ (48...57).contains($0) }), let count = Int(declared),
                  count <= maximumBodyBytes else { throw CameraDescribeError.responseTooLarge }
            length = count
        } else { length = 0 }
        let expectedCount = split.upperBound + length
        guard bytes.count <= expectedCount else { throw CameraDescribeError.unexpectedResponseData }
        guard bytes.count == expectedCount else { return nil }
        return RTSPDescribeResponse(status: status, headers: headers, body: Data(bytes[split.upperBound...]))
    }

    public static func codecs(_ response: RTSPDescribeResponse) throws -> [String] {
        guard response.status == 200,
              response.headers["content-type"]?.first?.split(separator: ";").first?.lowercased() == "application/sdp",
              !response.body.isEmpty, let sdp = String(data: response.body, encoding: .utf8) else {
            throw CameraDescribeError.unsupportedDescription
        }
        let lines = sdp.components(separatedBy: .newlines)
        guard lines.count <= 2048, lines.first == "v=0" || lines.first == "v=0\r" else { throw CameraDescribeError.unsupportedDescription }
        var video = false
        var foundVideo = false
        var payloadTypes = Set<String>()
        var codecs = Set<String>()
        let allowed: Set<String> = ["H264", "H265", "HEVC", "JPEG", "MP4V-ES", "VP8", "VP9", "AV1"]
        for raw in lines {
            let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.hasPrefix("m=") {
                video = line.hasPrefix("m=video ")
                payloadTypes.removeAll()
                if video {
                    let media = line.split(separator: " ")
                    guard media.count >= 4, let port = Int(media[1]), (0...65535).contains(port),
                          ["RTP/AVP", "RTP/AVP/TCP", "RTP/SAVP"].contains(String(media[2])) else {
                        throw CameraDescribeError.unsupportedDescription
                    }
                    for payload in media.dropFirst(3) {
                        guard let value = Int(payload), (0...127).contains(value) else { throw CameraDescribeError.unsupportedDescription }
                        payloadTypes.insert(String(value))
                    }
                    foundVideo = true
                }
            }
            guard video, line.hasPrefix("a=rtpmap:") else { continue }
            let map = line.dropFirst(9).split(separator: " ")
            guard map.count == 2, payloadTypes.contains(String(map[0])) else { throw CameraDescribeError.unsupportedDescription }
            let format = map[1].split(separator: "/")
            guard format.count >= 2, let rate = Int(format[1]), rate > 0 else { throw CameraDescribeError.unsupportedDescription }
            let codec = format[0]
            let name = codec.uppercased()
            codecs.insert(allowed.contains(name) ? name : "unknown")
        }
        guard foundVideo, !codecs.isEmpty else { throw CameraDescribeError.unsupportedDescription }
        return codecs.sorted()
    }
}

public enum RTSPDescribeAuthentication {
    public struct Authorization {
        public let header: String
        public let scheme: String
    }

    public static func respond(to challenges: [String], username: String = "bblp", password: String,
                               uri: String, cnonce: String = UUID().uuidString.replacingOccurrences(of: "-", with: "")) throws -> Authorization {
        guard !challenges.isEmpty, challenges.count <= 4, !password.isEmpty, password.utf8.count <= 256,
              [username, password, uri, cnonce].allSatisfy({ $0.utf8.allSatisfy { (32...126).contains($0) } }),
              !username.contains(":"), !cnonce.isEmpty else { throw CameraDescribeError.invalidInput }
        let digest = challenges.filter { $0.lowercased().hasPrefix("digest ") }
        // Never downgrade from an offered Digest challenge to Basic.
        if !digest.isEmpty {
            guard digest.count == 1 else { throw CameraDescribeError.unsupportedChallenge }
            return try digestAuthorization(digest[0], username: username, password: password, uri: uri, cnonce: cnonce)
        }
        let basic = challenges.filter { $0.lowercased().hasPrefix("basic ") }
        guard basic.count == 1 else { throw CameraDescribeError.unsupportedChallenge }
        let fields = try parameters(String(basic[0].dropFirst(6)))
        guard fields["realm"] != nil, fields["charset"].map({ $0.lowercased() == "utf-8" }) ?? true else {
            throw CameraDescribeError.unsupportedChallenge
        }
        return Authorization(header: "Basic " + Data("\(username):\(password)".utf8).base64EncodedString(), scheme: "Basic")
    }

    private static func digestAuthorization(_ challenge: String, username: String, password: String,
                                             uri: String, cnonce: String) throws -> Authorization {
        let fields = try parameters(String(challenge.dropFirst(7)))
        guard let realm = fields["realm"], let nonce = fields["nonce"], !nonce.isEmpty,
              fields["charset"].map({ $0.lowercased() == "utf-8" }) ?? true,
              fields["userhash"].map({ $0.lowercased() == "false" }) ?? true else { throw CameraDescribeError.unsupportedChallenge }
        let algorithm = (fields["algorithm"] ?? "MD5").uppercased()
        guard ["MD5", "MD5-SESS", "SHA-256", "SHA-256-SESS"].contains(algorithm) else { throw CameraDescribeError.unsupportedChallenge }
        let qop: String?
        if let offered = fields["qop"] {
            guard offered.split(separator: ",").map({ $0.trimmingCharacters(in: .whitespaces).lowercased() }).contains("auth") else {
                throw CameraDescribeError.unsupportedChallenge
            }
            qop = "auth"
        } else { qop = nil }
        // The legacy no-qop profile forbids cnonce, whereas session algorithms
        // require one in A1. This combination is unqualified: fail before any
        // Authorization header is constructed, never guess a wire workaround.
        guard !algorithm.hasSuffix("-SESS") || qop != nil else { throw CameraDescribeError.unsupportedChallenge }
        func hash(_ value: String) -> String {
            if algorithm.hasPrefix("SHA-256") { return SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined() }
            return Insecure.MD5.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
        }
        var ha1 = hash("\(username):\(realm):\(password)")
        if algorithm.hasSuffix("-SESS") { ha1 = hash("\(ha1):\(nonce):\(cnonce)") }
        let ha2 = hash("DESCRIBE:\(uri)")
        let response = qop == nil ? hash("\(ha1):\(nonce):\(ha2)") : hash("\(ha1):\(nonce):00000001:\(cnonce):auth:\(ha2)")
        var values = ["username=\(quote(username))", "realm=\(quote(realm))", "nonce=\(quote(nonce))",
                      "uri=\(quote(uri))", "response=\(quote(response))", "algorithm=\(algorithm)"]
        if let opaque = fields["opaque"] { values.append("opaque=\(quote(opaque))") }
        if qop != nil { values += ["qop=auth", "nc=00000001", "cnonce=\(quote(cnonce))"] }
        return Authorization(header: "Digest " + values.joined(separator: ", "), scheme: "Digest")
    }

    private static func quote(_ value: String) -> String {
        "\"" + value.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    // Strict bounded auth-param scanner; duplicate parameters, controls, an
    // unterminated quoted string or a second embedded scheme fail closed.
    static func parameters(_ text: String) throws -> [String: String] {
        let bytes = Array(text.utf8)
        guard bytes.count <= 4096, bytes.allSatisfy({ (32...126).contains($0) }) else { throw CameraDescribeError.malformedChallenge }
        var result: [String: String] = [:]
        var i = 0
        while i < bytes.count {
            while i < bytes.count && bytes[i] == 32 { i += 1 }
            let keyStart = i
            while i < bytes.count && ((65...90).contains(bytes[i]) || (97...122).contains(bytes[i]) || bytes[i] == 45) { i += 1 }
            guard i > keyStart else { throw CameraDescribeError.malformedChallenge }
            let key = String(decoding: bytes[keyStart..<i], as: UTF8.self).lowercased()
            while i < bytes.count && bytes[i] == 32 { i += 1 }
            guard i < bytes.count && bytes[i] == 61 else { throw CameraDescribeError.malformedChallenge }
            i += 1
            while i < bytes.count && bytes[i] == 32 { i += 1 }
            var value: [UInt8] = []
            if i < bytes.count && bytes[i] == 34 {
                i += 1
                var closed = false
                while i < bytes.count {
                    let byte = bytes[i]; i += 1
                    if byte == 34 { closed = true; break }
                    if byte == 92 {
                        guard i < bytes.count else { throw CameraDescribeError.malformedChallenge }
                        value.append(bytes[i]); i += 1
                    } else { value.append(byte) }
                }
                guard closed else { throw CameraDescribeError.malformedChallenge }
            } else {
                let punctuation = Set("!#$%&'*+-.^_`|~".utf8)
                while i < bytes.count && bytes[i] != 44 && bytes[i] != 32 {
                    let byte = bytes[i]
                    guard (65...90).contains(byte) || (97...122).contains(byte) ||
                          (48...57).contains(byte) || punctuation.contains(byte) else { throw CameraDescribeError.malformedChallenge }
                    value.append(byte); i += 1
                }
                guard !value.isEmpty else { throw CameraDescribeError.malformedChallenge }
            }
            guard result[key] == nil else { throw CameraDescribeError.malformedChallenge }
            result[key] = String(decoding: value, as: UTF8.self)
            while i < bytes.count && bytes[i] == 32 { i += 1 }
            if i < bytes.count {
                guard bytes[i] == 44 else { throw CameraDescribeError.malformedChallenge }
                i += 1
                guard i < bytes.count else { throw CameraDescribeError.malformedChallenge }
            }
        }
        return result
    }
}
