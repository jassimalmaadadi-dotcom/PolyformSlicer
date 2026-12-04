import XCTest

/// Acceptance test using the real system Files provider and production package
/// export. No fabricated packages or networking; the fixture imports a real cube.
@MainActor final class StudioPackageFilesSaveUITests: XCTestCase {
    private enum Destination {
        case appExports, independent

        var folders: [String] {
            switch self {
            case .appExports: ["Polyform Slicer", "Exports"]
            case .independent:
                [ProcessInfo.processInfo.environment["STUDIO_FILES_TEST_FOLDER"] ?? "Studio QA Files"]
            }
        }

        var label: String {
            switch self {
            case .appExports: "On My iPad › Polyform Slicer › Exports"
            case .independent: folders[0]
            }
        }
    }

    func testProjectCopyRoundTripsThroughDefaultFilesLocationIntoFreshSession() throws {
        try verifyProjectCopy(destination: .appExports)
    }

    func testProjectCopyRoundTripsThroughLocalFilesIntoFreshSession() throws {
        try verifyProjectCopy(destination: .independent)
    }

    /// Open in a fresh session that cannot recover the first session's project.
    private func verifyProjectCopy(destination: Destination) throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("Local Files round-trip qualification is simulator only.")
        #else
        continueAfterFailure = false
        // This test launches Studio twice and performs real Files interactions.
        executionTimeAllowance = 360
        let started = Date()
        let deadline = started.addingTimeInterval(360)
        let saveSession = UUID().uuidString
        let openSession = UUID().uuidString
        let basename = "StudioProjectRoundTrip-" + saveSession
        let filename = basename + ".3mf"
        let folders = destination.folders
        let folderName = try XCTUnwrap(folders.last)
        let files = XCUIApplication(bundleIdentifier: "com.apple.DocumentsApp")
        let app = XCUIApplication()
        addTeardownBlock { @MainActor in app.terminate(); files.terminate() }

