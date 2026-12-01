import Foundation
import SwiftUI
import XCTest
@testable import Studio

private final class SpeedReceiptClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value: TimeInterval = 100
    func now() -> TimeInterval { lock.lock(); defer { lock.unlock() }; return value }
    func advance(_ delta: TimeInterval) { lock.lock(); value += delta; lock.unlock() }
    func receipt() -> StudioDeviceStore.TransportReceipt {
        let instant = now()
        return .init(receivedAt: Date(timeIntervalSince1970: instant), receivedUptime: instant)
    }
}

/// Contractual certificate metadata only. Never opens a socket or starts media.
private final class SpeedCameraTransport: StudioLANTransport {
    var chain: [Data]? = [Data([1])]
    var usesRemoteAccess = false
    var verifiedCertificateChain: [Data]? { chain }
    private var callback: (@Sendable (StudioLANEvent) -> Void)?
    private(set) var commands = 0
    func connect(host: String, serial: String, accessCode: String, event: @escaping @Sendable (StudioLANEvent) -> Void) { callback = event }
    func disconnect() { }
    func requestFullStatus() { }
    func sendPrinterCommand(_ data: Data, completion: @escaping @Sendable (Bool) -> Void) { commands += 1; completion(false) }
    func emit(_ event: StudioLANEvent) { callback?(event) }
    func full(host: String = "192.168.1.10", url: String? = nil) throws {
        let report: [String: Any] = ["command":"push_status","msg":0,"printer_type":"C12","gcode_state":"IDLE",
            "bed_temper":25,"ipcam":["rtsp_url":url ?? "rtsps://\(host):322/streaming/live/1"]]
        emit(.message(try JSONSerialization.data(withJSONObject: ["print":report])))
    }
}

@MainActor final class StudioConnectivitySpeedTests: XCTestCase {
    @MainActor private final class CameraFixture {
        let clock = SpeedReceiptClock()
        var transports: [SpeedCameraTransport] = []
        let remote: Bool
        lazy var device = StudioDeviceStore(credentials: StudioPrinterMemoryCredentials(), endpoints: StudioPrinterMemoryEndpoint(),
            makeTransport: { [unowned self] in
                let transport = SpeedCameraTransport(); transport.usesRemoteAccess = remote
                transports.append(transport); return transport
            }, uptime: { [clock] in clock.now() }, date: { [clock] in Date(timeIntervalSince1970: clock.now()) },
            receiptClock: { [clock] in clock.receipt() }, modelHistory: .fixture(session: UUID()))
        init(remote: Bool = false) { self.remote = remote }
        func connect(host: String = "192.168.1.10", serial: String = "31BTEST000001") -> Bool {
            device.connect(name:"Synthetic camera printer",host:host,serial:serial,accessCode:"fixture",remember:false)
        }
    }
    private func settle(_ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(8)
        while !condition(), Date() < deadline { await Task.yield() }
        XCTAssertTrue(condition(), "Synthetic transport did not reach its required state")
    }
    /// Same admission composition as DeviceView: cameraAccess + reported valid URL.
    private func source(_ device: StudioDeviceStore) -> String? {
        guard let access = device.cameraAccess(),
              let url = StudioCameraAccessCheck.cameraURL(device.snapshot, host: access.host) else { return nil }
        return "direct|" + access.session.uuidString + "|" + url
    }

    func testStaleReportGapPreservesSameAuthenticatedCameraSourceWithoutCommands() async throws {
        for remote in [false,true] {
            let f = CameraFixture(remote:remote); defer { f.device.disconnect() }
            XCTAssertTrue(f.connect())
            let transport = try XCTUnwrap(f.transports.last)
            transport.emit(.subscribed); try transport.full()
            await settle { f.device.phase == .connected }
            let original = try XCTUnwrap(f.device.cameraAccess())
            XCTAssertEqual(original.remote,remote)
            let originalSource = try XCTUnwrap(source(f.device))
            f.clock.advance(35); f.device.checkFreshness()
            XCTAssertEqual(f.device.phase,.stale)
            XCTAssertFalse(f.device.statusIsFresh); XCTAssertFalse(f.device.canSendControlCommands)
            XCTAssertFalse(f.device.canSendLocalPrinterCommands)
            XCTAssertNotNil(f.device.cameraAccess(), "A report gap must not revoke a healthy independent camera on this same authenticated transport")
            XCTAssertEqual(source(f.device),originalSource)
            if let access = f.device.cameraAccess() {
                XCTAssertEqual(access.session,original.session); XCTAssertEqual(access.serial,original.serial)
                XCTAssertEqual(access.host,original.host); XCTAssertEqual(access.chain,original.chain)
                XCTAssertEqual(access.remote,original.remote)
            }
            do {
                _ = try await f.device.sendControlCommand(["command":"set_bed_temp","temp":80],timeout:0.05)
                XCTFail("View-only camera continuity cannot restore command authority")
            } catch { }
            XCTAssertEqual(transport.commands,0)
        }
    }

