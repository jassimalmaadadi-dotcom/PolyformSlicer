import XCTest

@MainActor final class StudioPackageUITests: XCTestCase {
    func testUnpairedPrintOpensSetupDirectlyAndKeepsTheSlice() throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("Isolated simulator setup only")
        #else
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .landscapeLeft
        let app = XCUIApplication()
        app.launchEnvironment["STUDIO_UI_TEST_SESSION"] = UUID().uuidString
        app.launchEnvironment["STUDIO_DEVICE_STAGE"] = StudioDeviceLayoutChoice.value
        app.launchEnvironment["STUDIO_UI_TEST_PACKAGE_FIXTURE"] = "cube"
        app.launchEnvironment["STUDIO_CONTROLLER_TEST_CONFIGURATION"] = "0"
        app.launchEnvironment["STUDIO_UI_TEST_APPEARANCE"] = "Light"
        app.launch()
        addTeardownBlock { @MainActor in app.terminate() }
        waitEnabled(app.buttons["slice.plate"], timeout: 120)
        app.buttons["slice.plate"].tap()
        waitEnabled(app.buttons["print.plate"], timeout: 300)
        app.buttons["print.plate"].tap()
        waitEnabled(app.buttons["print.sheet.openPrinter"], timeout: 120)
        XCTAssertTrue(app.staticTexts["Not connected"].exists)
        XCTAssertFalse(app.staticTexts["Needs attention"].exists)
        XCTAssertEqual(app.staticTexts["print.sheet.route"].label, "Set up your printer connection")
        XCTAssertFalse(app.buttons["print.sheet.send"].isEnabled)
        XCTAssertTrue(app.staticTexts["print.sheet.offlineHelp"].waitForExistence(timeout: 15))
        XCTAssertTrue(app.buttons["print.sheet.saveSlicedFile"].isEnabled)
        XCTAssertFalse(app.buttons["print.sheet.sendFileOnly"].isEnabled)
        capture("whole-app-unpaired-print")
        app.buttons["print.sheet.openPrinter"].tap()
        XCTAssertTrue(app.buttons["setup.close"].waitForExistence(timeout: 15))
        XCTAssertFalse(app.segmentedControls["connection.tab"].exists, "First setup should present one decision")
        XCTAssertTrue(app.buttons["connection.manualFallback"].exists, "Manual entry stays available below automatic setup")
        XCTAssertTrue(app.buttons["setup.way.home"].waitForExistence(timeout: 10), "First setup asks how Studio is used")
        XCTAssertTrue(app.buttons["setup.way.homeAndAway"].exists)
        XCTAssertFalse(app.textFields["device.host"].exists, "First setup finds the printer without asking for its address")
        capture("whole-app-print-direct-setup")
        app.buttons["setup.close"].tap()
        waitEnabled(app.buttons["workspace.preview"])
        app.buttons["workspace.preview"].tap()
        XCTAssertTrue(app.descendants(matching: .any)["preview.layer"].waitForExistence(timeout: 15))
        XCTAssertTrue(app.buttons["print.plate"].isEnabled, "Leaving setup preserves the completed slice")
        #endif
    }

    func testHistoricalMotionReviewCanBeCancelledInLightAndDarkWithoutAcknowledgingOrPrinting() throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("Isolated simulator review fixture only")
        #else
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .landscapeLeft
        for appearance in ["Light", "Dark"] {
            let app = XCUIApplication(), session = UUID()
            app.launchEnvironment["STUDIO_UI_TEST_SESSION"] = session.uuidString
            app.launchEnvironment["STUDIO_DEVICE_STAGE"] = StudioDeviceLayoutChoice.value
            app.launchEnvironment["STUDIO_UI_TEST_PACKAGE_FIXTURE"] = "cube"
            app.launchEnvironment["STUDIO_UI_TEST_DEVICE_FIXTURE"] = "print-hotends"
            app.launchEnvironment["STUDIO_UI_TEST_CONTROLLER_PRESENTATION_FIXTURE"] = "motion-admission-blocked"
            app.launchEnvironment["STUDIO_CONTROLLER_TEST_CONFIGURATION"] = "0"
            app.launchEnvironment["STUDIO_UI_TEST_APPEARANCE"] = appearance
            app.launch()
            addTeardownBlock { @MainActor in app.terminate() }
            waitEnabled(app.buttons["workspace.device"]); app.buttons["workspace.device"].tap()
            waitEnabled(app.buttons["device.connection.open"]); app.buttons["device.connection.open"].tap()
            let connectionStatus = app.staticTexts["device.connection.status"]
            let connected = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND label == %@", "Connected"),
                object: connectionStatus)
            XCTAssertEqual(XCTWaiter.wait(for: [connected], timeout: 30), .completed)
            XCTAssertTrue(app.buttons["device.connection.open"].waitForNonExistence(timeout: 30),
                "The paired Mac must also be connected before opening Print")
            XCTAssertEqual(connectionStatus.label, "Connected")
            waitEnabled(app.buttons["workspace.prepare"]); app.buttons["workspace.prepare"].tap()
            waitEnabled(app.buttons["slice.plate"]); app.buttons["slice.plate"].tap()
            waitEnabled(app.buttons["print.plate"], timeout: 300); app.buttons["print.plate"].tap()
            let open = app.buttons["print.sheet.motionReview.open"]
            waitEnabled(open, timeout: 180)
            // The pill shows only the printer's own state; the footer gives the reason and its step.
            XCTAssertFalse(app.staticTexts["Needs attention"].exists)
            XCTAssertTrue(["Ready", "Busy", "Connected"].contains { app.staticTexts[$0].exists },
                          "The pill shows the connected printer's own state")
            XCTAssertFalse(app.buttons["print.sheet.send"].isEnabled)
            XCTAssertFalse(app.staticTexts["Not connected"].exists)
            capture("motion-admission-" + appearance.lowercased() + "-blocked")
            open.tap()
            let confirm = app.buttons["print.sheet.motionReview.confirm"], cancel = app.buttons["print.sheet.motionReview.cancel"]
            waitEnabled(confirm); waitEnabled(cancel)
            XCTAssertEqual(confirm.label, "I've checked — resolve warning")
            XCTAssertTrue(app.staticTexts["Previous Home action"].exists)
            XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "no movement is waiting to start")).firstMatch.exists)
            let diagnostic = app.staticTexts["controller.presentationFixture"]
            XCTAssertTrue(diagnostic.exists)
            func assertNoAction() throws {
                let value = try XCTUnwrap(diagnostic.value as? String)
                let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(value.utf8)) as? [String: Any])
                XCTAssertEqual(fields["store_connected"] as? Bool, true)
                XCTAssertEqual(fields["network_client_created"] as? Bool, false)
                for key in ["motion_review_acknowledgments", "physical_submits", "metadata_uploads", "preparation_submits", "unsupported_calls"] {
                    XCTAssertEqual(fields[key] as? Int, 0, key)
                }
            }
            try assertNoAction()
            capture("motion-admission-" + appearance.lowercased() + "-review")
            cancel.tap(); waitEnabled(open)
            XCTAssertFalse(confirm.exists)
            XCTAssertFalse(app.buttons["print.sheet.send"].isEnabled)
            open.tap(); waitEnabled(confirm)
            try assertNoAction()
            cancel.tap(); app.buttons["print.sheet.close"].tap()
            app.terminate()
        }
        #endif
    }

    func testDeferredPrinterReportShowsPrintSheetNotice() {
        continueAfterFailure = false
        let app = XCUIApplication()
        addTeardownBlock { @MainActor in app.terminate() }
        app.launchEnvironment["STUDIO_UI_TEST_SESSION"] = UUID().uuidString
        app.launchEnvironment["STUDIO_DEVICE_STAGE"] = StudioDeviceLayoutChoice.value
        app.launchEnvironment["STUDIO_UI_TEST_PACKAGE_FIXTURE"] = "cube"
        app.launchEnvironment["STUDIO_UI_TEST_DEVICE_FIXTURE"] = "print-hotends"
        app.launchEnvironment["STUDIO_UI_TEST_STATUS_LIMITER"] = "p1"
        app.launchEnvironment["STUDIO_CONTROLLER_TEST_CONFIGURATION"] = "0"
        XCUIDevice.shared.orientation = .landscapeLeft
        app.launch()
        let slice = app.buttons["slice.plate"]
        waitEnabled(slice); slice.tap()
        let printPlate = app.buttons["print.plate"]
        waitEnabled(printPlate, timeout: 300); printPlate.tap()
        let notice = app.staticTexts["print.report-refresh-notice"]
        XCTAssertTrue(notice.waitForExistence(timeout: 30))
        XCTAssertTrue(notice.label.contains("may be out of date"))
        app.buttons["print.sheet.close"].tap()
    }

    func testRetainedPrintShowsItsOwnNameWithoutCurrentProjectPreview() throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("Isolated simulator history only")
        #else
        continueAfterFailure = false
        let app = XCUIApplication()
        addTeardownBlock { @MainActor in app.terminate() }
        app.launchEnvironment["STUDIO_UI_TEST_SESSION"] = UUID().uuidString
        app.launchEnvironment["STUDIO_DEVICE_STAGE"] = StudioDeviceLayoutChoice.value
        app.launchEnvironment["STUDIO_UI_TEST_PACKAGE_FIXTURE"] = "cube"
        app.launchEnvironment["STUDIO_UI_TEST_DEVICE_FIXTURE"] = "print-hotends"
        app.launchEnvironment["STUDIO_UI_TEST_PRINT_HISTORY_FIXTURE"] = "retained"
        app.launchEnvironment["STUDIO_CONTROLLER_TEST_CONFIGURATION"] = "0"
        XCUIDevice.shared.orientation = .landscapeLeft
        app.launch()
        waitEnabled(app.buttons["slice.plate"])
        app.buttons["slice.plate"].tap()
        waitEnabled(app.buttons["print.plate"], timeout: 300)
        app.buttons["print.plate"].tap()
        XCTAssertTrue(app.staticTexts["Earlier Benchy"].waitForExistence(timeout: 30))
        XCTAssertFalse(app.staticTexts["print.sheet.title"].exists)
        XCTAssertFalse(app.staticTexts["print.sheet.plate"].exists)
        XCTAssertFalse(app.staticTexts["print.sheet.bed"].exists)
        XCTAssertFalse(app.staticTexts["Print time"].exists)
        capture("retained-job-correct-identity")
        app.buttons["print.sheet.close"].tap()
        #endif
    }

    func testAwayH2CHotendReviewRecoversFromMissingModelAndTimeoutWithoutPrinting() throws {
        try checkAwayH2C(productOnly: false)
    }

    func testAwayH2CProductOnlyRequiresMatchingHardwareBeforeReviewWithoutPrinting() throws {
        try checkAwayH2C(productOnly: true)
    }

    private func checkAwayH2C(productOnly: Bool) throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("Synthetic Companion and printer reports only")
        #else
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .landscapeLeft
        let app = XCUIApplication()
        app.launchEnvironment["STUDIO_UI_TEST_SESSION"] = UUID().uuidString
        app.launchEnvironment["STUDIO_DEVICE_STAGE"] = StudioDeviceLayoutChoice.value
        app.launchEnvironment["STUDIO_UI_TEST_PACKAGE_FIXTURE"] = "cube"
        app.launchEnvironment["STUDIO_UI_TEST_DEVICE_FIXTURE"] = "print-hotends-away"
        app.launchEnvironment["STUDIO_UI_TEST_CONTROLLER_PRESENTATION_FIXTURE"] = "print-hotends-away"
        app.launchEnvironment["STUDIO_UI_TEST_H2C_PRODUCT_ONLY"] = productOnly ? "1" : "0"
        app.launchEnvironment["STUDIO_CONTROLLER_TEST_CONFIGURATION"] = "0"
        app.launch()
        addTeardownBlock { @MainActor in app.terminate() }
        waitEnabled(app.buttons["slice.plate"]); app.buttons["slice.plate"].tap()
        waitEnabled(app.buttons["print.plate"], timeout: 300); app.buttons["print.plate"].tap()

        let status = app.staticTexts["print.sheet.hotends.status"]
        let retry = app.buttons["print.sheet.hotends.askAgain"]
        let send = app.buttons["print.sheet.send"]
        let slot = app.buttons["print.sheet.slot.1"]
        let route = app.staticTexts["print.sheet.route"]
        let choice = app.buttons["print.sheet.hotend.1.choose"]
        XCTAssertTrue((productOnly ? choice : status).waitForExistence(timeout: 180))
        XCTAssertEqual(route.label, "Companion · Away")
        let spool = try XCTUnwrap(slot.value as? String)
        XCTAssertTrue(spool.contains("A4") && spool.contains("PLA"), spool)
        if !productOnly {
            XCTAssertFalse(send.isEnabled)
            XCTAssertFalse(app.staticTexts["Ready to print"].exists)
            capture("hotends-away-missing-code")
            XCTAssertEqual(status.label, "Companion has the printer name but no model code. Hotend assignments haven’t been requested.")
            XCTAssertEqual(retry.label, "Refresh printer")
            for _ in 0..<3 where !retry.isHittable { app.swipeUp() }
            waitEnabled(retry); retry.tap()

            // Re-reading the same report must explain why the refresh didn't
            // help, without sending a mapping query or starting a retry loop.
            let stillMissing = "Companion still has no printer model code. No hotend request was sent. Save to Files or connect directly on the printer’s network."
            expectation(for: NSPredicate(format: "exists == true AND label == %@", stillMissing), evaluatedWith: status)
            waitForExpectations(timeout: 15)
            XCTAssertFalse(send.isEnabled)
            XCTAssertEqual(route.label, "Companion · Away")
            XCTAssertEqual(slot.value as? String, spool)
            XCTAssertEqual(retry.label, "Refresh printer")
            capture("hotends-away-still-missing-code")
            waitEnabled(retry, timeout: 15); retry.tap()

            // Only the authenticated model code changes. The first real query
            // receives Companion's mapping_timeout, which must allow a manual retry.
            expectation(for: NSPredicate(format: "exists == true AND label == %@", "Ask again"), evaluatedWith: retry)
            waitForExpectations(timeout: 25)
            XCTAssertTrue(status.label.contains("didn't answer"), status.label)
            XCTAssertFalse(send.isEnabled)
            XCTAssertEqual(route.label, "Companion · Away")
            XCTAssertEqual(slot.value as? String, spool)
            capture("hotends-away-timeout")
            waitEnabled(retry, timeout: 15); retry.tap()

            XCTAssertTrue(choice.waitForExistence(timeout: 25))
        }
        XCTAssertTrue(choice.isEnabled)
        XCTAssertEqual(choice.value as? String, "Right toolhead")
        XCTAssertEqual(route.label, "Companion · Away")
        XCTAssertEqual(slot.value as? String, spool)
        XCTAssertFalse(status.exists)
        XCTAssertFalse(retry.exists)
        XCTAssertTrue(send.isEnabled)
        XCTAssertTrue(app.staticTexts["Ready to print"].exists)
        capture(productOnly ? "hotends-away-product-only-reviewed" : "hotends-away-reviewed")
        app.buttons["print.sheet.close"].tap()
        let diagnostic = app.staticTexts["controller.presentationFixture"]
        XCTAssertTrue(diagnostic.waitForExistence(timeout: 15))
        let value = try XCTUnwrap(diagnostic.value as? String)
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(value.utf8)) as? [String: Any])
        XCTAssertEqual(fields["client_creations"] as? Int, 1, "Keep the same Companion connection")
        XCTAssertEqual(fields["inventory_reads"] as? Int, productOnly ? 1 : 3, "One preparation plus explicit refreshes")
        XCTAssertEqual(fields["hotend_queries"] as? Int, productOnly ? 1 : 2, "No automatic loop after failure")
        for key in ["direct_commands", "physical_submits", "metadata_uploads", "preparation_submits", "unsupported_calls"] {
            XCTAssertEqual(fields[key] as? Int, 0, key)
        }
        #endif
    }

    func testCompatibleHotendCanBeChosenWithoutSendingAPrint() {
        continueAfterFailure = false
        let app = XCUIApplication()
        addTeardownBlock { @MainActor in app.terminate() }
        app.launchEnvironment["STUDIO_UI_TEST_SESSION"] = UUID().uuidString
        app.launchEnvironment["STUDIO_DEVICE_STAGE"] = StudioDeviceLayoutChoice.value
        app.launchEnvironment["STUDIO_UI_TEST_PACKAGE_FIXTURE"] = "cube"
        app.launchEnvironment["STUDIO_UI_TEST_DEVICE_FIXTURE"] = "print-hotends"
        app.launchEnvironment["STUDIO_CONTROLLER_TEST_CONFIGURATION"] = "0"
        XCUIDevice.shared.orientation = .landscapeLeft
        app.launch()
        waitEnabled(app.buttons["slice.plate"])
        app.buttons["slice.plate"].tap()
        waitEnabled(app.buttons["print.plate"], timeout: 300)
        app.buttons["print.plate"].tap()
        let choice = app.buttons["print.sheet.hotend.1.choose"]
        XCTAssertTrue(choice.waitForExistence(timeout: 180))
        XCTAssertTrue(app.buttons["print.sheet.slot.1"].exists)
        XCTAssertTrue(app.descendants(matching: .any)["print.sheet.filament.nozzle.1"].firstMatch.exists)
        for _ in 0..<4 where !choice.isHittable { app.swipeUp() }
        waitEnabled(choice)
        choice.tap()
        let left = app.buttons["print.sheet.hotend.1.option.1"]
        let rack = app.buttons["print.sheet.hotend.1.option.16"]
        XCTAssertTrue(rack.waitForExistence(timeout: 10))
        XCTAssertFalse(left.isEnabled, "The left nozzle cannot replace a sliced right-nozzle route")
        XCTAssertTrue(rack.isEnabled)
        capture("hotends-compatible-choice")
        rack.tap()
        XCTAssertTrue(rack.waitForNonExistence(timeout: 5))
        XCTAssertEqual(choice.value as? String, "Rack hotend 1")
        app.buttons["print.sheet.slots.refresh"].tap()
        waitEnabled(choice)
        XCTAssertEqual(choice.value as? String, "Rack hotend 1", "Refreshing the same printer must keep the selected rack hotend")
        let reset = app.buttons["print.sheet.hotends.reset"]
        XCTAssertTrue(reset.exists)
        capture("hotends-local-choice-applied")
        for _ in 0..<3 where !reset.isHittable { app.swipeUp() }
        reset.tap()
        XCTAssertTrue(reset.waitForNonExistence(timeout: 5))
        XCTAssertEqual(choice.value as? String, "Right toolhead")
        capture("print-single-assignment-row")
        app.buttons["print.sheet.close"].tap()
    }

    func testFileOnlyUsesItsOwnConfirmationAndHistoryWithoutStartingPrint() throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("Upload-only fake transport requires the simulator")
        #else
        continueAfterFailure = false
        let app = XCUIApplication()
        addTeardownBlock { @MainActor in app.terminate() }
        app.launchEnvironment["STUDIO_UI_TEST_SESSION"] = UUID().uuidString
        app.launchEnvironment["STUDIO_DEVICE_STAGE"] = StudioDeviceLayoutChoice.value
        app.launchEnvironment["STUDIO_UI_TEST_PACKAGE_FIXTURE"] = "cube"
        app.launchEnvironment["STUDIO_UI_TEST_DEVICE_FIXTURE"] = "print-hotends"
        app.launchEnvironment["STUDIO_UI_TEST_FILE_TRANSFER"] = "1"
        app.launchEnvironment["STUDIO_CONTROLLER_TEST_CONFIGURATION"] = "0"
        XCUIDevice.shared.orientation = .landscapeLeft; app.launch()
        waitEnabled(app.buttons["slice.plate"]); app.buttons["slice.plate"].tap()
        waitEnabled(app.buttons["print.plate"], timeout: 300); app.buttons["print.plate"].tap()
        let send = app.buttons["print.sheet.sendFileOnly"]
        waitEnabled(send, timeout: 180); send.tap()
        let alert = app.alerts["Send file without printing?"]
        XCTAssertTrue(alert.waitForExistence(timeout: 5)); alert.buttons["Cancel"].tap()
        XCTAssertFalse(app.descendants(matching: .any)["print.fileTransfer.status"].exists)
        send.tap(); alert.buttons["Send file only"].tap()
        XCTAssertTrue(app.staticTexts["File saved"].waitForExistence(timeout: 20))
        XCTAssertTrue(app.staticTexts["Saved to printer storage. It has not been started."].exists)
        XCTAssertTrue(app.buttons["print.sheet.send"].exists, "The upload never becomes a print job")
        capture("file-only-completed")
        app.buttons["print.sheet.close"].tap(); app.buttons["print.plate"].tap()
        XCTAssertTrue(app.staticTexts["File saved"].waitForExistence(timeout: 20))
        #endif
    }

    private func waitEnabled(_ element: XCUIElement, timeout: TimeInterval = 120) {
        expectation(for: NSPredicate(format: "exists == true AND enabled == true AND hittable == true"), evaluatedWith: element)
        waitForExpectations(timeout: timeout)
    }
    private func capture(_ name: String) {
        let image = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        image.name = name; image.lifetime = .keepAlways; add(image)
        if ProcessInfo.processInfo.environment["STUDIO_QA_TOUR"] == "1" {
            try? (name + "\n").write(to: FileManager.default.temporaryDirectory.appendingPathComponent("qa-marker.txt"), atomically: true, encoding: .utf8)
            sleep(2)
        }
    }
    func testRealCubePackageOpensSystemFilesAndCancellationKeepsCurrentPreview() {
        let app = XCUIApplication()
        app.launchEnvironment["STUDIO_UI_TEST_SESSION"] = UUID().uuidString
        app.launchEnvironment["STUDIO_DEVICE_STAGE"] = StudioDeviceLayoutChoice.value
        app.launchEnvironment["STUDIO_UI_TEST_PACKAGE_FIXTURE"] = "cube"
        app.launchEnvironment["STUDIO_UI_TEST_SLOW_SLICE"] = "1"
        XCUIDevice.shared.orientation = .landscapeLeft
        app.launch()
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "identifier == %@ AND value CONTAINS %@", "document.actions", "UI test cube")).firstMatch.firstMatch.waitForExistence(timeout: 120), app.debugDescription)
        let documents = app.buttons["document.actions"]
        waitEnabled(documents)
        // Make one real UI edit so Undo has an authored change to invalidate.
        // Clone is on the selected-object bar (redesign spec 2.3.3).
        let duplicate = app.buttons["object.duplicate"]
        if !duplicate.waitForExistence(timeout: 5) {
            let row = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'project.object.'")).firstMatch
            waitEnabled(row)
            row.tap()
        }
        waitEnabled(duplicate)
        duplicate.tap()
        waitEnabled(app.buttons["document.undo"])
        let export = app.buttons["export.menu"]
        XCTAssertFalse(export.exists, "Export is offered after the active plate is sliced")
        waitEnabled(app.buttons["slice.plate"])
        app.buttons["slice.plate"].tap()
        waitEnabled(export, timeout: 300)
        XCTAssertTrue(app.buttons["workspace.preview"].isSelected)
        XCTAssertFalse(app.buttons["slice.plate"].exists, "Preview does not repeat the completed Slice action")
        XCTAssertEqual(app.buttons.matching(identifier: "export.menu").count, 1)
        let print = app.buttons["print.plate"]
        XCTAssertLessThanOrEqual(export.frame.maxX, print.frame.minX, "Export sits beside Print")
        XCTAssertLessThan(abs(export.frame.midY - print.frame.midY), 2)
        XCTAssertGreaterThanOrEqual(export.frame.height, 44)
        capture("00-sliced-plate-export-menu")
        func openPackageExport() {
            waitEnabled(export)
            export.tap()
            let slicedPlate = app.buttons["export.plate"]
            waitEnabled(slicedPlate)
            slicedPlate.tap()
        }
        openPackageExport()
        let cancel = app.buttons["Cancel"].firstMatch
        XCTAssertTrue(cancel.waitForExistence(timeout: 180), app.debugDescription)
        capture("01-real-cube-package-files-picker")
        app.typeKey("1", modifierFlags: .command)
        XCTAssertTrue(cancel.isHittable, "The Files picker owns keyboard input while it is presented")
        cancel.tap()
        XCTAssertTrue(cancel.waitForNonExistence(timeout: 20))
        waitEnabled(documents)
        XCTAssertTrue(app.descendants(matching: .any)["preview.layer"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["print.plate"].isEnabled)
        XCTAssertTrue(app.buttons["workspace.preview"].isSelected, "A workspace command must not act through Files")
        app.typeKey("1", modifierFlags: .command)
        expectation(for: NSPredicate(format: "selected == true"), evaluatedWith: app.buttons["workspace.prepare"])
        waitForExpectations(timeout: 5)
        app.typeKey("2", modifierFlags: .command)
        expectation(for: NSPredicate(format: "selected == true"), evaluatedWith: app.buttons["workspace.preview"])
        waitForExpectations(timeout: 5)
        capture("02-package-cancel-retained-preview")
        // A second presentation reuses the current verified slice but stages a
        // fresh local copy. The system destination copy is not claimed here.
        openPackageExport()
        XCTAssertTrue(cancel.waitForExistence(timeout: 30), app.debugDescription)
        cancel.tap(); XCTAssertTrue(cancel.waitForNonExistence(timeout: 20))
        waitEnabled(documents)
        // Undo's button lives in Prepare's top bar (keyboard delivery right
        // after the Files picker isn't reliable in XCTest, so no ⌘Z).
        app.buttons["workspace.prepare"].tap()
        waitEnabled(app.buttons["document.undo"])
        app.buttons["document.undo"].tap()
        waitEnabled(documents)
        XCTAssertFalse(export.exists, "A changed plate cannot offer the stale slice for export")
        // Opening Preview slices again (held 4 s by STUDIO_UI_TEST_SLOW_SLICE):
        // a kept old preview would show at once; an invalidated one can't.
        app.buttons["workspace.preview"].tap()
        XCTAssertTrue(app.descendants(matching: .any)["preview.layer"].waitForNonExistence(timeout: 3),
                      "A new undo revision invalidates the previous package and preview.")
    }

    func testX2DUSBSaveShowsArchivedPreviewAndPrinterFilamentChoiceOffline() {
        #if targetEnvironment(simulator)
        continueAfterFailure = false
        let app = XCUIApplication()
        addTeardownBlock { @MainActor in app.terminate() }
        app.launchEnvironment["STUDIO_UI_TEST_SESSION"] = UUID().uuidString
        app.launchEnvironment["STUDIO_UI_TEST_PACKAGE_FIXTURE"] = "cube"
        app.launchEnvironment["STUDIO_CONTROLLER_TEST_CONFIGURATION"] = "0"
        app.launchEnvironment["STUDIO_UI_TEST_DEVICE_FIXTURE"] = ""
        app.launchEnvironment["STUDIO_UI_TEST_KEYBOARD"] = "disconnected"
        app.launchEnvironment["STUDIO_DEVICE_STAGE"] = StudioDeviceLayoutChoice.value
        XCUIDevice.shared.orientation = .landscapeLeft
        app.launch()

        let printer = app.inspectorButton("profiles.printer.open")
        waitEnabled(printer)
        printer.tap()
        let x2d = app.buttons["Bambu Lab X2D"].firstMatch
        XCTAssertTrue(x2d.waitForExistence(timeout: 10))
        x2d.tap()
        let selection = app.descendants(matching: .any)["profiles.printer.current"].firstMatch
        let selected = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            selection.value as? String == "Bambu Lab X2D 0.4 nozzle"
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [selected], timeout: 30), .completed)
        let apply = app.buttons["profiles.apply"]
        waitEnabled(apply)
        apply.tap()
        XCTAssertTrue(apply.waitForNonExistence(timeout: 30))
        waitEnabled(printer)
        XCTAssertEqual(printer.value as? String, "Bambu Lab X2D")

        let grouping = app.buttons["grouping.summary"]
        waitEnabled(grouping)
        grouping.tap()
        let ams = app.descendants(matching: .any)["grouping.usbAMS"].firstMatch
        XCTAssertTrue(ams.waitForExistence(timeout: 10))
        ams.tap()
        let leftAMS = app.steppers["grouping.usbAMS.four.0"]
        XCTAssertTrue(leftAMS.waitForExistence(timeout: 10))
        leftAMS.buttons["grouping.usbAMS.four.0-Increment"].tap()
        let route = app.descendants(matching: .any)["grouping.usbAMS.route"].firstMatch
        XCTAssertTrue(route.waitForExistence(timeout: 10))
        let configureAMS = app.buttons["grouping.usbAMS.apply"]
        waitEnabled(configureAMS)
        configureAMS.tap()
        XCTAssertTrue(app.descendants(matching: .any)["grouping.usbAMS.status"].firstMatch.waitForExistence(timeout: 30))
        app.buttons["grouping.done"].tap()

        let slice = app.buttons["slice.plate"]
        waitEnabled(slice)
        slice.tap()
        let export = app.buttons["export.menu"]
        waitEnabled(export, timeout: 240)
        export.tap()
        let plate = app.buttons["export.plate"]
        waitEnabled(plate)
        plate.tap()
        XCTAssertTrue(app.images["export.x2d.preview"].waitForExistence(timeout: 90))
        let guide = app.staticTexts["export.x2d.filament"]
        XCTAssertTrue(guide.exists)
        XCTAssertTrue(guide.label.contains("Check the filament source for each nozzle"))
        XCTAssertTrue(guide.label.contains("match the AMS slots"))
        XCTAssertEqual(app.staticTexts["export.x2d.hotends"].label, "Sliced for the left (main) hotend")
        let save = app.buttons["export.local.save"]
        waitEnabled(save)
        save.tap()
        XCTAssertTrue(save.waitForNonExistence(timeout: 30))
        XCTAssertTrue(app.buttons["workspace.preview"].isSelected)

        // Repeat through the direct Preview shortcut. Cancelling must keep
        // the slice and the offline AMS choice, with no pairing involved.
        let usb = app.buttons["preview.results.saveUSB"]
        waitEnabled(usb)
        XCTAssertGreaterThanOrEqual(usb.frame.height, 44)
        usb.tap()
        XCTAssertTrue(app.images["export.x2d.preview"].waitForExistence(timeout: 90))
        XCTAssertTrue(app.staticTexts["export.x2d.ams"].exists)
        XCTAssertEqual(app.staticTexts["export.x2d.hotends"].label, "Sliced for the left (main) hotend")
        XCTAssertTrue(app.buttons["export.otherLocation"].isHittable)
        XCTAssertFalse(app.buttons["setup.close"].exists)
        capture("offline-usb-direct-save")
        app.buttons["export.local.cancel"].tap()
        XCTAssertTrue(save.waitForNonExistence(timeout: 30))
        XCTAssertTrue(app.buttons["workspace.preview"].isSelected)
        #endif
    }
}