        func require(_ condition: Bool, _ message: String) throws {
            guard condition else {
                let failureImage = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
                failureImage.name = "project-files-failure"; failureImage.lifetime = .keepAlways; add(failureImage)
                let active = app.state == .runningForeground ? app : files
                let tree = XCTAttachment(string: active.debugDescription)
                tree.name = "project-files-failure-accessibility"; tree.lifetime = .keepAlways; add(tree)
                XCTFail(message)
                throw NSError(domain: "StudioProjectFilesRoundTrip", code: 1,
                              userInfo: [NSLocalizedDescriptionKey: message])
            }
        }
        func wait(_ predicate: NSPredicate, on element: XCUIElement,
                  timeout: TimeInterval = 10, _ message: String) throws {
            let remaining = min(timeout, deadline.timeIntervalSinceNow)
            try require(remaining > 0, "The local Files round trip exceeded its 360-second interaction budget.")
            let result = XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: predicate, object: element)], timeout: remaining)
            try require(result == .completed, message)
        }
        func exists(_ element: XCUIElement, timeout: TimeInterval = 10, _ message: String) throws {
            try wait(NSPredicate(format: "exists == true"), on: element, timeout: timeout, message)
        }
        func tap(_ element: XCUIElement, timeout: TimeInterval = 10, _ message: String) throws {
            try wait(NSPredicate(format: "exists == true AND enabled == true AND hittable == true"), on: element, timeout: timeout, message)
            element.tap()
        }
        func gone(_ element: XCUIElement, timeout: TimeInterval = 10, _ message: String) throws {
            try wait(NSPredicate(format: "exists == false"), on: element, timeout: timeout, message)
        }
        func capture(_ name: String) {
            let item = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            item.name = "project-files-" + name; item.lifetime = .keepAlways; add(item)
        }
        func location(_ name: String, in surface: XCUIApplication) throws {
            // Only exact local-root/folder names are eligible. No search,
            // alternate provider, sidebar fallback, or cloud location.
            let button = surface.buttons[name].firstMatch
            let cell = surface.cells.matching(NSPredicate(format:
                "label == %@ OR label BEGINSWITH %@ OR label BEGINSWITH %@", name, name + ",", name + "\n")).firstMatch
            let text = surface.staticTexts[name].firstMatch
            func usable(_ element: XCUIElement) -> Bool { element.exists && element.isHittable }
            if name == "On My iPad", !usable(button) && !usable(cell) && !usable(text) {
                let browse = surface.buttons["Browse"].firstMatch
                if browse.exists && browse.isHittable { try tap(browse, "Browse must expose the explicit local root") }
            }
            if name != "On My iPad" {
                // Earlier runs leave their folders behind, so a new one can sit
                // below the fold: scroll the folder browser (never search).
                let browser = surface.collectionViews.allElementsBoundByIndex
                    .max { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }
                for _ in 0..<12 where !(usable(button) || usable(cell) || usable(text)) {
                    guard let browser, browser.exists else { break }
                    browser.swipeUp(velocity: .slow)
                }
            }
            try wait(NSPredicate { _, _ in
                usable(button) || usable(cell) || usable(text)
            }, on: surface, "Missing explicit local Files location: " + name)
            if usable(button) { button.tap() }
            else if usable(cell) { cell.tap() }
            else { text.tap() }
        }
        func configure(_ session: String) {
            app.launchEnvironment["STUDIO_UI_TEST_SESSION"] = session
            app.launchEnvironment["STUDIO_DEVICE_STAGE"] = StudioDeviceLayoutChoice.value
            app.launchEnvironment["STUDIO_UI_TEST_KEYBOARD"] = "disconnected"
            app.launchEnvironment["STUDIO_CONTROLLER_TEST_CONFIGURATION"] = "0"
            app.launchEnvironment["STUDIO_CONTROLLER_PACKAGE_TEST_METADATA"] = "0"
            app.launchEnvironment["STUDIO_UI_TEST_DEVICE_FIXTURE"] = ""
            app.launchEnvironment["STUDIO_UI_TEST_CONTROLLER_PRESENTATION_FIXTURE"] = ""
            app.launchEnvironment["STUDIO_UI_TEST_PACKAGE_FIXTURE"] = ""
        }
        func geometrySummary() throws -> String {
            try exists(app.descendants(matching: .any).matching(NSPredicate(format: "label == %@ AND value BEGINSWITH %@", "3D build plate", "1 object")).firstMatch, "The real bundled model retains one object")
            // Process › Objects lists each model with its name and size
            // (the separate Project navigator is gone since the redesign).
            try tap(app.buttons["inspector.tab.objects"], "Show the project's object list")
            let rows = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "project.object."))
            try exists(rows.firstMatch, "The native model row must show its name and three dimensions")
            try require(rows.count == 1, "Exactly one native model row must be readable")
            let size = rows.firstMatch.value as? String ?? ""
            try require(size.components(separatedBy: " by ").count == 3, "The model row must expose all three dimensions")
            let label = rows.firstMatch.label + " · " + size
            capture("model-" + (app.launchEnvironment["STUDIO_UI_TEST_SESSION"] == saveSession ? "before" : "after"))
            try tap(app.buttons["inspector.tab.process"], "Return to the global settings")
            return label
        }
        func exactProfiles() throws -> [String] {
            // The sidebar names the project's printer and each filament preset.
            var identities: [String] = []
            for id in ["profiles.printer.open", "profiles.filament.open", "profiles.filament.open.2"] {
                let field = app.inspectorButton(id)   // each preset is on its own inspector tab
                try exists(field, "The project's preset must be shown: " + id)
                let value = (field.value as? String ?? "").replacingOccurrences(of: ", changed from preset", with: "")
                try require(!value.isEmpty, "Preset identity cannot be empty: " + id)
                identities.append(value)
            }
            app.showInspector(.filaments)
            try require(!app.buttons["profiles.filament.open.3"].exists, "The sample must retain exactly two project filament slots")
            return identities
        }
        func layerHeightField() throws -> XCUIElement {
            let process = app.buttons["inspector.tab.process"]
            try exists(process, "The Process inspector tab must be available")
            for attempt in 0..<3 where !process.isSelected {
                if attempt == 0 {
                    try tap(process, "Open the Process inspector")
                } else {
                    process.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.62)).tap()
                }
                let selected = XCTNSPredicateExpectation(predicate: NSPredicate(format: "selected == true"), object: process)
                if XCTWaiter.wait(for: [selected], timeout: 3) == .completed { break }
            }
            try require(process.isSelected, "The Process inspector must actually be selected")
            let quality = app.buttons["settings.page.process.quality"]
            try exists(quality, "The Process inspector must offer the Quality page")
            if !quality.isSelected {
                let pages = app.scrollViews["settings.pages"]
                if !quality.isHittable && pages.exists { pages.swipeRight() }
                try tap(quality, "Show the Quality settings")
            }
            let field = app.textFields["settings.layer_height"]
            let sidebar = app.scrollViews["sidebar"]
            for _ in 0..<4 {
                if field.exists && field.frame.height > 1 && sidebar.frame.contains(field.frame) { break }
                if !sidebar.exists { break }
                sidebar.swipeDown()
            }
            try wait(NSPredicate(format: "exists == true AND enabled == true AND hittable == true"),
                     on: field, "Layer height must be readable on the Quality page")
            return field
        }

        XCUIDevice.shared.orientation = .landscapeLeft
        if destination == .independent {
            // Verify the independent test folder through Files first.
            files.launch()
            if files.buttons["Continue"].exists { try tap(files.buttons["Continue"], "Finish Files onboarding") }
            try location("On My iPad", in: files)
            let folder = files.cells.matching(NSPredicate(format:
                "label == %@ OR label BEGINSWITH %@ OR label BEGINSWITH %@", folderName, folderName + ",", folderName + "\n")).firstMatch
            try exists(folder, "The independent folder must exist before Studio launches")
            capture("01-local-folder-created")
            files.terminate()
        }

        configure(saveSession)
        app.launch()
        try tap(app.buttons["document.actions"], timeout: 45, "Studio must initialize its isolated project")
        try tap(app.buttons["Open sample project"], "Open the real bundled model")
        try wait(NSPredicate(format: "exists == true AND enabled == true"), on: app.buttons["slice.plate"], timeout: 30,
                 "The sample model must finish opening")
        try exists(app.buttons.matching(NSPredicate(format: "identifier == %@ AND value CONTAINS %@", "document.actions", "painted-two-material-bridge")).firstMatch, "The bundled project title must be shown")
        let originalGeometry = try geometrySummary()
        let originalProfiles = try exactProfiles()
        // The sidebar's inline Layer height row applies by itself (redesign 2.2.5).
        let height = try layerHeightField()
        let oldHeight = try XCTUnwrap(Double(try XCTUnwrap(height.value as? String)))
        let changedHeight = oldHeight == 0.18 ? "0.16" : "0.18"
        let marked = app.buttons["settings.presetReset.layer_height"]
        let markedBefore = marked.exists
        try tap(height, "Focus the actual layer-height field")
        for character in changedHeight {
            try tap(app.buttons["numeric.key." + (character == "." ? "decimal" : String(character))],
                    "Enter the changed layer height through the native touch pad")
        }
        try require(height.value as? String == changedHeight, "The visible setting must change before it applies")
        try tap(app.buttons["numeric.done"], "Finish the numeric edit")
        if markedBefore {
            // Already different from the preset: give the short apply wait time.
            _ = XCTWaiter.wait(for: [XCTestExpectation(description: "The sidebar applies the edit by itself")], timeout: 2.5)
        } else {
            try wait(NSPredicate(format: "exists == true"), on: marked, timeout: 20,
                     "The edit applies by itself and is marked as changed from the preset")
        }
        try wait(NSPredicate(format: "exists == true AND enabled == true"), on: app.buttons["slice.plate"], timeout: 20,
                 "The project setting must finish saving")
        try tap(app.buttons["document.actions"], "Open the document save command")
        try tap(app.buttons["Save project copy…"], "Save an actual project 3MF, including model and settings")
        let cancel = app.buttons["Cancel"].firstMatch
        try exists(cancel, timeout: 20, "The real project copy picker must appear")
        try tap(cancel, "Cancel the first copy without changing the project")
        try gone(cancel, "The cancelled copy picker must close")
        try exists(app.buttons.matching(NSPredicate(format: "identifier == %@ AND value CONTAINS %@", "document.actions", "painted-two-material-bridge")).firstMatch, "Cancel preserves the current project")
        try require(app.buttons["slice.plate"].isEnabled, "Cancelled export leaves the model usable")
        try tap(app.buttons["document.actions"], "Reopen the document commands after cancellation")
        try tap(app.buttons["Save project copy…"], "Create a fresh independent export session")
        try exists(cancel, timeout: 20, "The second native copy picker must appear")
        if destination == .independent {
            try tap(app.buttons["export.otherLocation"], "Choose a separate Files provider folder")
            try location("On My iPad", in: app)
            let breadcrumb = app.buttons[folderName + ", Actions Menu"]
            if !breadcrumb.exists { try location(folderName, in: app) }
            try exists(breadcrumb, "The independent local folder must be open")
            try tap(app.buttons["Open"].firstMatch, "Grant access to the selected folder")
        } else {
            try tap(app.buttons["export.otherLocation"], "Open the external folder browser before saving locally")
            let grant = app.buttons["Open"].firstMatch
            try exists(grant, "The actual system folder browser must appear")
            let pickerBars = app.navigationBars.matching(NSPredicate(format: "identifier == %@ OR identifier == %@",
                "DOCSidebarView", "FullDocumentManagerViewControllerNavigationBar"))
            try tap(pickerBars.buttons["Cancel"].firstMatch, "Cancel the system folder browser")
            try gone(grant, "Cancel must return to the save sheet")
        }
        let selected = app.staticTexts["export.destination"]
        try wait(NSPredicate(format: "label == %@", destination.label), on: selected, timeout: 10, "The selected destination must match")
        let save = app.buttons["export.local.save"], filenameField = app.textFields["export.filename"]
        try require(save.label == (destination == .appExports ? "Save on this iPad" : "Save"), "The one-tap save action must match the destination")
        try exists(filenameField, "The project copy has an editable name")
        let saveAs = filename
        try tap(filenameField, "Name the unique project copy")
        filenameField.typeKey("a", modifierFlags: .command); filenameField.typeText(saveAs)
        try wait(NSPredicate(format: "value == %@", saveAs), on: filenameField, timeout: 5,
                 "The complete unique name must be visible before Save")
        capture("02-project-save-local-destination")
        try tap(save, "Perform exactly one local project Save")
        try require(!app.alerts.buttons["Replace"].exists, "A UUID project copy must never overwrite a file")
        try gone(cancel, timeout: 20, "The actual system Save must finish")
        try exists(app.staticTexts["Exported to Files"], "Production project export must report completion")
        capture("03-project-save-completed")

        app.terminate()
        try require(saveSession != openSession, "Open must use a fresh root, not automatic recovery")
        configure(openSession)
        app.launch()
        try wait(NSPredicate(format: "exists == true AND enabled == true"), on: app.buttons["document.actions"], timeout: 45,
                 "The independent import session must initialize")
        try exists(app.buttons.matching(NSPredicate(format: "identifier == %@ AND value CONTAINS %@", "document.actions", "Untitled project")).firstMatch, "The second session must begin empty")
        try require(!app.buttons["slice.plate"].isEnabled, "No recovered model may exist in the new session")
        try tap(app.buttons["document.actions"], "Open the actual document importer")
        // Menu items don't carry custom identifiers on current iPadOS.
        try tap(app.buttons.matching(NSPredicate(format: "identifier == %@ OR label == %@", "document.open", "Open project…")).firstMatch,
                "Choose Open project, not Import model")
        try exists(cancel, "The system Open project picker must appear")
        try location("On My iPad", in: app)
        for folder in folders {
            let breadcrumb = app.buttons[folder + ", Actions Menu"]
            if !breadcrumb.exists { try location(folder, in: app) }
            try exists(breadcrumb, "Open must read the exact local folder saved above")
        }
        let projectCells = app.cells.matching(NSPredicate(format:
            "label == %@ OR label BEGINSWITH %@ OR label BEGINSWITH %@ OR label == %@ OR label BEGINSWITH %@ OR label BEGINSWITH %@",
            filename, filename + ",", filename + "\n", basename, basename + ",", basename + "\n"))
        try exists(projectCells.firstMatch, "The exported project must exist as a real provider file")
        try require(projectCells.count == 1, "Only the exact unique saved project is eligible")
        capture("04-real-project-file-in-open-picker")
        try tap(projectCells.firstMatch, "Select the saved 3MF in the actual system picker")
        // Providers may open directly or expose their normal final Open action.
        // Never invoke a Studio command or a different file as a fallback.
        let open = app.buttons["Open"].firstMatch
        try wait(NSPredicate { _, _ in !cancel.exists || (open.exists && open.isEnabled && open.isHittable) }, on: app,
                 "The provider must open the selected file or enable its Open action")
        if cancel.exists { try tap(open, "Confirm the one selected project in the system picker") }
        try gone(cancel, timeout: 20, "The real project importer must finish")
        try exists(app.buttons.matching(NSPredicate(format: "identifier == %@ AND value CONTAINS %@", "document.actions", basename)).firstMatch,
                   timeout: 30, "The project title must come from the unique provider filename")
        try wait(NSPredicate(format: "exists == true AND enabled == true"), on: app.buttons["slice.plate"], timeout: 20,
                 "The opened project must contain a usable native model")
        try exists(app.buttons.matching(NSPredicate(format: "identifier == %@ AND value CONTAINS %@", "document.actions", "Saved on this iPad")).firstMatch, "Imported project recovery must finish in the fresh root")
        let reopenedGeometry = try geometrySummary()
        let reopenedProfiles = try exactProfiles()
        XCTAssertEqual(reopenedGeometry, originalGeometry, "Provider round trip preserves the native model name and dimensions")
        XCTAssertEqual(reopenedProfiles, originalProfiles, "Provider round trip preserves the exact printer and both ordered filament IDs")
        let reopenedHeight = try layerHeightField()
        XCTAssertEqual(reopenedHeight.value as? String, changedHeight, "The provider file retains the committed edit, not the sample default")
        try require(!app.otherElements["settings.fix-status"].exists && !app.staticTexts["settings.fix-status"].exists,
                    "Reading the reopened project must not create a settings draft")
        capture("05-reopened-project-committed-setting")
        let elapsed = Date().timeIntervalSince(started)
        XCTAssertLessThanOrEqual(elapsed, 360, "This bounded project round trip performs no slice or network work")
        let receipt: [String: Any] = ["save_session": saveSession, "open_session": openSession,
            "provider": "On My iPad", "folder": folderName, "filename": filename,
            "provider_relative_path": (folders + [filename]).joined(separator: "/"), "save_as_text": saveAs,
            "geometry_label_before": originalGeometry, "geometry_label_after": reopenedGeometry,
            "exact_profiles_before": originalProfiles, "exact_profiles_after": reopenedProfiles,
            "committed_layer_height": changedHeight, "elapsed_seconds": elapsed]
        let data = try JSONSerialization.data(withJSONObject: receipt, options: [.prettyPrinted, .sortedKeys])
        let item = XCTAttachment(data: data, uniformTypeIdentifier: "public.json")
        item.name = "project-files-round-trip-receipt"; item.lifetime = .keepAlways; add(item)
        #endif
    }

    private func waitEnabled(_ element: XCUIElement, timeout: TimeInterval = 120) {
        expectation(for: NSPredicate(format: "exists == true AND enabled == true AND hittable == true"), evaluatedWith: element)
        waitForExpectations(timeout: timeout)
    }

    private func screenshot(_ name: String) {
        let item = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        item.name = name; item.lifetime = .keepAlways; add(item)
    }

    private func metadata(session: String, destination: Destination, filename: String, saveAs: String, phase: String) throws {
        let folders = destination.folders
        let test = destination == .appExports ? "testRealCubePackageSavesToDefaultFilesLocationAndRetainsPreview"
            : "testRealCubePackageSavesToIndependentLocalFolderAndRetainsPreview"
        let value: [String: Any] = [
            "schema_version": 2, "test": "StudioPackageFilesSaveUITests/" + test,
            "session": session, "filename": filename, "save_as_text": saveAs,
            "phase": phase, "destination": ["On My iPad"] + folders,
            "folder_name": folders.last ?? "",
            "provider_relative_path": (folders + [filename]).joined(separator: "/"),
            "expected_status": "Sliced 3MF exported to Files",
            "timestamp_utc": ISO8601DateFormatter().string(from: Date())
        ]
        let data = try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
        let item = XCTAttachment(string: String(decoding: data, as: UTF8.self))
        item.name = "files-export-\(phase).json"; item.lifetime = .keepAlways; add(item)
    }

    /// Exact names seen in the saved system-picker screenshot. This never
    /// chooses iCloud or another provider if On My iPad is unavailable.
    private func tapLocation(_ name: String, in app: XCUIApplication) {
        let button = app.buttons[name].firstMatch
        if button.exists && button.isHittable { button.tap(); return }
        let cell = app.cells.matching(NSPredicate(format:
            "label == %@ OR label BEGINSWITH %@ OR label BEGINSWITH %@", name, name + ",", name + "\n")).firstMatch
        if cell.waitForExistence(timeout: 2) && cell.isHittable { cell.tap(); return }
        if button.exists && button.isHittable { button.tap(); return }
        let text = app.staticTexts[name].firstMatch
        XCTAssertTrue(text.waitForExistence(timeout: 10), "Missing Files location: \(name)\n" + app.debugDescription)
        waitEnabled(text, timeout: 10); text.tap()
    }

    /// Files re-sorts and virtualizes its grid after an inline rename. Locate
    /// the exact fresh destination, without substituting a different provider
    /// or a pre-existing folder when it has scrolled out of the visible page.
    private func openLocalFolder(_ name: String, in app: XCUIApplication) {
        let grid = app.collectionViews["File View"]
        XCTAssertTrue(grid.waitForExistence(timeout: 10), app.debugDescription)
        let matches = grid.cells.matching(NSPredicate(format:
            "identifier == %@ OR label == %@ OR label BEGINSWITH %@ OR label BEGINSWITH %@",
            name + ", Folder", name, name + ",", name + "\n"))
        func openVisible() -> Bool {
            guard matches.count == 1 else { return false }
            let frame = matches.element.frame
            let gridFrame = grid.frame
            // Standalone Files reports the entire window as its grid frame,
            // including content underneath the navigation toolbar. A folder
            // can be "hittable" there while its icon is covered by Select.
            let toolbar = app.navigationBars["FullDocumentManagerViewControllerNavigationBar"]
            let breadcrumb = app.buttons["On My iPad, Actions Menu"]
            let navigationBottom = toolbar.exists ? toolbar.frame.maxY
                : breadcrumb.exists ? breadcrumb.frame.maxY : gridFrame.minY
            let top = max(gridFrame.minY, navigationBottom) + 8
            let visibleFrame = CGRect(x: gridFrame.minX, y: top, width: gridFrame.width,
                                      height: max(0, gridFrame.maxY - 8 - top))
            // A virtualized cell can exist with no activation point; querying
            // isHittable there raises an XCTest error instead of returning false.
            guard frame.width > 1, frame.height > 1, visibleFrame.contains(frame) else { return false }
            guard matches.element.isHittable else { return false }
            // In Files' Icon Mode the cell centre can land on its filename
            // and reopen Rename. The upper quarter is inside the folder icon.
            matches.element.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.25)).tap()
            XCTAssertTrue(app.buttons[name + ", Actions Menu"].waitForExistence(timeout: 10),
                          "The destination breadcrumb must confirm the exact local folder\n" + app.debugDescription)
            return true
        }
        if openVisible() { return }
        // Slow overlapping drags cover the grid without momentum skipping a
        // row. Stop immediately on a match; another visibility check or swipe
        // can lose the target while Files is still settling its layout.
        for direction in [CGFloat(1), CGFloat(-1)] {
            for _ in 0..<30 {
                let frame = grid.frame
                guard frame.width > 160, frame.height > 280 else {
                    XCTFail("Files grid must provide a safe scrolling viewport\n" + app.debugDescription)
                    return
                }
                let origin = grid.coordinate(withNormalizedOffset: .zero)
                let start = origin.withOffset(CGVector(dx: frame.width - 80, dy: frame.height / 2 - 70 * direction))
                let end = origin.withOffset(CGVector(dx: frame.width - 80, dy: frame.height / 2 + 70 * direction))
                start.press(forDuration: 0.05, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.2)
                if openVisible() { return }
            }
        }
        XCTFail("The exact named destination must be reachable in Files\n" + app.debugDescription)
    }

    func testRealCubePackageSavesToDefaultFilesLocationAndRetainsPreview() throws {
        try verifyPackageSave(destination: .appExports)
    }

    func testRealCubePackageSavesToIndependentLocalFolderAndRetainsPreview() throws {
        try verifyPackageSave(destination: .independent)
    }

    private func verifyPackageSave(destination: Destination) throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("Local Files export qualification is simulator only.")
        #endif
        continueAfterFailure = false
        let session = UUID().uuidString
        let filename = "StudioFilesExport-\(session).gcode.3mf"
        let folderName = try XCTUnwrap(destination.folders.last)
        // The random filename identifies this export on a reused simulator.
        XCUIDevice.shared.orientation = .landscapeLeft
        if destination == .independent {
            let files = XCUIApplication(bundleIdentifier: "com.apple.DocumentsApp")
            files.launch()
            if files.buttons["Continue"].exists { files.buttons["Continue"].tap() }
            tapLocation("On My iPad", in: files)
            openLocalFolder(folderName, in: files)
            screenshot("00-files-independent-folder")
            files.terminate()
        }
        let app = XCUIApplication()
        app.launchEnvironment["STUDIO_UI_TEST_SESSION"] = session
        app.launchEnvironment["STUDIO_DEVICE_STAGE"] = StudioDeviceLayoutChoice.value
        app.launchEnvironment["STUDIO_UI_TEST_PACKAGE_FIXTURE"] = "cube"
        app.launchEnvironment["STUDIO_CONTROLLER_TEST_CONFIGURATION"] = "0"
        XCUIDevice.shared.orientation = .landscapeLeft
        app.launch()
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "identifier == %@ AND value CONTAINS %@", "document.actions", "UI test cube")).firstMatch.firstMatch.waitForExistence(timeout: 120), app.debugDescription)

        let documents = app.buttons["document.actions"]
        waitEnabled(documents)
        // Prove synthetic scene-command delivery before the Files operation.
        // Prime with an idempotent Prepare command, then require visible changes.
        app.typeKey("1", modifierFlags: .command)
        app.typeKey("3", modifierFlags: .command)
        let beforeFilesDevice = XCTNSPredicateExpectation(predicate: NSPredicate(format: "selected == true"), object: app.buttons["workspace.device"])
        XCTAssertEqual(XCTWaiter.wait(for: [beforeFilesDevice], timeout: 5), .completed,
                       "Keyboard delivery must be qualified before diagnosing Files return")
        app.typeKey("1", modifierFlags: .command)
        let beforeFilesPrepare = XCTNSPredicateExpectation(predicate: NSPredicate(format: "selected == true"), object: app.buttons["workspace.prepare"])
        XCTAssertEqual(XCTWaiter.wait(for: [beforeFilesPrepare], timeout: 5), .completed)
        let keyProof = XCTAttachment(string: "Before Files: Cmd3 visibly selected Device; Cmd1 returned to Prepare. Post-Files Cmd1 remains a separate one-key assertion.")
        keyProof.name = "files-keyboard-delivery-before-provider"; keyProof.lifetime = .keepAlways; add(keyProof)
        func verifyGcodeExportRemainsAvailable() {
            waitEnabled(documents); documents.tap()
            // In the Project menu's Export submenu; menu items match by title.
            let gcode = app.buttons.matching(NSPredicate(format: "identifier == %@ OR label == %@",
                                                         "document.export-gcode", "Export G-code…")).firstMatch
            if !gcode.waitForExistence(timeout: 3) { app.studioDocumentExportSubmenu.tap() }
            XCTAssertTrue(gcode.waitForExistence(timeout: 5))
            XCTAssertTrue(gcode.isEnabled, "The current sliced result retains its existing export action")
            // The already-selected Preview tab is outside the menu and keeps
            // the current workspace/layer. A raw title coordinate can overlap
            // the native menu's Open project row; never use that as dismissal.
            app.buttons["workspace.preview"].tap()
            XCTAssertTrue(gcode.waitForNonExistence(timeout: 5))
            XCTAssertFalse(app.buttons["Cancel"].exists, "Dismissing the menu must not open a new Files picker")
        }
        waitEnabled(documents); documents.tap()
        // Menu items don't carry custom identifiers on current iPadOS.
        let export = app.buttons.matching(NSPredicate(format: "identifier == %@ OR label == %@",
                                                       "document.export-sliced-3mf", "Export plate sliced file…")).firstMatch
        // It sits in the Project menu's Export submenu.
        if !export.waitForExistence(timeout: 3) { app.studioDocumentExportSubmenu.tap() }
        waitEnabled(export); export.tap()
        let cancel = app.buttons["Cancel"].firstMatch
        XCTAssertTrue(cancel.waitForExistence(timeout: 180), app.debugDescription)

        if destination == .independent {
            let chooseFolder = app.buttons["export.otherLocation"]
            waitEnabled(chooseFolder); chooseFolder.tap()
            tapLocation("On My iPad", in: app)
            let breadcrumb = app.buttons[folderName + ", Actions Menu"]
            if !breadcrumb.exists { openLocalFolder(folderName, in: app) }
            XCTAssertTrue(breadcrumb.waitForExistence(timeout: 10), app.debugDescription)
            let grant = app.buttons["Open"].firstMatch
            waitEnabled(grant); grant.tap()
        }
        let chosen = app.staticTexts["export.destination"]
        let selected = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == %@", destination.label), object: chosen)
        XCTAssertEqual(XCTWaiter.wait(for: [selected], timeout: 10), .completed, "The selected destination must match")
        let save = app.buttons["export.local.save"]
        XCTAssertEqual(save.label, destination == .appExports ? "Save on this iPad" : "Save")
        screenshot("00-files-local-destination-before-renaming")
        let field = app.textFields["export.filename"]
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        let saveAs = filename
        field.tap()
        field.typeKey("a", modifierFlags: .command)
        field.typeText(saveAs)
        XCTAssertEqual(field.value as? String, saveAs, "The unique filename must be visible before Save")
        try metadata(session: session, destination: destination, filename: filename, saveAs: saveAs, phase: "intent")
        screenshot("01-files-save-unique-name-and-local-destination")

        // Exactly one native Save action. A unique destination must not overwrite a file.
        waitEnabled(save, timeout: 15); save.tap()
        XCTAssertTrue(cancel.waitForNonExistence(timeout: 30), app.debugDescription)
        XCTAssertFalse(app.alerts.buttons["Replace"].exists, "UUID destination must not overwrite an existing file")
        let status = app.staticTexts["Sliced 3MF exported to Files"].firstMatch
        XCTAssertTrue(status.waitForExistence(timeout: 20), app.debugDescription)
        waitEnabled(documents)
        let layer = app.descendants(matching: .any)["preview.layer"]
        XCTAssertTrue(layer.waitForExistence(timeout: 10))
        let layerValue = layer.value as? String
        verifyGcodeExportRemainsAvailable()
        XCTAssertTrue(app.buttons["workspace.preview"].isSelected)
        screenshot("02-files-save-production-success-and-retained-preview")

        // Real scene commands must regain focus when the remote picker leaves.
        app.typeKey("1", modifierFlags: .command)
        expectation(for: NSPredicate(format: "selected == true"), evaluatedWith: app.buttons["workspace.prepare"])
        waitForExpectations(timeout: 10)
        app.typeKey("2", modifierFlags: .command)
        expectation(for: NSPredicate(format: "selected == true"), evaluatedWith: app.buttons["workspace.preview"])
        waitForExpectations(timeout: 10)
        XCTAssertTrue(layer.exists)
        XCTAssertEqual(layer.value as? String, layerValue, "Files export must retain the current layer")
        verifyGcodeExportRemainsAvailable()
        screenshot("03-files-save-keyboard-returned-to-preview")
        try metadata(session: session, destination: destination, filename: filename, saveAs: saveAs, phase: "saved")
    }
}
