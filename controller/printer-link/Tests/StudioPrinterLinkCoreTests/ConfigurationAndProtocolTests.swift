import Darwin
import Foundation
import XCTest
@testable import StudioPrinterLinkCore

final class ConfigurationTests: XCTestCase {
    private func config(_ overrides: [String: Any?] = [:]) -> Data {
        var value: [String: Any] = ["printer_host": "192.168.1.20", "serial": Fixture.serial,
                                    "keychain_service": "org.polyform.Studio.controller-print",
                                    "artifacts_root": "/private/state/artifacts"]
        for (key, item) in overrides { value[key] = item }
        return try! JSONSerialization.data(withJSONObject: value)
    }

    private func decode(_ data: Data) -> LinkConfiguration? {
        try? LinkConfiguration.decode(data, resolveDirectory: { $0 == "/private/state/artifacts" ? $0 : nil })
    }

    func testPrivateIPv4Only() {
        for host in ["192.168.1.20", "10.0.0.5", "172.16.0.1", "172.31.255.254", "192.168.100.57"] {
            XCTAssertTrue(LinkConfiguration.privateIPv4(host), host)
            XCTAssertNotNil(decode(config(["printer_host": host])), host)
        }
        for host in ["172.32.0.1", "172.15.0.1", "8.8.8.8", "127.0.0.1", "169.254.1.1", "0.0.0.0", "100.64.0.1",
                     "::1", "fd00::1", "fe80::1", "::ffff:192.168.1.2", "192.168.001.020", " 192.168.1.2",
                     "192.168.1.2 ", "192.168.1.2:8883", "printer.local", "192.168.1", "0xc0.168.1.2", "",
                     "192.168.1.256", "1.2.3.4.5"] {
            XCTAssertFalse(LinkConfiguration.privateIPv4(host), host)
            XCTAssertNil(decode(config(["printer_host": host])), host)
        }
        XCTAssertNil(decode(config(["printer_host": 3_232_235_796])))
    }

    func testExactKeysAndValues() {
        XCTAssertEqual(decode(config())?.serial, Fixture.serial)
        XCTAssertNil(decode(config(["access_code": "x"])), "No secret or extra key is accepted")
        XCTAssertNil(decode(config(["serial": nil])))
        XCTAssertNil(decode(config(["serial": "bad serial"])))
        XCTAssertNil(decode(config(["artifacts_root": "relative/path"])))
        XCTAssertNil(decode(Data("[]".utf8)))
        XCTAssertNil(decode(Data(repeating: 0x20, count: 5000)))
        XCTAssertNotNil(decode(config(["keychain_service": "org.polyform.Studio.controller-print.staging-1"])))
        for service in ["org.polyform.Studio.controller-reports", "org.polyform.Studio.printer-lan",
                        "org.polyform.Studio.controller-print.", "org.polyform.Studio.controller-printx",
                        "org.polyform.Studio.controller-print.UPPER", "com.example"] {
            XCTAssertNil(decode(config(["keychain_service": service])), service)
        }
    }

    func testTrustedDirectory() throws {
        let base = studioTestTemporaryDirectory.appendingPathComponent("printer-link-dir-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: base) }
        XCTAssertNotNil(LinkConfiguration.trustedDirectory(base.path))
        let open = base.appendingPathComponent("open")
        try FileManager.default.createDirectory(at: open, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o777])
        try FileManager.default.setAttributes([.posixPermissions: 0o777], ofItemAtPath: open.path)
        XCTAssertNil(LinkConfiguration.trustedDirectory(open.path), "Group/other-writable directories are refused")
        let link = base.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: base)
        XCTAssertNil(LinkConfiguration.trustedDirectory(link.path), "A symlink is not the artifact root")
        XCTAssertNil(LinkConfiguration.trustedDirectory(base.appendingPathComponent("missing").path))
    }

    func testConfigurationPipeAcceptsOnlyAnInheritedPipe() throws {
        var fds: [Int32] = [0, 0]
        XCTAssertEqual(pipe(&fds), 0)
        let payload = config()
        _ = payload.withUnsafeBytes { Darwin.write(fds[1], $0.baseAddress, $0.count) }
        Darwin.close(fds[1])
        let pipe = try ConfigurationPipe(fd: fds[0])
        XCTAssertEqual(try pipe.readToEnd(maximum: LinkConfiguration.maximumBytes), payload)
        XCTAssertThrowsError(try ConfigurationPipe(fd: STDIN_FILENO))
        let file = studioTestTemporaryDirectory.appendingPathComponent("printer-link-cfg-" + UUID().uuidString)
        try payload.write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let fd = open(file.path, O_RDONLY)
        defer { Darwin.close(fd) }
        XCTAssertThrowsError(try ConfigurationPipe(fd: fd), "A named file is not a configuration pipe")
    }
}

