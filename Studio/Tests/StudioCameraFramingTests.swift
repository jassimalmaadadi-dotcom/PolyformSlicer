import CoreGraphics
import XCTest
@testable import Studio

final class StudioCameraFramingTests: XCTestCase {
    private let portrait = CGSize(width: 400, height: 800)
    private let landscape = CGSize(width: 800, height: 400)
    private let image = CGSize(width: 640, height: 480)

    func testFitUsesActualFrameAspectInBothOrientations() {
        XCTAssertEqual(StudioCameraFraming.fit(image: image, in: portrait), CGSize(width: 400, height: 300))
        XCTAssertEqual(StudioCameraFraming.fit(image: image, in: landscape).width, 1600 / 3, accuracy: 0.0001)
        XCTAssertEqual(StudioCameraFraming.fit(image: image, in: landscape).height, 400)
    }

    func testPinchKeepsOffCenterSubjectAtFingerAndAllowsCentroidMovement() {
        let fitted = StudioCameraFraming.fit(image: image, in: portrait)
        var framing = StudioCameraFraming()
        let finger = CGPoint(x: 100, y: 400)
        framing.adjust(by: 2, from: finger, to: CGPoint(x: 120, y: 400), fitted: fitted, viewport: portrait)
        XCTAssertEqual(framing.zoom, 2)
        let offset = framing.offset(fitted: fitted, viewport: portrait)
        XCTAssertEqual(offset.width, 120, accuracy: 0.0001)
        XCTAssertEqual(offset.height, 0, accuracy: 0.0001)
    }

    func testPanStopsAtContentEdgesAndCentersLetterboxedAxes() {
        for viewport in [portrait, landscape] {
            let fitted = StudioCameraFraming.fit(image: image, in: viewport)
            let center = CGPoint(x: viewport.width / 2, y: viewport.height / 2)
            var framing = StudioCameraFraming()
            framing.adjust(by: 2, from: center, to: center, fitted: fitted, viewport: viewport)
            for sign: CGFloat in [-1, 1] {
                let far = CGPoint(x: sign * 10_000, y: sign * 10_000)
                framing.adjust(by: 1, from: .zero, to: far, fitted: fitted, viewport: viewport)
                let offset = framing.offset(fitted: fitted, viewport: viewport)
                XCTAssertEqual(offset.width, sign * max(0, fitted.width - viewport.width / 2), accuracy: 0.0001)
                XCTAssertEqual(offset.height, sign * max(0, fitted.height - viewport.height / 2), accuracy: 0.0001)
            }
        }
    }

    func testZoomLimitsInvalidInputAndResetToFit() {
        let fitted = StudioCameraFraming.fit(image: image, in: portrait)
        var framing = StudioCameraFraming()
        framing.adjust(by: 8, from: .zero, to: .zero, fitted: fitted, viewport: portrait)
        XCTAssertEqual(framing.zoom, 4)
        let before = framing
        framing.adjust(by: .nan, from: .zero, to: .zero, fitted: fitted, viewport: portrait)
        framing.adjust(by: 0, from: .zero, to: .zero, fitted: fitted, viewport: portrait)
        framing.adjust(by: 2, from: .zero, to: .zero, fitted: .zero, viewport: portrait)
        XCTAssertEqual(framing, before)
        framing.adjust(by: 0.01, from: .zero, to: .zero, fitted: fitted, viewport: portrait)
        XCTAssertEqual(framing, StudioCameraFraming())
    }

    func testNewFramesResolutionRotationAndSameCameraReconnectKeepFocus() {
        let companion = StudioFramedCamera.companion(controller: UUID(), printer: "fixture-a")
        var inspection = StudioCameraInspection()
        inspection.select(companion)
        let fitted = StudioCameraFraming.fit(image: image, in: portrait)
        inspection.framing.adjust(by: 3, from: .init(x: 100, y: 400), to: .init(x: 120, y: 398),
                                  fitted: fitted, viewport: portrait)
        let before = inspection.framing
        inspection.select(nil)
        inspection.select(companion)
        let doubled = CGSize(width: image.width * 2, height: image.height * 2)
        let sameFit = StudioCameraFraming.fit(image: doubled, in: portrait)
        XCTAssertEqual(inspection.framing.offset(fitted: sameFit, viewport: portrait),
                       before.offset(fitted: fitted, viewport: portrait))
        _ = inspection.framing.offset(fitted: StudioCameraFraming.fit(image: doubled, in: landscape), viewport: landscape)
        XCTAssertEqual(inspection.framing, before)
    }

    func testSwitchingDirectOrCompanionPrinterStartsFitted() {
        let controller = UUID()
        let printers: [StudioFramedCamera] = [.direct(serial: "a"), .direct(serial: "b"),
            .companion(controller: controller, printer: "a"), .companion(controller: controller, printer: "b")]
        var inspection = StudioCameraInspection()
        let fitted = StudioCameraFraming.fit(image: image, in: portrait)
        for printer in printers {
            inspection.select(printer)
            XCTAssertEqual(inspection.framing, StudioCameraFraming())
            inspection.framing.adjust(by: 2, from: .zero, to: .zero, fitted: fitted, viewport: portrait)
            inspection.select(nil); inspection.select(printer)
            XCTAssertEqual(inspection.framing.zoom, 2)
        }
    }
}