    func testCameraAccessNeedsFullStatusAndCurrentVerifiedChain() async throws {
        let f = CameraFixture(); defer { f.device.disconnect() }
        XCTAssertTrue(f.connect()); let transport = try XCTUnwrap(f.transports.last)
        XCTAssertNil(f.device.cameraAccess())
        transport.emit(.subscribed)
        await settle { f.device.phase == .awaitingStatus }
        XCTAssertNil(f.device.cameraAccess()); XCTAssertNil(source(f.device))
        try transport.full(); await settle { f.device.phase == .connected }
        XCTAssertNotNil(source(f.device))
        transport.chain = nil; XCTAssertNil(f.device.cameraAccess())
        transport.chain = []; XCTAssertNil(f.device.cameraAccess())
        XCTAssertEqual(transport.commands,0)
    }

    func testDisconnectedAndReplacementEpochCannotBorrowOldCameraCredentials() async throws {
        let f = CameraFixture(); defer { f.device.disconnect() }
        XCTAssertTrue(f.connect()); let old = try XCTUnwrap(f.transports.last)
        old.emit(.subscribed); try old.full(); await settle { f.device.phase == .connected }
        let first = try XCTUnwrap(f.device.cameraAccess())
        f.device.disconnect(); XCTAssertNil(f.device.cameraAccess()); XCTAssertNil(source(f.device))
        XCTAssertTrue(f.connect(host:"192.168.1.11",serial:"31BTEST000002"))
        let next = try XCTUnwrap(f.transports.last)
        next.emit(.subscribed); await settle { f.device.phase == .awaitingStatus }
        XCTAssertNil(f.device.cameraAccess())
        try old.full()
        for _ in 0..<30 { await Task.yield() }
        XCTAssertNil(f.device.cameraAccess(), "Late old-session reports cannot restore a replacement source")
        try next.full(host:"192.168.1.11"); await settle { f.device.phase == .connected }
        let replacement = try XCTUnwrap(f.device.cameraAccess())
        XCTAssertNotEqual(replacement.session,first.session); XCTAssertEqual(replacement.serial,"31BTEST000002")
        XCTAssertEqual(replacement.host,"192.168.1.11")
        XCTAssertEqual(old.commands+next.commands,0)
    }

    func testInvalidOrDifferentPrinterCameraURLNeverBecomesPlayableSource() async throws {
        for url in ["http://192.168.1.10:322/streaming/live/1", "rtsps://192.168.1.11:322/streaming/live/1", "rtsps://192.168.1.10:443/streaming/live/1"] {
            let f = CameraFixture(); defer { f.device.disconnect() }
            XCTAssertTrue(f.connect()); let transport = try XCTUnwrap(f.transports.last)
            transport.emit(.subscribed); try transport.full(url:url); await settle { f.device.phase == .connected }
            XCTAssertNil(source(f.device))
            f.clock.advance(35); f.device.checkFreshness(); XCTAssertNil(source(f.device))
            XCTAssertEqual(transport.commands,0)
        }
    }

    func testCameraOffBackgroundAndExistingLeasePoliciesRemainClosed() async throws {
        let f = CameraFixture(); defer { f.device.disconnect() }
        XCTAssertTrue(f.connect()); let transport = try XCTUnwrap(f.transports.last)
        transport.emit(.subscribed); try transport.full(); await settle { f.device.phase == .connected }
        let key = try XCTUnwrap(source(f.device))
        XCTAssertFalse(StudioCameraAutoPlay.shouldStart(wantsLive:false,source:key,alreadyStarted:nil,playersIdle:true,foreground:true,checkBusy:false))
        XCTAssertFalse(StudioCameraAutoPlay.shouldStart(wantsLive:true,source:key,alreadyStarted:nil,playersIdle:true,foreground:false,checkBusy:false))
        XCTAssertFalse(StudioCameraAutoPlay.shouldStart(wantsLive:true,source:key,alreadyStarted:key,playersIdle:false,foreground:true,checkBusy:false))
        XCTAssertFalse(StudioCameraAutoPlay.shouldStart(wantsLive:true,source:key,alreadyStarted:nil,playersIdle:true,foreground:true,checkBusy:true))
        XCTAssertTrue(StudioCameraScenePolicy.shouldStop(.background))
        f.device.sceneEnteredBackground(); XCTAssertFalse(f.device.canSendControlCommands)
        XCTAssertEqual(transport.commands,0)
    }

    func testColdNormalStreamsNeverWaitForAnUnprovenDirectAttempt() {
        for stream in ["printer","controller","camera"] {
            for failures in [0,1,7] {
                let actualWait = StudioDirectLink.streamWait(3,failures:failures,directOnly:false,networkPreviouslyTrusted:false)
                XCTAssertEqual(actualWait,0,"\(stream) must take the relay immediately while direct is not ready")
            }
        }
        XCTAssertEqual(StudioDirectLink.streamWait(14,failures:0,directOnly:true,networkPreviouslyTrusted:false),14)
        XCTAssertEqual(StudioDirectLink.streamWait(14,failures:7,directOnly:true,networkPreviouslyTrusted:false),14)
    }
}
