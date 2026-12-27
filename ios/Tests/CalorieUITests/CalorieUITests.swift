import XCTest

@MainActor
final class CalorieUITests: XCTestCase {
    override func setUpWithError() throws { continueAfterFailure = false }

    func testDeviceUsageRequiresExplicitReviewAndDoesNotShareDemoData() {
        let app = XCUIApplication()
        app.launchArguments = ["--fresh-demo", "--you-demo", "-calorie-illustrated-onboarding-seen-v1", "YES"]
        app.launch()
        let toggle = app.buttons["Device usage"]
        for _ in 0..<6 where !toggle.isHittable { app.swipeUp() }
        XCTAssertTrue(toggle.isHittable)
        let empty = app.staticTexts["No usage counts are available for the last 30 days on this device."]
        XCTAssertFalse(empty.exists)
        toggle.tap()
        XCTAssertTrue(empty.waitForExistence(timeout: 3))
        XCTAssertFalse(app.buttons["share counts only"].exists)
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "You settings without device counts"
        shot.lifetime = .keepAlways
        add(shot)
        toggle.tap()
        XCTAssertFalse(empty.exists)
    }

    func testScreenReviewRequiresExplicitShare() {
        let app = XCUIApplication()
        app.launchArguments = ["--hosted-journal-demo", "--screen-review-demo", "-calorie-illustrated-onboarding-seen-v1", "YES"]
        app.launch()
        XCTAssertTrue(app.buttons["Preview"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["Share once"].exists)
        for step in ["Request", "Preview"] {
            let shot = XCTAttachment(screenshot: app.screenshot())
            shot.name = step
            shot.lifetime = .keepAlways
            add(shot)
            app.buttons[step == "Request" ? "Preview" : "Retake"].tap()
            XCTAssertTrue(app.buttons[step == "Request" ? "Share once" : "Preview"].waitForExistence(timeout: 5))
        }
        XCTAssertFalse(app.buttons["Share once"].exists)
        app.buttons["Move screen request"].tap()
        app.buttons["Preview"].tap()
        app.buttons["Share once"].tap()
        // The isolated demo has no hosted transport.
        XCTAssertTrue(app.buttons["Close"].waitForExistence(timeout: 4))
        app.buttons["Close"].tap()
        XCTAssertTrue(app.buttons["Share once"].waitForNonExistence(timeout: 4))
    }

    func testWorkoutSetSurvivesSwitchingBackToFood() {
        let app = XCUIApplication()
        app.launchArguments = ["--fresh-demo", "--live-demo", "-calorie-illustrated-onboarding-seen-v1", "YES"]
        app.launch()
        let log = app.buttons.ci("Complete set 2 of Bench press")
        XCTAssertTrue(log.waitForExistence(timeout: 6))
        log.tap()
        let undo = app.buttons.ci("Undo set 2 of Bench press")
        XCTAssertTrue(undo.waitForExistence(timeout: 4))
        app.tabBars.buttons.ci("Today").tap()
        XCTAssertTrue(app.buttons.ci("Log food").waitForExistence(timeout: 4))
        app.tabBars.buttons.ci("Resume").tap()
        XCTAssertTrue(undo.waitForExistence(timeout: 4))
    }

    func testMedicineShowsBothRoutinesAndCanUndoCreatine() {
        let app = XCUIApplication()
        app.launchArguments = ["--fresh-demo", "--medicine-demo", "-calorie-illustrated-onboarding-seen-v1", "YES"]
        app.launch()
        let supplement = app.buttons.ci("Creatine, Either")
        XCTAssertTrue(supplement.waitForExistence(timeout: 6))
        XCTAssertTrue(app.buttons.ci("Morning routine, Morning").exists)
        XCTAssertEqual(supplement.value as? String, "Taken")
        supplement.tap()
        let cleared = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", "Not logged"), object: supplement)
        wait(for: [cleared], timeout: 4)
        XCTAssertTrue(app.buttons.ci("Log food").exists)
    }

    func testSignedOutLaunchRequiresAppleSignIn() {
        let app = XCUIApplication()
        app.launch()

        XCTAssertTrue(app.buttons["account-sign-in-with-apple"].waitForExistence(timeout: 8))
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label ==[c] %@", "Your food journal")).firstMatch.exists)
        XCTAssertFalse(app.tabBars.firstMatch.exists)
    }

    func testUnreadJournalOffersRecoveryWithoutAnEmptyEditableJournal() {
        let app = XCUIApplication()
        app.launchArguments = ["--recovery-demo"]
        app.launch()
        let okay = app.alerts.buttons.ci("OK")
        if okay.waitForExistence(timeout: 3) { okay.tap() }
        XCTAssertTrue(app.alerts.firstMatch.waitForNonExistence(timeout: 3), "The read-error alert must dismiss so recovery controls can be used")
        XCTAssertTrue(app.staticTexts.ci("Your journal needs attention").waitForExistence(timeout: 3))
        XCTAssertTrue(app.buttons.ci("Retry opening journal").exists)
        XCTAssertTrue(app.buttons.ci("Preview an import").exists)
        XCTAssertFalse(app.buttons.ci("Export journal").exists)
        XCTAssertFalse(app.tabBars.buttons.ci("Today").exists)
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "Unread journal recovery"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func testFirstDayLogsARealOneOffFoodAndShowsTotals() {
        let app = XCUIApplication()
        app.launchArguments = ["--onboarding-demo", "--reset-onboarding"]
        app.launch()

        XCTAssertTrue(app.staticTexts.ci("Log food, see what changed.").waitForExistence(timeout: 3))
        app.buttons.ci("Set up my first log").tap()
        app.buttons.ci("No targets for now").tap()

        fillFirstFood(in: app, name: "Apple and peanut butter")
        app.switches.ci("Save this as a reusable food").tap()
        app.buttons.ci("Log my first food").tap()

        XCTAssertTrue(app.staticTexts.ci("Your day changed.").waitForExistence(timeout: 3))
        XCTAssertTrue(app.staticTexts.ci("210").exists)
        app.buttons.ci("Open Today").tap()
        XCTAssertTrue(app.staticTexts.ci("Apple and peanut butter").waitForExistence(timeout: 3))
    }

    func testExploreFirstKeepsTargetsUnsetAndCanStillLogFood() {
        let app = XCUIApplication()
        app.launchArguments = ["--onboarding-demo", "--reset-onboarding", "--reduce-motion-demo"]
        app.launch()

        XCTAssertTrue(app.staticTexts.ci("Log food, see what changed.").waitForExistence(timeout: 3))
        app.buttons.ci("Explore Calorie first").tap()
        XCTAssertTrue(app.staticTexts.ci("0 entries").waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts.ci("Energy recorded").exists)
        XCTAssertFalse(app.staticTexts.ci("Energy left today").exists)
        XCTAssertFalse(app.staticTexts.ci("kcal remaining · 0 recorded").exists)
        for target in ["120 grams", "250 grams", "70 grams", "28 grams"] {
            XCTAssertFalse(app.descendants(matching: .any).matching(
                NSPredicate(format: "label CONTAINS %@", "of \(target)")
            ).firstMatch.exists)
        }

        app.buttons.ci("Log food").tap()
        XCTAssertTrue(app.staticTexts.ci("Greek yoghurt bowl").waitForExistence(timeout: 3))
        app.descendants(matching: .any)
            .matching(NSPredicate(format: "label BEGINSWITH %@", "Greek yoghurt bowl"))
            .firstMatch.tap()
        app.buttons.ci("Snack").tap()
        app.buttons.ci("Add to snack").tap()
        XCTAssertTrue(app.staticTexts.ci("Greek yoghurt bowl").waitForExistence(timeout: 3))
    }

    func testReusableFoodPathAddsTheFoodToTheLibrary() {
        let app = XCUIApplication()
        app.launchArguments = ["--onboarding-demo", "--reset-onboarding", "--reduce-motion-demo"]
        app.launch()

        app.buttons.ci("Set up my first log").tap()
        app.buttons.ci("Explore an estimate later").tap()
        fillFirstFood(in: app, name: "Home lentil bowl")
        app.buttons.ci("Log my first food").tap()
        XCTAssertTrue(app.staticTexts.ci("Your day changed.").waitForExistence(timeout: 3))
        app.buttons.ci("Open Today").tap()
        app.tabBars.buttons.ci("Foods").tap()
        XCTAssertTrue(app.staticTexts.ci("Home lentil bowl").waitForExistence(timeout: 3))
    }

    func testOnboardingRestoresFoodDraftAcrossRelaunch() {
        let app = XCUIApplication()
        app.launchArguments = ["--onboarding-demo", "--reset-onboarding"]
        app.launch()
        app.buttons.ci("Set up my first log").tap()
        app.buttons.ci("No targets for now").tap()
        let name = app.textFields.ci("Food name")
        XCTAssertTrue(name.waitForExistence(timeout: 3))
        name.tap()
        name.typeText("Keep my draft")
        // @AppStorage drafts flush to UserDefaults asynchronously; give the
        // write a moment to commit or terminate() drops the last characters.
        Thread.sleep(forTimeInterval: 1)
        app.terminate()

        app.launchArguments = ["--onboarding-demo"]
        app.launch()
        let restored = app.textFields.ci("Food name")
        XCTAssertTrue(restored.waitForExistence(timeout: 3))
        expectation(
            for: NSPredicate(format: "value == %@", "Keep my draft"),
            evaluatedWith: restored
        )
        waitForExpectations(timeout: 3)
    }

    func testQuickLogsFavoriteFood() {
        let app = XCUIApplication()
        app.launchArguments = ["--fresh-demo", "-calorie-illustrated-onboarding-seen-v1", "YES"]
        app.launch()

        XCTAssertTrue(app.staticTexts.ci("Energy left today").waitForExistence(timeout: 3))
        app.buttons.ci("Log food").tap()
        XCTAssertTrue(app.staticTexts.ci("Greek yoghurt bowl").waitForExistence(timeout: 3))
        app.descendants(matching: .any)
            .matching(NSPredicate(format: "label BEGINSWITH %@", "Greek yoghurt bowl"))
            .firstMatch.tap()
        app.buttons.ci("Snack").tap()
        app.buttons.ci("Add to snack").tap()
        XCTAssertTrue(app.staticTexts.ci("Greek yoghurt bowl").waitForExistence(timeout: 3))
    }

    func testEntryEditDeleteUndoUpdatesVisibleDailyTotals() {
        let app = XCUIApplication()
        addTeardownBlock { @MainActor in app.terminate() }
        app.launchArguments = ["--fresh-demo", "-calorie-illustrated-onboarding-seen-v1", "YES"]
        app.launch()

        func assertTotal(_ calories: String) {
            let score = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Score so far")).firstMatch
            XCTAssertTrue(score.waitForExistence(timeout: 3))
            XCTAssertTrue(score.label.contains("\(calories) kcal against"), score.label)
        }
        func capture(_ name: String) {
            let attachment = XCTAttachment(screenshot: app.screenshot())
            attachment.name = name
            attachment.lifetime = .keepAlways
            add(attachment)
        }
        func openEntryActions() {
            app.swipeUp()
            let row = app.staticTexts.ci("Greek yoghurt bowl").firstMatch
            XCTAssertTrue(row.waitForExistence(timeout: 3))
            row.press(forDuration: 1)
        }

        assertTotal("515")
        capture("Today before editing — 515 kcal")
        openEntryActions()
        XCTAssertTrue(app.buttons.ci("Edit").waitForExistence(timeout: 3))
        app.buttons.ci("Edit").tap()
        XCTAssertTrue(app.navigationBars.ci("Edit food entry").waitForExistence(timeout: 3))
        let increment = app.steppers.buttons.ci("Increment").firstMatch
        for _ in 0..<4 { increment.tap() }
        capture("Edit food — two servings")
        app.buttons.ci("Save").tap()
        app.swipeDown()
        assertTotal("925")
        capture("Today after editing — 925 kcal")

        openEntryActions()
        app.buttons.ci("Delete").tap()
        let okay = app.alerts.buttons.ci("OK")
        if okay.waitForExistence(timeout: 2) { okay.tap() }
        XCTAssertTrue(app.buttons.ci("Undo").waitForExistence(timeout: 3))
        app.swipeDown()
        assertTotal("105")
        XCTAssertTrue(app.staticTexts.ci("1 entry").exists)
        capture("Deleted entry — 105 kcal and Undo")
        app.buttons.ci("Undo").tap()
        XCTAssertTrue(app.alerts.buttons.ci("OK").waitForExistence(timeout: 3))
        app.alerts.buttons.ci("OK").tap()
        XCTAssertTrue(app.alerts.firstMatch.waitForNonExistence(timeout: 3))
        XCTAssertTrue(app.staticTexts.ci("2 entries").exists)
        assertTotal("925")
        capture("Undo restored entry — 925 kcal")
    }

    func testFoodWaterAndWeightPersistAcrossRelaunchInAnIsolatedJournal() {
        let app = XCUIApplication()
        let firstID = UUID().uuidString
        let secondID = UUID().uuidString
        addTeardownBlock { @MainActor in
            app.terminate()
            for id in [firstID, secondID] {
                app.launchArguments = ["--persistent-ui-fixture", id, "--cleanup-persistent-ui-fixture"]
                app.launch()
                XCTAssertTrue(app.staticTexts.ci("Test journal cleaned").waitForExistence(timeout: 3))
                app.terminate()
            }
        }
        func capture(_ name: String) {
            let attachment = XCTAttachment(screenshot: app.screenshot())
            attachment.name = name
            attachment.lifetime = .keepAlways
            add(attachment)
        }
        func revealWater() {
            let water = app.buttons.ci("+ 250 ml")
            for _ in 0..<5 where !water.isHittable { app.swipeUp() }
            XCTAssertTrue(water.isHittable)
        }
        func assertFoodAndCalories() {
            XCTAssertTrue(app.staticTexts.ci("Persisted lentil bowl").waitForExistence(timeout: 3))
            XCTAssertTrue(app.staticTexts.ci("210 kilocalories recorded").exists)
            XCTAssertTrue(app.staticTexts.ci("Energy recorded").exists)
            XCTAssertTrue(app.staticTexts.ci("kcal recorded").exists)
            XCTAssertTrue(app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "PROTEIN, 7 grams")).firstMatch.exists)
            XCTAssertFalse(app.staticTexts.ci("Energy left today").exists)
            XCTAssertFalse(app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "kilocalories remaining")).firstMatch.exists)
            XCTAssertFalse(app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "of 120 grams")).firstMatch.exists)
        }

        app.launchArguments = ["--persistent-ui-fixture", firstID]
        app.launch()
        XCTAssertTrue(app.buttons.ci("Set up my first log").waitForExistence(timeout: 3))
        app.buttons.ci("Set up my first log").tap()
        app.buttons.ci("No targets for now").tap()
        fillFirstFood(in: app, name: "Persisted lentil bowl")
        app.switches.ci("Save this as a reusable food").tap()
        app.buttons.ci("Log my first food").tap()
        XCTAssertTrue(app.staticTexts.ci("Your day changed.").waitForExistence(timeout: 3))
        app.buttons.ci("Open Today").tap()
        assertFoodAndCalories()
        capture("Persistent journal — first food saved")
        revealWater()
        app.buttons.ci("+ 250 ml").tap()
        XCTAssertTrue(app.staticTexts.ci("250 ml").waitForExistence(timeout: 3))
        capture("Persistent journal — water saved")
        let editContext = app.buttons.ci("Edit weight, cycle & note")
        for _ in 0..<5 where !editContext.isHittable { app.swipeUp() }
        XCTAssertTrue(editContext.isHittable)
        editContext.tap()
        type("72.4", into: app.textFields.ci("Weight (kg, optional)"))
        app.buttons.ci("Save").tap()
        XCTAssertTrue(app.textFields.ci("Weight (kg, optional)").waitForNonExistence(timeout: 3))
        app.terminate()

        app.launch()
        assertFoodAndCalories()
        capture("Persistent journal — food after relaunch")
        revealWater()
        XCTAssertTrue(app.staticTexts.ci("250 ml").waitForExistence(timeout: 3))
        XCTAssertTrue(app.buttons.ci("Log food").isHittable)
        XCTAssertTrue(app.tabBars.buttons.ci("Foods").isHittable)
        capture("Persistent journal — water after relaunch")
        for _ in 0..<5 where !editContext.isHittable { app.swipeUp() }
        editContext.tap()
        let weight = app.textFields.ci("Weight (kg, optional)")
        XCTAssertTrue(weight.waitForExistence(timeout: 3))
        XCTAssertEqual(weight.value as? String, "72.4")
        capture("Persistent journal — weight after relaunch")
        app.buttons.ci("Cancel").tap()
        app.buttons.ci("Log food").tap()
        XCTAssertTrue(app.navigationBars.ci("Log food").waitForExistence(timeout: 3))
        app.buttons.ci("Close").tap()
        app.tabBars.buttons.ci("Foods").tap()
        XCTAssertTrue(app.staticTexts.ci("Familiar foods first. Values stay editable.").waitForExistence(timeout: 3))
        app.terminate()

        app.launchArguments = ["--persistent-ui-fixture", secondID]
        app.launch()
        XCTAssertTrue(app.buttons.ci("Set up my first log").waitForExistence(timeout: 3))
        capture("Independent UUID — fresh onboarding")
        app.terminate()
        app.launchArguments += ["-calorie-illustrated-onboarding-seen-v1", "YES"]
        app.launch()
        XCTAssertTrue(app.staticTexts.ci("0 entries").waitForExistence(timeout: 3))
        XCTAssertFalse(app.staticTexts.ci("Persisted lentil bowl").exists)
        XCTAssertTrue(app.staticTexts.ci("Energy recorded").exists)
        XCTAssertTrue(app.staticTexts.ci("kcal recorded").exists)
        XCTAssertFalse(app.staticTexts.ci("Energy left today").exists)
        XCTAssertFalse(app.descendants(matching: .any).matching(
            NSPredicate(format: "label CONTAINS %@", "kilocalories remaining")
        ).firstMatch.exists)
        revealWater()
        XCTAssertTrue(app.staticTexts.ci("0 ml").exists)
        app.tabBars.buttons.ci("Progress").tap()
        let noWeight = app.staticTexts.ci("No weight check-ins yet.")
        for _ in 0..<5 where !noWeight.isHittable { app.swipeUp() }
        XCTAssertTrue(noWeight.isHittable)
        capture("Independent UUID — empty food, water and weight journal")
    }

    func testPrimaryTabsAreReachable() {
        let app = XCUIApplication()
        app.launchArguments = ["--fresh-demo", "-calorie-illustrated-onboarding-seen-v1", "YES"]
        app.launch()

        for tab in ["Progress", "Foods", "You"] {
            app.tabBars.buttons.ci(tab).tap()
            XCTAssertTrue(app.staticTexts.ci(tab).waitForExistence(timeout: 2))
        }
    }

    func testMCPRenewalSettingsRequiresExplicitConsent() {
        let app = XCUIApplication()
        app.launchArguments = ["--fresh-demo", "--you-demo", "--mcp-renewal-demo", "-calorie-illustrated-onboarding-seen-v1", "YES"]
        app.launch()
        let code = app.secureTextFields["calorie.mcp-renewal.code"]
        let connect = app.buttons["calorie.mcp-renewal.connect"]
        for _ in 0..<4 where !connect.isHittable { app.swipeDown() }
        for _ in 0..<6 where !connect.isHittable { app.swipeUp() }
        XCTAssertTrue(code.isHittable)
        XCTAssertFalse(connect.isEnabled)
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "ChatGPT access settings"
        screenshot.lifetime = .keepAlways
        add(screenshot)

        code.tap()
        code.typeText(String(repeating: "a", count: 64))
        for _ in 0..<3 where !connect.isHittable { app.swipeUp() }
        XCTAssertTrue(connect.isEnabled)
        connect.tap()
        XCTAssertTrue(app.buttons.ci("Allow renewal").waitForExistence(timeout: 3))
        let cancel = app.buttons.ci("Cancel")
        XCTAssertTrue(cancel.isHittable)
        cancel.tap()
        XCTAssertFalse(app.buttons.ci("Allow renewal").exists)
        XCTAssertTrue(connect.waitForExistence(timeout: 3))
    }

    func testMCPDeviceExecutionRequiresSeparateExplicitConsent() {
        let app = XCUIApplication()
        app.launchArguments = ["--fresh-demo", "--you-demo", "--mcp-execution-demo", "-calorie-illustrated-onboarding-seen-v1", "YES"]
        app.launch()
        let code = app.secureTextFields["calorie.mcp-execution.code"]
        let connect = app.buttons["calorie.mcp-execution.connect"]
        for _ in 0..<4 where !connect.isHittable { app.swipeDown() }
        for _ in 0..<6 where !connect.isHittable { app.swipeUp() }
        XCTAssertTrue(code.isHittable)
        XCTAssertFalse(connect.isEnabled)
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "ChatGPT device access settings"
        screenshot.lifetime = .keepAlways
        add(screenshot)
        code.tap()
        code.typeText(String(repeating: "a", count: 64))
        for _ in 0..<3 where !connect.isHittable { app.swipeUp() }
        XCTAssertTrue(connect.isEnabled)
        connect.tap()
        XCTAssertTrue(app.buttons.ci("Allow device access").waitForExistence(timeout: 3))
        let cancel = app.buttons.ci("Cancel")
        XCTAssertTrue(cancel.isHittable)
        cancel.tap()
        XCTAssertFalse(app.buttons.ci("Allow device access").exists)
        XCTAssertTrue(connect.waitForExistence(timeout: 3))
    }

    func testHostedJournalShowsIndependentAuthorityAndExportControl() {
        let app = XCUIApplication()
        app.launchArguments = ["--hosted-journal-demo", "--you-demo", "-calorie-illustrated-onboarding-seen-v1", "YES"]
        app.launch()
        let export = app.buttons["calorie.hosted.export-erasure"]
        for _ in 0..<6 where !export.isHittable { app.swipeUp() }
        XCTAssertTrue(export.isHittable)
        XCTAssertTrue(app.buttons["calorie.hosted.disconnect"].exists)
        XCTAssertTrue(app.descendants(matching: .any)["calorie.hosted.status"].exists)
        XCTAssertFalse(app.buttons["calorie.mcp-execution.connect"].exists)
        XCTAssertFalse(app.buttons["calorie.mcp-renewal.connect"].exists)
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "Hosted journal settings"
        screenshot.lifetime = .keepAlways
        add(screenshot)
    }

    func testFoodsExposeEditAndArchiveActions() {
        let app = XCUIApplication()
        app.launchArguments = ["--fresh-demo", "-calorie-illustrated-onboarding-seen-v1", "YES"]
        app.launch()

        app.tabBars.buttons.ci("Foods").tap()
        XCTAssertTrue(app.staticTexts.ci("Familiar foods first. Values stay editable.").waitForExistence(timeout: 3))
        app.buttons.ci("Actions for Greek yoghurt bowl").tap()
        XCTAssertTrue(app.buttons.ci("Edit").waitForExistence(timeout: 2))
        XCTAssertTrue(app.buttons.ci("Archive").exists)
    }

    func testFoodEditorKeepsLabelsAndSavedValuesAtDefaultAndEnlargedText() {
        let app = XCUIApplication()
        let id = UUID().uuidString
        let arguments = ["--persistent-ui-fixture", id]
        addTeardownBlock { @MainActor in
            app.terminate()
            app.launchArguments = arguments + ["--cleanup-persistent-ui-fixture"]
            app.launch()
            XCTAssertTrue(app.staticTexts.ci("Test journal cleaned").waitForExistence(timeout: 3))
            app.terminate()
        }
        func capture(_ name: String) {
            let screenshot = XCTAttachment(screenshot: app.screenshot())
            screenshot.name = name
            screenshot.lifetime = .keepAlways
            add(screenshot)
            let hierarchy = XCTAttachment(string: app.debugDescription)
            hierarchy.name = "\(name) hierarchy"
            hierarchy.lifetime = .keepAlways
            add(hierarchy)
        }
        func reveal(_ field: XCUIElement) {
            for _ in 0..<6 where !field.isHittable { app.swipeUp() }
            XCTAssertTrue(field.isHittable)
        }
        func openFoodEditor() {
            XCTAssertTrue(app.tabBars.buttons.ci("Foods").waitForExistence(timeout: 3))
            app.tabBars.buttons.ci("Foods").tap()
            let search = app.textFields.ci("Search foods")
            XCTAssertTrue(search.waitForExistence(timeout: 3))
            search.tap()
            search.typeText("Fictional label audit bowl\n")
            let actions = app.descendants(matching: .any).matching(
                NSPredicate(format: "label == %@", "Actions for Fictional label audit bowl")
            ).firstMatch
            for _ in 0..<12 where !actions.isHittable { app.swipeUp() }
            XCTAssertTrue(actions.isHittable)
            actions.tap()
            app.buttons.ci("Edit").tap()
            XCTAssertTrue(app.navigationBars.ci("Edit food").waitForExistence(timeout: 3))
        }

        app.launchArguments = arguments
        app.launch()
        XCTAssertTrue(app.buttons.ci("Set up my first log").waitForExistence(timeout: 3))
        app.buttons.ci("Set up my first log").tap()
        app.buttons.ci("No targets for now").tap()
        fillFirstFood(in: app, name: "Fictional label audit bowl")
        app.buttons.ci("Log my first food").tap()
        XCTAssertTrue(app.buttons.ci("Open Today").waitForExistence(timeout: 3))
        app.buttons.ci("Open Today").tap()
        app.terminate()

        for (category, expectedCalories, savedCalories) in [
            ("UICTContentSizeCategoryL", "210", "220"),
            ("UICTContentSizeCategoryAccessibilityXXXL", "220", "230")
        ] {
            app.launchArguments = arguments + ["-UIPreferredContentSizeCategoryName", category]
            app.launch()
            openFoodEditor()
            capture("Filled food editor — \(category) — top")
            for (label, value) in [
                ("Name", "Fictional label audit bowl"), ("Serving", "1 serving"),
                ("Calories (kcal)", expectedCalories), ("Protein (g)", "7"),
                ("Carbohydrates (g)", "28"), ("Fat (g)", "0"), ("Fibre (g)", "5")
            ] {
                let field = app.textFields.ci(label)
                reveal(field)
                XCTAssertTrue(field.waitForExistence(timeout: 3))
                XCTAssertEqual(field.label, label)
                XCTAssertEqual(field.value as? String, value)
                capture("Filled food editor — \(category) — \(label)")
            }
            let calories = app.textFields.ci("Calories (kcal)")
            // A partly clipped large field can report hittable while its
            // value sits under the navigation bar. Bring the whole field
            // into the middle of the Form before targeting its value.
            let form = app.collectionViews.firstMatch
            let screen = app.frame
            for _ in 0..<16 {
                if !calories.exists {
                    form.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.45)).press(
                        forDuration: 0.01,
                        thenDragTo: form.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.65))
                    )
                    continue
                }
                let frame = calories.frame
                if calories.exists && frame.minY >= screen.height * 0.2 && frame.maxY <= screen.height * 0.8 { break }
                let endY = frame.minY < screen.height * 0.2 ? 0.65 : 0.25
                form.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.45)).press(
                    forDuration: 0.01,
                    thenDragTo: form.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: endY))
                )
            }
            XCTAssertTrue(calories.isHittable)
            XCTAssertGreaterThanOrEqual(calories.frame.minY, screen.height * 0.2)
            XCTAssertLessThanOrEqual(calories.frame.maxY, screen.height * 0.8)
            // Labels and editable values have separate accessibility nodes.
            calories.tap()
            guard app.keyboards.firstMatch.waitForExistence(timeout: 3) else {
                capture("Calories value did not receive keyboard focus — \(category)")
                XCTFail("The visible calories value must be editable at \(category)")
                return
            }
            calories.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: expectedCalories.count))
            XCTAssertEqual(calories.label, "Calories (kcal)")
            capture("Empty calories retain their label — \(category)")
            calories.typeText(savedCalories)
            capture("Edited calories retain their label — \(category)")
            XCTAssertTrue(app.buttons.ci("Save").isHittable)
            app.buttons.ci("Save").tap()
            XCTAssertTrue(app.staticTexts.ci("Fictional label audit bowl").waitForExistence(timeout: 3))
            app.terminate()
        }

        app.launchArguments = arguments
        app.launch()
        openFoodEditor()
        XCTAssertTrue(app.textFields.ci("Calories (kcal)").waitForExistence(timeout: 3))
        XCTAssertEqual(app.textFields.ci("Calories (kcal)").value as? String, "230")
        capture("Food edit persisted after enlarged-text save and relaunch")
    }

    func testRecordedDayAndServingLabelsUseSingularAndPluralCounts() {
        let app = XCUIApplication()
        let id = UUID().uuidString
        app.launchArguments = ["--persistent-ui-fixture", id]
        addTeardownBlock { @MainActor in
            app.terminate()
            app.launchArguments = ["--persistent-ui-fixture", id, "--cleanup-persistent-ui-fixture"]
            app.launch()
            XCTAssertTrue(app.staticTexts.ci("Test journal cleaned").waitForExistence(timeout: 3))
            app.terminate()
        }
        func capture(_ name: String) {
            let screenshot = XCTAttachment(screenshot: app.screenshot())
            screenshot.name = name
            screenshot.lifetime = .keepAlways
            add(screenshot)
            let hierarchy = XCTAttachment(string: app.debugDescription)
            hierarchy.name = "\(name) hierarchy"
            hierarchy.lifetime = .keepAlways
            add(hierarchy)
        }
        app.launch()
        app.buttons.ci("Set up my first log").tap()
        app.buttons.ci("No targets for now").tap()
        fillFirstFood(in: app, name: "Fictional count audit bowl")
        app.buttons.ci("Log my first food").tap()
        app.buttons.ci("Open Today").tap()
        app.tabBars.buttons.ci("Progress").tap()
        XCTAssertTrue(app.staticTexts.ci("1 day includes entries, averaging 210 recorded calories. Missing days are not treated as zero intake.").waitForExistence(timeout: 3))
        capture("One recorded day uses singular wording")
        app.tabBars.buttons.ci("Today").tap()
        capture("Today date navigation before adding a second day")
        let previousDay = app.buttons.matching(NSPredicate(format: "identifier == %@ OR label == %@", "chevron.left", "Back")).firstMatch
        XCTAssertTrue(previousDay.exists)
        previousDay.tap()
        app.buttons.ci("Log food").tap()
        let food = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Fictional count audit bowl")).firstMatch
        XCTAssertTrue(food.waitForExistence(timeout: 3))
        food.tap()
        XCTAssertTrue(app.staticTexts.ci("1 serving").waitForExistence(timeout: 3))
        capture("One serving uses singular accessible wording")
        for _ in 0..<2 { app.buttons.ci("Increase amount").tap() }
        XCTAssertTrue(app.staticTexts.ci("1.5 servings").exists)
        capture("Fractional servings use plural accessible wording")
        for _ in 0..<2 { app.buttons.ci("Increase amount").tap() }
        XCTAssertTrue(app.staticTexts.ci("2 servings").exists)
        capture("Multiple servings use plural accessible wording")
        app.buttons.ci("Snack").tap()
        app.buttons.ci("Add to snack").tap()
        app.tabBars.buttons.ci("Progress").tap()
        XCTAssertTrue(app.staticTexts.ci("2 days include entries, averaging 315 recorded calories. Missing days are not treated as zero intake.").waitForExistence(timeout: 3))
        capture("Multiple recorded days retain plural wording and missing-days explanation")
    }

    func testProgressSupportsThirtyDayAndDateReview() {
        let app = XCUIApplication()
        app.launchArguments = ["--fresh-demo", "-calorie-illustrated-onboarding-seen-v1", "YES"]
        app.launch()

        app.tabBars.buttons.ci("Progress").tap()
        XCTAssertTrue(app.buttons.ci("30 days").waitForExistence(timeout: 3))
        app.buttons.ci("30 days").tap()
        XCTAssertTrue(app.staticTexts.ci("30-day energy").waitForExistence(timeout: 2))
        XCTAssertTrue(app.staticTexts.ci("Review a day").exists)
        XCTAssertTrue(app.datePickers.ci("Journal date").exists)
    }

    func testDailyAndEntryScoresExposeTheirCalculationBasis() {
        let app = XCUIApplication()
        addTeardownBlock { @MainActor in app.terminate() }
        func captureScoreState(_ name: String) {
            let screenshot = XCTAttachment(screenshot: app.screenshot())
            screenshot.name = name
            screenshot.lifetime = .keepAlways
            add(screenshot)
            let hierarchy = XCTAttachment(string: app.debugDescription)
            hierarchy.name = "\(name) hierarchy"
            hierarchy.lifetime = .keepAlways
            add(hierarchy)
        }
        app.launchArguments = ["--fresh-demo", "-calorie-illustrated-onboarding-seen-v1", "YES"]
        app.launch()

        XCTAssertTrue(
            app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Score so far")).firstMatch
                .waitForExistence(timeout: 3)
        )
        XCTAssertTrue(
            app.descendants(matching: .any)
                .matching(NSPredicate(format: "label CONTAINS %@", "Latest active food"))
                .firstMatch.exists
        )

        app.buttons.ci("Log food").tap()
        let foodButton = app.buttons.matching(
            NSPredicate(format: "label BEGINSWITH %@", "Greek yoghurt bowl,")
        ).firstMatch
        XCTAssertTrue(foodButton.waitForExistence(timeout: 3))
        captureScoreState("Score food picker")
        foodButton.tap()
        XCTAssertTrue(app.navigationBars.ci("Add entry").waitForExistence(timeout: 3))
        let selection = app.scrollViews.containing(.button, identifier: "Increase amount").firstMatch
        XCTAssertTrue(selection.waitForExistence(timeout: 3))
        selection.swipeUp()
        let amountScore = app.buttons.matching(
            NSPredicate(format: "label BEGINSWITH %@", "This amount")
        ).firstMatch
        XCTAssertTrue(amountScore.waitForExistence(timeout: 3))
        XCTAssertTrue(amountScore.isHittable)
        captureScoreState("Visible selected amount score")
        XCTAssertTrue(
            app.descendants(matching: .any)
                .matching(NSPredicate(format: "label CONTAINS %@", "/100 tracked"))
                .firstMatch.exists
        )
    }

    private func fillFirstFood(in app: XCUIApplication, name: String) {
        let nameField = app.textFields.ci("Food name")
        XCTAssertTrue(nameField.waitForExistence(timeout: 3))
        nameField.tap()
        nameField.typeText(name)
        type("210", into: app.textFields.ci("Calories"))
        type("7", into: app.textFields.ci("Protein"))
        type("28", into: app.textFields.ci("Carbohydrates"))
        type("5", into: app.textFields.ci("Fibre"))
    }

    private func type(_ value: String, into field: XCUIElement) {
        XCTAssertTrue(field.waitForExistence(timeout: 3))
        field.tap()
        field.typeText(value)
    }
}
