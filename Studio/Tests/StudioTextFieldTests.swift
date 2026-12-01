import SwiftUI
import UIKit
import XCTest
@testable import Studio

@MainActor final class StudioTextFieldTests: XCTestCase {
    func testUnchangedRenderPreservesNativeEditAndExplicitRevertStillApplies() {
        var modelText = "PLA"
        let view = StudioTextField(text: Binding(get: { modelText }, set: { modelText = $0 }),
                                   title: "Type", identifier: "settings.filament_type",
                                   contextIdentity: "material:0", isFocused: .constant(false))
        let coordinator = view.makeCoordinator()
        let field = StudioTextField.PlainTextField()
        coordinator.field = field
        coordinator.receiveModelText(modelText, context: "material:0", in: field)

        // UIKit has changed the field, but its editingChanged target has not
        // run yet. A render of the last model value must preserve this input.
        field.text = "PLA-CF"
        coordinator.receiveModelText(modelText, context: "material:0", in: field)
        XCTAssertEqual(field.text, "PLA-CF")
        coordinator.textChanged(field)
        XCTAssertEqual(modelText, "PLA-CF")
        coordinator.receiveModelText(modelText, context: "material:0", in: field)

        modelText = "PLA"
        coordinator.receiveModelText(modelText, context: "material:0", in: field)
        XCTAssertEqual(field.text, "PLA", "An explicit model Revert must still replace the accepted edit")
    }

    func testPresentedTextSheetFlushesPendingNativeSuffixOnPickerFocusRelease() async throws {
        let storage = FileManager.default.temporaryDirectory.appendingPathComponent("text-sheet-boundary-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: storage) }
        // An unstarted model and a new-text sheet: no engine or add action.
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: storage)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        let presenter = UIViewController()
        window.rootViewController = presenter
        window.makeKeyAndVisible()
        let sheet = UIHostingController(rootView: StudioTextSheet(model: model, objectID: "test-object"))
        sheet.modalPresentationStyle = .formSheet
        presenter.present(sheet, animated: false)
        defer {
            window.endEditing(true)
            presenter.dismiss(animated: false)
            window.isHidden = true; window.rootViewController = nil
            previous?.makeKeyAndVisible()
        }
        func fields(_ view: UIView) -> [UITextField] {
            (view as? UITextField).map { [$0] } ?? view.subviews.flatMap(fields)
        }
        func currentField() -> UITextField? {
            fields(window).first { $0.accessibilityIdentifier == "text.value" }
        }
        let shown = expectation(for: NSPredicate { _, _ in
            currentField()?.window === window && presenter.presentedViewController === sheet
        }, evaluatedWith: nil)
        await fulfillment(of: [shown], timeout: 3)
        let field = try XCTUnwrap(currentField())
        let coordinator = try XCTUnwrap(field.delegate as? StudioTextField.Coordinator)
        XCTAssertEqual(field.accessibilityLabel, "Text")
        XCTAssertEqual(field.placeholder, "Type your text")
        XCTAssertGreaterThanOrEqual(field.intrinsicContentSize.height, 44)
        XCTAssertEqual(field.keyboardType, .default)
        XCTAssertNil(field.inputView)
        XCTAssertEqual(field.font?.pointSize, coordinator.parent.bodyDisplaySize)
        XCTAssertTrue(field.becomeFirstResponder())
        let focused = expectation(for: NSPredicate { _, _ in field.isFirstResponder && coordinator.parent.isFocused }, evaluatedWith: nil)
        await fulfillment(of: [focused], timeout: 3)
        field.text = "Font sample draf"
        field.sendActions(for: .editingChanged)
        field.text = "Font sample draft" // UIKit has not yet sent editingChanged for the suffix.
        XCTAssertEqual(coordinator.parent.text, "Font sample draf")
        coordinator.receiveModelText(coordinator.parent.text, context: coordinator.parent.contextIdentity, in: field)
        XCTAssertEqual(field.text, "Font sample draft", "An unchanged model snapshot must not erase the native suffix")
        XCTAssertTrue(UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil))
        XCTAssertFalse(field.isFirstResponder)
        XCTAssertEqual(coordinator.parent.text, "Font sample draft", "Picker focus release must synchronously publish the final native text")
        XCTAssertTrue(currentField() === field)
    }

    func testMaterialContextChangeAppliesEvenWhenItsTextMatchesTheLastSnapshot() {
        let view = StudioTextField(text: .constant("Generic"), title: "Vendor",
                                   identifier: "settings.filament_vendor", isFocused: .constant(false))
        let coordinator = view.makeCoordinator()
        let field = StudioTextField.PlainTextField()
        coordinator.field = field
        coordinator.receiveModelText("Generic", context: "material:0", in: field)
        field.text = "POLYFORM"

        coordinator.receiveModelText("Generic", context: "material:1", in: field)
        XCTAssertEqual(field.text, "Generic", "Changing slots must not carry an in-flight value into the other material")
        XCTAssertGreaterThanOrEqual(field.intrinsicContentSize.height, 44)
        XCTAssertNil(field.inputView, "Plain text retains the system keyboard")
    }
}