/// Only refusal paths that end before the trust check and before any
/// Keychain access are exercised; the real runtime is never started here.
final class RuntimeArgumentTests: XCTestCase {
    func testBadArgumentsAndConfigurationAreRefusedBeforeAnyCredentialAccess() {
        XCTAssertEqual(LinkRuntime.run(arguments: []), 65)
        XCTAssertEqual(LinkRuntime.run(arguments: ["--config-fd", "1"]), 65, "stdio is not a configuration pipe")
        XCTAssertEqual(LinkRuntime.run(arguments: ["--config", "5"]), 65)
        XCTAssertEqual(LinkRuntime.run(arguments: ["--config-fd", "7", "--access-code", "x"]), 65)
        var fds: [Int32] = [0, 0]
        XCTAssertEqual(pipe(&fds), 0)
        let bad = Data(#"{"printer_host":"8.8.8.8"}"#.utf8)
        _ = bad.withUnsafeBytes { Darwin.write(fds[1], $0.baseAddress, $0.count) }
        Darwin.close(fds[1])
        XCTAssertEqual(LinkRuntime.run(arguments: ["--config-fd", String(fds[0])]), 65)
    }
}

final class ProtocolTests: XCTestCase {
    private func parse(_ object: [String: Any]) -> LinkCommand {
        LinkCommand.parse(try! JSONSerialization.data(withJSONObject: object))
    }

