import XCTest
import Network
import Combine
import dnssd
@testable import Studio

final class StudioComputerDiscoveryTests: XCTestCase {
    private let session = String(repeating: "a", count: 32)
    private func decode(_ fields: [String: String], service: String? = nil, domain: String = "local.", type: String = "_studio-pair._tcp") -> StudioDiscoveredComputer? {
        StudioDiscoveredComputer.decode(endpoint: .service(name: service ?? session, type: type, domain: domain, interface: nil), record: NWTXTRecord(fields))
    }
    func testMacAndWindowsUseIdenticalDiscoveryFields() {
        for name in ["Workshop Mac", "Workshop PC"] {
            let computer = decode(["v":"2", "id":session, "name":name])
            XCTAssertEqual(computer?.id, session); XCTAssertEqual(computer?.name, name)
            XCTAssertNotNil(decode(["v":"2", "id":session, "name":name], domain: "local", type: "_studio-pair._tcp."))
        }
    }
    func testDiscoveryRejectsUnboundSessionUnexpectedFieldsAndWrongProtocol() {
        let valid = ["v":"2", "id":session, "name":"Workshop computer"]
        XCTAssertNil(decode(valid, service: String(repeating: "b", count: 32)))
        XCTAssertNil(decode(valid, domain: "example.com."))
        XCTAssertNil(decode(valid, type: "_unrelated._tcp"))
        for (key, value) in [("v", "1"), ("id", "../computer"), ("name", ""), ("name", "A\nB"), ("name", String(repeating: "a", count: 81)), ("code", "123456")] {
            var fields = valid; fields[key] = value; XCTAssertNil(decode(fields))
        }
    }
    func testV3AdvertCarriesItsHintAndStateAndV2StillDecodes() {
        let v3 = decode(["v":"3", "id":session, "name":"Workshop Mac", "mac":"0123456789abcdef", "state":"new"])
        XCTAssertEqual(v3?.version, 3); XCTAssertEqual(v3?.macHint, "0123456789abcdef"); XCTAssertEqual(v3?.isReady, false)
        XCTAssertEqual(decode(["v":"3", "id":session, "name":"Workshop Mac", "mac":"0123456789abcdef", "state":"ready"])?.isReady, true)
        let v2 = decode(["v":"2", "id":session, "name":"Workshop Mac"])
        XCTAssertEqual(v2?.version, 2); XCTAssertNil(v2?.macHint); XCTAssertEqual(v2?.isReady, false)
    }
    func testV3AdvertRejectsMissingExtraOrMalformedFields() {
        let valid = ["v":"3", "id":session, "name":"Workshop Mac", "mac":"0123456789abcdef", "state":"new"]
        XCTAssertNotNil(decode(valid))
        for (key, value) in [("mac", "0123456789ABCDEF"), ("mac", "0123456789abcde"), ("mac", "0123456789abcdef0"), ("mac", "g123456789abcdef"),
                             ("state", "Ready"), ("state", "set-up"), ("state", ""), ("v", "4"), ("name", ""), ("code", "123456"),
                             ("printer", "x")] {
            var fields = valid; fields[key] = value; XCTAssertNil(decode(fields), "\(key)=\(value)")
        }
        for key in ["mac", "state", "name", "id"] {
            var fields = valid; fields.removeValue(forKey: key); XCTAssertNil(decode(fields), "missing \(key)")
        }
        // A v2 record with v3 keys, or a v3 record without them, is neither shape.
        XCTAssertNil(decode(["v":"2", "id":session, "name":"Workshop Mac", "mac":"0123456789abcdef", "state":"new"]))
        XCTAssertNil(decode(["v":"3", "id":session, "name":"Workshop Mac"]))
        XCTAssertNil(decode(valid, service: String(repeating: "b", count: 32)))
    }
    func testCodeInputRetainsLeadingZerosAndNormalizesDecimalKeyboardDigits() {
        XCTAssertEqual(StudioPairingCodeEntry.keyboardDigits("００１ ２３４"), "001234")
        XCTAssertEqual(StudioPairingCodeEntry.keyboardDigits("0000"), "0000")
        XCTAssertNil(StudioPairingCodeEntry.keyboardDigits("12345678"))
        XCTAssertNil(StudioPairingCodeEntry.keyboardDigits("123abc"))
        XCTAssertEqual(StudioPairingCodeEntry.normalized("00 0012"), "000012")
        XCTAssertEqual(StudioPairingCodeEntry.normalized("٠٠١٢٣٤"), "001234")
        XCTAssertEqual(StudioPairingCodeEntry.normalized("1234567"), "123456")
        XCTAssertTrue(StudioPairingCodeEntry.isComplete("000012"))
        XCTAssertFalse(StudioPairingCodeEntry.isComplete("12345"))
        XCTAssertFalse(StudioPairingCodeEntry.isComplete("12345a"))
    }
    func testLocalAvailabilityKeepsUnknownAndRecognizesPermissionDenial() {
        XCTAssertEqual(StudioComputerLocalAvailability(status: .requiresConnection, localNetworkDenied: false), .unknown)
        XCTAssertEqual(StudioComputerLocalAvailability(status: .satisfied, localNetworkDenied: false), .available)
        XCTAssertEqual(StudioComputerLocalAvailability(status: .unsatisfied, localNetworkDenied: false), .unavailable)
        XCTAssertEqual(StudioComputerLocalAvailability(status: .unsatisfied, localNetworkDenied: true), .denied)
    }

