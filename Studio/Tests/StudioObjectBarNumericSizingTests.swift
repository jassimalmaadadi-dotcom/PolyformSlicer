import XCTest
import SwiftUI
import UIKit
@testable import Studio

#if targetEnvironment(simulator)
@MainActor final class StudioObjectBarNumericSizingTests: XCTestCase {
    func testActualCompactTextFitsForSignedAngleAndScaleAtDefaultAndLargeText() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first { $0.activationState == .foregroundActive })
        let previous = scene.windows.first(where: \.isKeyWindow), window = UIWindow(windowScene: scene)
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKeyAndVisible() }
        func fields(_ view: UIView) -> [UITextField] {
            (view as? UITextField).map { [$0] } ?? view.subviews.flatMap(fields)
        }
        for size in [DynamicTypeSize.large, .accessibility3] {
            let contents = HStack {
                StudioBarField(symbol: "arrow.trianglehead.clockwise.rotate.90", label: "Rotation", unit: "°",
                    value: -179.9, digits: 0...1, width: StudioBarField.rotationValueWidth, identifier: "test.rotation", filled: true, expands: false) { _ in }
                StudioBarField(label: "Scale", unit: "%", value: 162.3, digits: 0...1, width: StudioBarField.scaleValueWidth,
                    identifier: "test.scale", filled: true, expands: false) { _ in }
            }.environment(\.dynamicTypeSize, size)
            let host = UIHostingController(rootView: contents)
            window.rootViewController = host; window.makeKeyAndVisible(); host.view.layoutIfNeeded()
            for _ in 0..<100 where fields(window).filter({ !($0.text ?? "").isEmpty }).count < 2 { try await Task.sleep(for: .milliseconds(10)) }
            for id in ["test.rotation", "test.scale"] {
                let field = try XCTUnwrap(fields(window).first { $0.accessibilityIdentifier == id })
                let text = try XCTUnwrap(field.text), font = try XCTUnwrap(field.font)
                XCTAssertFalse(text.isEmpty)
                let measured = (text as NSString).size(withAttributes: [.font: font]).width
                XCTAssertLessThanOrEqual(measured, field.textRect(forBounds: field.bounds).width + 0.5,
                    "\(id) should show its complete formatted value at \(size)")
                XCTAssertGreaterThanOrEqual(field.bounds.width, 44); XCTAssertGreaterThanOrEqual(field.bounds.height, 44)
            }
        }
    }
}
#endif