    func testEventShapesAreExact() throws {
        func object(_ event: LinkEvent) throws -> [String: Any] {
            let line = event.line()
            XCTAssertEqual(line.last, 0x0a)
            XCTAssertEqual(line.filter { $0 == 0x0a }.count, 1, "One line per event")
            return try XCTUnwrap(try JSONSerialization.jsonObject(with: line) as? [String: Any])
        }
        XCTAssertEqual(Set(try object(.started(version: "v", credentialAvailable: true)).keys), ["event", "version", "credential"])
        XCTAssertEqual(Set(try object(.uploadProgress(jobID: Fixture.jobID, confirmedBytes: 5)).keys),
                       ["event", "job_id", "confirmed_bytes"])
        XCTAssertEqual(Set(try object(.ready(jobID: Fixture.jobID, token: Fixture.token, printerFile: "f", reportAgeMS: 3)).keys),
                       ["event", "job_id", "token", "printer_file", "report_age_ms"])
        XCTAssertEqual(Set(try object(.notSent(jobID: Fixture.jobID, stage: .upload, code: "c")).keys),
                       ["event", "job_id", "stage", "code"])
        let result = try object(.result(jobID: Fixture.jobID, outcome: .unknown, errCode: nil, reason: nil))
        XCTAssertEqual(Set(result.keys), ["event", "job_id", "outcome", "err_code", "reason"])
        XCTAssertTrue(result["err_code"] is NSNull)
        XCTAssertEqual(Set(try object(.watch(jobID: Fixture.jobID, state: .unconfirmed)).keys), ["event", "job_id", "state"])
        let line = String(decoding: LinkEvent.ready(jobID: Fixture.jobID, token: "t", printerFile: "a/b", reportAgeMS: 1).line(), as: UTF8.self)
        XCTAssertEqual(line, #"{"event":"ready","job_id":"\#(Fixture.jobID)","printer_file":"a/b","report_age_ms":1,"token":"t"}"# + "\n")
    }

    func testStartParsingIsStrict() {
        let h = try! Harness()
        guard case .start(let command) = parse(h.startCommand()) else { return XCTFail("valid start") }
        XCTAssertEqual(command.request, ProjectFileGoldenTests.request)
        XCTAssertEqual(command.plateIndex, 2)
        var withoutRack = Harness.defaultProject
        var mapping = withoutRack["mapping"] as! [String: Any]
        mapping.removeValue(forKey: "nozzle_mapping")
        withoutRack["mapping"] = mapping
        guard case .start(let plain) = parse(h.startCommand(project: withoutRack)) else { return XCTFail("optional nozzle_mapping") }
        XCTAssertNil(plain.request.nozzleMapping)

        func rejected(_ change: (inout [String: Any]) -> Void) -> Bool {
            var value = h.startCommand()
            change(&value)
            if case .startRejected(let id, "invalid_request") = parse(value) { return id == Fixture.jobID }
            return false
        }
        XCTAssertTrue(rejected { $0["extra"] = 1 })
        XCTAssertTrue(rejected { $0["plate_index"] = 2.5 })
        XCTAssertTrue(rejected { $0["plate_index"] = 65 })
        XCTAssertTrue(rejected { $0["artifact_sha256"] = String(repeating: "A", count: 64) })
        XCTAssertTrue(rejected { $0["artifact_byte_count"] = 0 })
        XCTAssertTrue(rejected { value in
            var project = value["project"] as! [String: Any]
            var options = project["options"] as! [String: Any]
            options["timelapse"] = 0
            project["options"] = options
            value["project"] = project
        })
        XCTAssertTrue(rejected { value in
            var project = value["project"] as! [String: Any]
            var options = project["options"] as! [String: Any]
            options["bed_leveling"] = 3
            project["options"] = options
            value["project"] = project
        })
        XCTAssertTrue(rejected { value in
            var project = value["project"] as! [String: Any]
            project["task_name"] = "bad\nname"
            value["project"] = project
        })
        XCTAssertTrue(rejected { value in
            var project = value["project"] as! [String: Any]
            var mapping = project["mapping"] as! [String: Any]
            mapping["ams_mapping2"] = [["ams_id": 0, "slot_id": 0]] // length differs from ams_mapping
            project["mapping"] = mapping
            value["project"] = project
        })
        var noID = h.startCommand()
        noID["job_id"] = "not-a-uuid"
        guard case .invalid = parse(noID) else { return XCTFail("no job id, no event") }
    }

    func testOtherCommands() {
        guard case .send(Fixture.jobID, Fixture.token) = parse(["cmd": "send", "job_id": Fixture.jobID, "token": Fixture.token])
        else { return XCTFail("send") }
        guard case .invalid = parse(["cmd": "send", "job_id": Fixture.jobID, "token": "short"]) else { return XCTFail("token") }
        guard case .invalid = parse(["cmd": "send", "job_id": Fixture.jobID, "token": Fixture.token, "x": 1]) else {
            return XCTFail("extra key")
        }
        guard case .shutdown = parse(["cmd": "shutdown"]) else { return XCTFail("shutdown") }
        guard case .requestRejected(Fixture.requestID, "control_unsupported") =
                parse(["cmd": "control", "request_id": Fixture.requestID, "action": "light_on"]) else {
            return XCTFail("phase 2 controls are refused")
        }
        guard case .requestRejected(Fixture.requestID, "invalid_mapping_query") =
                parse(["cmd": "nozzle_mapping", "request_id": Fixture.requestID, "body": ["command": "gcode_line"]]) else {
            return XCTFail("only the hotend query body is allowed")
        }
        guard case .invalid = LinkCommand.parse(Data("not json".utf8)) else { return XCTFail("garbage") }
        guard case .invalid = parse(["cmd": "print"]) else { return XCTFail("unknown") }
    }

    func testLineSplitterDropsOverlongLines() {
        var splitter = LineSplitter(maximum: 8)
        XCTAssertEqual(splitter.append(Data("abc\n12345".utf8)), [Data("abc".utf8)])
        XCTAssertEqual(splitter.append(Data("6789012\nok\n\n".utf8)), [Data("ok".utf8)], "The long line is dropped whole")
    }
}