    @MainActor func testAvailabilityMonitorPublishesAndCancelsItsOwnedEvents() async {
        let events = AvailabilityEvents()
        let discovery = StudioComputerDiscovery(makePathEvents: { events })
        XCTAssertEqual(discovery.localAvailability, .unknown)
        XCTAssertEqual(events.starts, 0)
        discovery.startAvailabilityMonitoring()
        XCTAssertEqual(events.starts, 1)
        await expectAvailability(discovery, .unavailable) { events.emit(.unavailable) }
        await expectAvailability(discovery, .available) { events.emit(.available) }
        discovery.stop()
        XCTAssertEqual(events.cancellations, 1)
        XCTAssertEqual(discovery.localAvailability, .unknown)
    }

    @MainActor func testRestartedAvailabilityMonitorRejectsTheOldGeneration() async {
        let old = AvailabilityEvents(), current = AvailabilityEvents()
        var pending = [old, current]
        let discovery = StudioComputerDiscovery(makePathEvents: { pending.removeFirst() })
        discovery.startAvailabilityMonitoring()
        await expectAvailability(discovery, .unavailable) { old.emit(.unavailable) }
        discovery.startAvailabilityMonitoring()
        XCTAssertEqual(old.cancellations, 1)
        await expectAvailability(discovery, .available) { current.emit(.available) }
        let late = expectation(description: "retired path observation is ignored"); late.isInverted = true
        let observation = discovery.$localAvailability.dropFirst().sink { _ in late.fulfill() }
        old.emit(.denied)
        await fulfillment(of: [late], timeout: 0.1)
        observation.cancel()
        XCTAssertEqual(discovery.localAvailability, .available)
        discovery.stop()
    }

    @MainActor func testStoppedAvailabilityMonitorCannotPublishALateFailure() async {
        let events = AvailabilityEvents()
        let discovery = StudioComputerDiscovery(makePathEvents: { events })
        discovery.startAvailabilityMonitoring(); discovery.stop()
        let late = expectation(description: "stopped observation is ignored"); late.isInverted = true
        let observation = discovery.$localAvailability.dropFirst().sink { _ in late.fulfill() }
        events.emit(.unavailable)
        await fulfillment(of: [late], timeout: 0.1)
        observation.cancel()
        XCTAssertEqual(discovery.localAvailability, .unknown)
    }

    @MainActor func testOnlyRecognizedBrowserPermissionDenialOffersSettings() {
        let discovery = StudioComputerDiscovery(makePathEvents: { XCTFail("No observation needed"); return AvailabilityEvents() })
        discovery.receiveBrowserState(.waiting(.dns(DNSServiceErrorType(kDNSServiceErr_PolicyDenied))))
        XCTAssertTrue(discovery.permissionDenied)
        XCTAssertEqual(discovery.message, StudioMacPairingWords.localNetworkPermission)
        discovery.receiveBrowserState(.waiting(.posix(.ENETDOWN)))
        XCTAssertFalse(discovery.permissionDenied)
        XCTAssertEqual(discovery.message, StudioMacPairingWords.searchFailed)
        discovery.receiveBrowserState(.ready)
        XCTAssertFalse(discovery.permissionDenied)
        XCTAssertNil(discovery.message)
    }

    @MainActor private func expectAvailability(_ discovery: StudioComputerDiscovery,
                                              _ value: StudioComputerLocalAvailability,
                                              send: () -> Void) async {
        let update = expectation(description: "owned path observation arrives")
        let observation = discovery.$localAvailability.dropFirst().filter { $0 == value }.prefix(1).sink { _ in update.fulfill() }
        send()
        await fulfillment(of: [update], timeout: 1)
        observation.cancel()
        XCTAssertEqual(discovery.localAvailability, value)
    }

}

private final class AvailabilityEvents: StudioComputerPathEvents, @unchecked Sendable {
    private var update: (@Sendable (StudioComputerLocalAvailability) -> Void)?
    private(set) var starts = 0
    private(set) var cancellations = 0
    func start(queue: DispatchQueue, onUpdate: @escaping @Sendable (StudioComputerLocalAvailability) -> Void) {
        starts += 1; update = onUpdate
    }
    // Retain the callback deliberately so tests can deliver a late event after cancellation.
    func cancel() { cancellations += 1 }
    func emit(_ value: StudioComputerLocalAvailability) { update?(value) }
}
