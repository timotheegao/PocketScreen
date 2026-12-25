import XCTest

@MainActor
final class PocketScreenUITests: XCTestCase {
    override func tearDown() async throws {
        await MainActor.run { XCUIDevice.shared.orientation = .portrait }
        try await super.tearDown()
    }

    func testHostListAndAddMacForm() {
        let app = XCUIApplication()
        app.launchArguments = ["-ui-fixture", "hosts"]
        launch(app)
        XCTAssertTrue(app.buttons[copy("hosts.saved.工作室 Mac", "hosts.saved.Studio Mac")].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons[copy("hosts.discovered.客厅 Mac", "hosts.discovered.Living Room Mac")].exists)
        attachScreenshot("After Hosts")
        app.buttons["hosts.add"].tap()
        XCTAssertTrue(app.navigationBars[copy("添加 Mac", "Add Mac")].waitForExistence(timeout: 5))
        attachScreenshot("After Add")
        let name = app.textFields["editor.name"]
        name.tap()
        name.typeText("Office Mac")
        let username = app.textFields["editor.username"]
        username.tap()
        let submitting = ContinuousClock.now
        username.typeText("office\n")
        XCTAssertTrue(app.secureTextFields["editor.password"].exists)
        XCTAssertTrue(app.switches["editor.remember"].exists)
        let address = app.textFields["editor.lan.host"]
        // Keep the field between the navigation bar and keyboard across form sizes.
        let nav = app.navigationBars.firstMatch
        let keyboard = app.keyboards.firstMatch
        // Let the sheet settle after submitting the username before locating the address row.
        let dismissed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: keyboard)
        XCTAssertEqual(XCTWaiter.wait(for: [dismissed], timeout: 5), .completed)
        XCTAssertLessThan(submitting.duration(to: .now), .seconds(15), "Keyboard dismissal stalled")
        for _ in 0..<8 {
            let top = nav.frame.maxY + 12
            let bottom = keyboard.exists ? keyboard.frame.minY - 12 : app.frame.maxY - 12
            if address.isHittable, (top...bottom).contains(address.frame.midY) { break }
            let upward = !address.exists || address.frame.midY > bottom
            let start = app.coordinate(withNormalizedOffset: .zero)
                .withOffset(CGVector(dx: app.frame.midX, dy: upward ? bottom - 20 : top + 20))
            start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: upward ? -105 : 105)),
                        withVelocity: .slow, thenHoldForDuration: 0.2)
        }
        address.tap()
        address.typeText("office.local")
        app.buttons["editor.submit"].tap()
        XCTAssertTrue(app.buttons["hosts.saved.Office Mac"].waitForExistence(timeout: 5))
    }

    func testHostPictureOptionsPersistWhenReopeningEditorAndAcrossSession() {
        let app = XCUIApplication()
        app.launchArguments = ["-ui-fixture", "hosts"]
        app.launchEnvironment["POCKETSCREEN_UI_PROFILE_STORE"] = UUID().uuidString
        launch(app)
        openStudioEditor(app)
        attachScreenshot("After Edit")
        let performance = app.buttons["editor.performance"]
        reveal(performance, in: app)
        let sizing = app.buttons["editor.sizing"]
        XCTAssertEqual(performance.value as? String, copy("自动高性能（推荐）", "Auto (High Performance)"))
        XCTAssertEqual(sizing.value as? String, copy("匹配窗口尺寸（推荐）", "Match Window (Default)"))
        attachScreenshot("Host Editor Light")
        performance.tap()
        app.buttons[copy("标准兼容模式", "Standard Compatibility")].tap()
        sizing.tap()
        app.buttons[copy("物理原屏", "Use Mac Display Size")].tap()
        app.buttons["editor.submit"].tap()
        openStudioEditor(app)
        reveal(performance, in: app)
        XCTAssertEqual(performance.value as? String, copy("标准兼容模式", "Standard Compatibility"))
        XCTAssertEqual(sizing.value as? String, copy("物理原屏", "Use Mac Display Size"))
        app.buttons[copy("取消", "Cancel")].tap()

        app.buttons[copy("hosts.saved.工作室 Mac", "hosts.saved.Studio Mac")].tap()
        let password = app.secureTextFields.firstMatch
        XCTAssertTrue(password.waitForExistence(timeout: 5))
        password.tap()
        password.typeText("fixture")
        app.buttons["password.connect"].tap()
        openControls(app)
        let capsule = app.buttons["remote.status"]
        XCTAssertTrue(capsule.waitForExistence(timeout: 5))
        capsule.tap()
        let sessionSizing = app.buttons["details.sizing"]
        XCTAssertEqual(sessionSizing.value as? String, copy("物理原屏", "Use Mac Display Size"))
        sessionSizing.tap()
        let matchClient = app.buttons[copy("匹配窗口尺寸（推荐）", "Match Window (Default)")]
        XCTAssertTrue(matchClient.waitForExistence(timeout: 5))
        // Keep the choices on screen across a diagnostic sample before selecting.
        let dismissed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: matchClient)
        XCTAssertEqual(XCTWaiter.wait(for: [dismissed], timeout: 1.4), .timedOut)
        matchClient.tap()
        let chosen = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", copy("匹配窗口尺寸（推荐）", "Match Window (Default)")),
                                               object: sessionSizing)
        XCTAssertEqual(XCTWaiter.wait(for: [chosen], timeout: 5), .completed)
        app.buttons["details.apply"].tap()
        app.buttons[copy("完成", "Done")].tap()
        openControls(app)
        XCTAssertTrue(capsule.waitForExistence(timeout: 5))
        app.buttons["remote.hide"].tap()
        disconnectFromControls(app)
        XCTAssertTrue(app.buttons[copy("hosts.saved.工作室 Mac", "hosts.saved.Studio Mac")].waitForExistence(timeout: 5))
        app.terminate()
        launch(app)
        openStudioEditor(app)
        reveal(performance, in: app)
        XCTAssertEqual(performance.value as? String, copy("标准兼容模式", "Standard Compatibility"))
        XCTAssertEqual(sizing.value as? String, copy("匹配窗口尺寸（推荐）", "Match Window (Default)"))
    }

    func testDarkHostEditorAndModeCapsuleAndConnectionDetails() {
        let app = XCUIApplication()
        app.launchArguments = ["-ui-fixture", "hosts", "-dark-fixture"]
        launch(app)
        openStudioEditor(app)
        reveal(app.buttons["editor.performance"], in: app)
        XCTAssertTrue(app.buttons["editor.performance"].isHittable)
        XCTAssertTrue(app.buttons["editor.sizing"].isHittable)
        attachScreenshot("Host Editor Dark")
        app.terminate()

        app.launchArguments = ["-ui-fixture", "desktop", "-video-fixture"]
        launch(app)
        openControls(app)
        let capsule = app.buttons["remote.status"]
        XCTAssertTrue(capsule.waitForExistence(timeout: 5))
        XCTAssertEqual(capsule.label, copy("高性能", "High Performance"))
        attachScreenshot("After Remote")
        capsule.tap()
        XCTAssertTrue(app.navigationBars[copy("画面与连接", "Display & Connection")].waitForExistence(timeout: 5))
        let resolution = app.descendants(matching: .any)["details.resolution"].firstMatch
        XCTAssertEqual(resolution.value as? String, "1280 × 832")
        XCTAssertEqual(detailValue("picture", in: app), copy("高性能视频流（HEVC）", "High-Performance Video (HEVC)"))
        XCTAssertEqual(detailValue("route", in: app), copy("局域网直连", "Direct Connection"))
        XCTAssertEqual(detailValue("login", in: app), copy("Apple 登录加密（类型 33）", "Apple Encryption (Type 33)"))
        attachScreenshot("After Details")
        let technical = app.buttons["details.technical"]
        reveal(technical, in: app)
        technical.tap()
        app.swipeUp(velocity: .slow)
        XCTAssertTrue(app.staticTexts[copy("帧率", "Frame Rate")].exists)
        XCTAssertTrue(app.staticTexts[copy("码率", "Bitrate")].exists)
        XCTAssertTrue(app.staticTexts[copy("丢包", "Packet Loss")].exists)
        attachScreenshot("After Technical")
        technical.tap()
        let performance = app.buttons["details.performance"]
        reveal(performance, in: app, up: false)
        performance.tap()
        app.buttons[copy("标准兼容模式", "Standard Compatibility")].tap()
        app.buttons["details.apply"].tap()
        app.buttons[copy("完成", "Done")].tap()
        openControls(app)
        expectation(for: NSPredicate(format: "label == %@", copy("标准", "Standard")), evaluatedWith: capsule)
        waitForExpectations(timeout: 6)
        XCTAssertTrue(app.otherElements["remote.canvas"].exists)
        attachScreenshot("Session Standard Capsule")
        capsule.tap()
        let fit = app.buttons["details.fit"]
        reveal(fit, in: app)
        fit.tap()
        XCTAssertFalse(app.navigationBars[copy("画面与连接", "Display & Connection")].exists)
    }

    func testDismissedDetailsStopTakingSnapshots() {
        let app = XCUIApplication()
        app.launchArguments = ["-ui-fixture", "desktop"]
        launch(app)
        openControls(app)
        app.buttons["remote.status"].tap()
        XCTAssertTrue(app.navigationBars[copy("画面与连接", "Display & Connection")].waitForExistence(timeout: 5))
        app.buttons[copy("完成", "Done")].tap()
        let events = app.staticTexts["fixture.events"]
        let captured = events.label
        XCTAssertTrue(captured.contains("sample"))
        let changed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label != %@", captured), object: events)
        XCTAssertEqual(XCTWaiter.wait(for: [changed], timeout: 1.5), .timedOut)
    }

    func testPortraitKeyboardKeepsZoomedDesktopCenter() {
        let app = XCUIApplication()
        app.launchArguments = ["-ui-fixture", "desktop"]
        launch(app)
        let canvas = app.otherElements["remote.canvas"]
        XCTAssertTrue(canvas.waitForExistence(timeout: 5))
        openControls(app)
        XCTAssertEqual(app.buttons["remote.mode"].label, copy("直接触控", "Direct Touch"))
        app.buttons["remote.hide"].tap()
        canvas.pinch(withScale: 2.3, velocity: 0.9)
        let center = canvas.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        center.tap()
        waitForEvent("pointer:0:", in: app)
        let before = eventLog(app).split(separator: " ").last
        openSystemKeyboard(app)
        XCTAssertTrue(app.buttons["key.ff1b"].waitForExistence(timeout: 5))
        assertKeyboardLayout(app, canvas: canvas)
        attachScreenshot("Portrait Zoomed Keyboard")
        canvas.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        let keyboardEvents = eventLog(app).split(separator: " ")
        // Each direct click has a positioning event and a release, both with no buttons held.
        XCTAssertEqual(keyboardEvents.filter { $0.hasPrefix("pointer:0:") }.count, 4)
        XCTAssertEqual(keyboardEvents.filter { $0.hasPrefix("pointer:1:") }.count, 2)
        let after = keyboardEvents.last
        func coordinate(_ event: Substring?) -> [Int] {
            event?.split(separator: ":").last?.split(separator: ",").compactMap { Int($0) } ?? []
        }
        let original = coordinate(before), resized = coordinate(after)
        XCTAssertEqual(original.count, 2)
        XCTAssertEqual(resized.count, 2)
        for (a, b) in zip(original, resized) { XCTAssertLessThanOrEqual(abs(a - b), 8) }
    }

    func testDiscoveredMacAndQuickConnectPresentDesktopAfterCredentialSheet() {
        for discovered in [true, false] {
            let app = XCUIApplication()
            app.launchArguments = ["-ui-fixture", "hosts"]
            launch(app)
            app.buttons[discovered ? copy("hosts.discovered.客厅 Mac", "hosts.discovered.Living Room Mac") : "hosts.quick"].tap()
            if !discovered {
                let host = app.textFields["editor.lan.host"]
                host.tap()
                host.typeText("mac")
            }
            enter("fixture\n", into: app.textFields["editor.username"])
            let password = app.secureTextFields["editor.password"]
            assertFocus(password)
            password.typeText("fixture")
            app.buttons["editor.submit"].tap()
            XCTAssertTrue(app.otherElements["remote.canvas"].waitForExistence(timeout: 5))
            XCTAssertFalse(app.secureTextFields["editor.password"].exists)
            app.terminate()
        }
    }

    func testCanvasModesKeyboardAndExplicitUnlock() {
        let app = XCUIApplication()
        app.launchArguments = ["-ui-fixture", "desktop"]
        launch(app)
        let canvas = app.otherElements["remote.canvas"]
        XCTAssertTrue(canvas.waitForExistence(timeout: 5))
        attachScreenshot("Remote Desktop")
        openControls(app)
        let mode = app.buttons["remote.mode"]
        XCTAssertEqual(mode.label, copy("直接触控", "Direct Touch"))
        app.buttons["remote.hide"].tap()
        canvas.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.54)).tap()
        waitForEvent("pointer:1:", in: app)
        openControls(app)
        mode.tap()
        openControls(app)
        XCTAssertEqual(mode.label, copy("触控板", "Trackpad"))

        app.buttons["remote.hide"].tap()
        openSystemKeyboard(app)

        dismissKeyboardIntroduction(app)
        let escape = app.buttons["key.ff1b"]
        XCTAssertTrue(escape.waitForExistence(timeout: 5))
        assertKeyboardLayout(app, canvas: canvas)
        attachScreenshot("Keyboard")
        escape.tap()
        waitForEvent("down:ff1b up:ff1b", in: app)
        app.buttons["key.modifier.Option"].tap()
        app.buttons["key.ff09"].tap()
        waitForEvent("down:ffe7 down:ff09 up:ff09 up:ffe7", in: app)
        app.buttons["key.close"].tap()

        control("unlock", in: app)
        XCTAssertTrue(app.staticTexts[copy("工作室 Mac · studio", "Studio Mac · studio")].exists)
        attachScreenshot("After Unlock")
        app.buttons["unlock.wake"].tap()
        waitForEvent("wake", in: app)
        openControls(app)
        mode.tap()
        canvas.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.58)).tap()
        waitForEvent("wake pointer:0:", in: app)
        app.buttons["unlock.fill"].tap()
        waitForEvent("fill down:41 up:41 down:21 up:21", in: app)
        XCTAssertFalse(eventLog(app).contains("return down:ff0d"))
        let sendReturn = app.buttons["unlock.return"]
        expectation(for: NSPredicate(format: "enabled == true"), evaluatedWith: sendReturn)
        waitForExpectations(timeout: 5)
        sendReturn.tap()
        waitForEvent("return down:ff0d up:ff0d", in: app)
        XCTAssertNotNil(eventLog(app).range(of: #"wake pointer:0:(\d+,\d+) pointer:1:\1 pointer:0:\1 auth fill down:41 up:41 down:21 up:21 return down:ff0d up:ff0d"#,
                                            options: .regularExpression), eventLog(app))
        attachScreenshot("Unlock")
    }

    func testTouchOnUnlockInstructionsStopsPasswordDelivery() {
        let app = XCUIApplication()
        app.launchArguments = ["-ui-fixture", "desktop", "-long-fill-fixture"]
        launch(app)
        control("unlock", in: app)
        let fill = app.buttons["unlock.fill"]
        fill.tap()
        waitForEvent("down:61 up:61", in: app)
        app.staticTexts[copy("先点 Mac 画面里的密码框，填入密码后点「按回车」。", "Tap the password field on your Mac’s screen. Fill the password, then tap Return.")].press(forDuration: 0.7)
        XCTAssertTrue(fill.isEnabled)
        let count = eventLog(app).components(separatedBy: "up:61").count - 1
        XCTAssertGreaterThan(count, 0)
        XCTAssertLessThan(count, 256)
    }

    func testPhysicalKeyCancelsAutomaticUnlockWithoutSendingKeyOrReturn() {
        let app = XCUIApplication()
        app.launchArguments = ["-ui-fixture", "desktop", "-lock-fixture", "reported",
                               "-auth-fixture", "success", "-long-fill-fixture"]
        launch(app)
        let unlock = app.buttons["unlock.primary"]
        XCTAssertTrue(unlock.waitForExistence(timeout: 5))
        unlock.tap()
        waitForEvent("down:61 up:61", in: app)
        XCTAssertFalse(app.keyboards.firstMatch.exists)
        app.typeKey("x", modifierFlags: [])
        XCTAssertTrue(unlock.wait(for: \.isEnabled, toEqual: true, timeout: 3))
        let before = eventLog(app)
        let count = before.components(separatedBy: "up:61").count - 1
        XCTAssertGreaterThan(count, 0)
        XCTAssertLessThan(count, 256)
        XCTAssertFalse(before.contains("down:78"))
        XCTAssertFalse(before.contains("ff0d"))
        let laterInput = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label != %@", before),
                                                   object: app.staticTexts["fixture.events"])
        XCTAssertEqual(XCTWaiter.wait(for: [laterInput], timeout: 0.5), .timedOut)
    }

    func testBackgroundCancelsUnlockAndForegroundDoesNotResumeIt() {
        let app = XCUIApplication()
        app.launchArguments = ["-ui-fixture", "desktop", "-long-fill-fixture"]
        launch(app)
        control("unlock", in: app)
        let fill = app.buttons["unlock.fill"]
        fill.tap()
        waitForEvent("down:61 up:61", in: app)
        let settings = XCUIApplication(bundleIdentifier: "com.apple.Preferences")
        settings.activate()
        let backgrounded = NSPredicate { _, _ in
            app.state == .runningBackground || app.state == .runningBackgroundSuspended
        }
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: backgrounded, object: nil)],
                                      timeout: 6), .completed)
        app.activate()
        XCTAssertTrue(fill.waitForExistence(timeout: 5))
        XCTAssertTrue(fill.isEnabled)
        let afterForeground = eventLog(app)
        let count = afterForeground.components(separatedBy: "up:61").count - 1
        XCTAssertGreaterThan(count, 0)
        XCTAssertLessThan(count, 256)
        XCUIDevice.shared.orientation = .landscapeLeft
        XCTAssertEqual(eventLog(app), afterForeground)
        XCTAssertFalse(afterForeground.contains("ff0d"))
    }

    func testKeyboardAccessoryDuringComposition() throws {
        setSimulatorKeyboardMinimization(enabled: false)
        defer { setSimulatorKeyboardMinimization(enabled: true) }
        let app = XCUIApplication()
        app.launchArguments = ["-ui-fixture", "desktop"]
        launch(app)
        openSystemKeyboard(app)
        let canvas = app.otherElements["remote.canvas"]
        let keyboard = app.keyboards.firstMatch
        XCTAssertTrue(keyboard.waitForExistence(timeout: 5))
        dismissKeyboardIntroduction(app)
        // iPad can use the Emoji key for the same long-press input-source picker.
        let nextKeyboard = app.buttons.matching(NSPredicate(format: "label IN %@",
            ["下一个键盘", "Next keyboard", "Next Keyboard", "Globe"])).firstMatch
        var languagePicker: XCUIElement { nextKeyboard.exists ? nextKeyboard : keyboard.buttons["emoji"] }
        try XCTSkipUnless(languagePicker.exists, "Requires the Pinyin software keyboard")
        languagePicker.press(forDuration: 0.7)
        let original = app.cells.matching(NSPredicate(format: "selected == true")).firstMatch
        let originalName = original.exists ? original.label : nil
        let pinyin = app.cells.matching(NSPredicate(
            format: "label == %@ OR label CONTAINS %@ OR label CONTAINS[c] %@",
            "简体拼音", "全键盘", "Pinyin")).firstMatch
        try XCTSkipUnless(pinyin.exists, "Requires the Pinyin QWERTY keyboard")
        pinyin.tap()
        defer {
            if let originalName {
                languagePicker.press(forDuration: 0.7)
                app.cells[originalName].tap()
            }
        }
        for letter in "nihao" { keyboard.keys[String(letter)].tap() }
        let candidate = app.cells["你好"]
        XCTAssertTrue(candidate.waitForExistence(timeout: 5))
        XCTAssertEqual(eventLog(app), "ready")
        assertKeyboardLayout(app, canvas: canvas)
        XCTAssertLessThanOrEqual(app.buttons["key.ff53"].frame.maxY, candidate.frame.minY + 1)
        attachScreenshot("Pinyin Candidate Bar")
        candidate.tap()
        waitForEvent("down:1004f60 up:1004f60 down:100597d up:100597d", in: app)
        XCTAssertEqual(eventLog(app), "down:1004f60 up:1004f60 down:100597d up:100597d")
    }

    func testTrackpadRightClickDoubleClickAndDragRelease() {
        let app = XCUIApplication()
        app.launchArguments = ["-ui-fixture", "desktop"]
        launch(app)
        let canvas = app.otherElements["remote.canvas"]
        openControls(app)
        XCTAssertTrue(canvas.waitForExistence(timeout: 5))
        app.buttons["remote.mode"].tap()
        canvas.tap(withNumberOfTaps: 1, numberOfTouches: 2)
        waitForEvent("pointer:4:640,416 pointer:0:640,416", in: app)
        canvas.doubleTap()
        waitForEvent("pointer:1:640,416 pointer:0:640,416 pointer:1:640,416 pointer:0:640,416", in: app)
        let start = canvas.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        let end = canvas.coordinate(withNormalizedOffset: CGVector(dx: 0.65, dy: 0.55))
        start.press(forDuration: 0.6, thenDragTo: end)
        let events = eventLog(app).split(separator: " ")
        XCTAssertTrue(events.last?.hasPrefix("pointer:0:") == true)
        XCTAssertNotEqual(events.last, "pointer:0:640,416")
        app.typeKey("d", modifierFlags: [])
        waitForEvent("down:64 up:64", in: app)
    }

    func testLandscapeZoomAndKeyboardLayout() {
        let app = XCUIApplication()
        app.launchArguments = ["-ui-fixture", "desktop"]
        launch(app)
        let canvas = app.otherElements["remote.canvas"]
        XCTAssertTrue(canvas.waitForExistence(timeout: 5))
        // SpringBoard can consume the first rotation while unlocking orientation
        // after an IME session. Verify the actual window before sampling its layout.
        let landscape = NSPredicate { _, _ in canvas.frame.width > canvas.frame.height }
        for orientation in [UIDeviceOrientation.landscapeLeft, .landscapeRight] {
            XCUIDevice.shared.orientation = orientation
            if XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: landscape, object: nil)],
                              timeout: 5) == .completed { break }
        }
        XCTAssertTrue(landscape.evaluate(with: nil), "Expected a landscape canvas, got \(canvas.frame)")
        canvas.pinch(withScale: 2.1, velocity: 0.9)
        attachScreenshot("Landscape Zoom")
        app.typeKey("z", modifierFlags: [])
        waitForEvent("down:7a up:7a", in: app)
        openSystemKeyboard(app)
        XCTAssertTrue(app.buttons["key.ff1b"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["key.ff53"].isHittable)
        assertKeyboardLayout(app, canvas: canvas)
        attachScreenshot("Landscape Keyboard")
        XCUIDevice.shared.orientation = .portrait
        // XCUI reports rotated presentation-layer bounding boxes during the UIKit animation.
        expectation(for: NSPredicate { _, _ in
            abs(canvas.frame.width - app.frame.width) < 1 && canvas.frame.height > canvas.frame.width
        }, evaluatedWith: nil)
        waitForExpectations(timeout: 5)
        assertKeyboardLayout(app, canvas: canvas)
        let shift = app.buttons["key.modifier.Shift"].frame
        let escape = app.buttons["key.ff1b"].frame
        if app.frame.width >= 534 {
            XCTAssertEqual(shift.midY, escape.midY, accuracy: 1)
        } else {
            XCTAssertLessThanOrEqual(shift.maxY, escape.minY + 1)
        }
    }

    func testManageHostFromItsRowAndConfirmRemoval() {
        let app = XCUIApplication()
        app.launchArguments = ["-ui-fixture", "hosts"]
        launch(app)
        let manage = app.buttons[copy("管理工作室 Mac", "Manage Studio Mac")]
        for confirm in [false, true] {
            manage.tap()
            let remove = app.buttons[copy("移除", "Remove")]
            XCTAssertTrue(remove.isHittable)
            remove.tap()
            let alert = app.alerts.firstMatch
            XCTAssertTrue(alert.waitForExistence(timeout: 5))
            alert.buttons[confirm ? copy("移除并忘记密码", "Remove and Forget Password") : copy("取消", "Cancel")].tap()
        }
        XCTAssertFalse(manage.exists)
        XCTAssertTrue(app.buttons[copy("添加第一台 Mac", "Add Your First Mac")].exists)
    }

    func testPointerAndTouchKeepKeyboardClosedUntilRequested() {
        let app = XCUIApplication()
        app.launchArguments = ["-ui-fixture", "desktop"]
        launch(app)
        let canvas = app.otherElements["remote.canvas"]
        XCTAssertTrue(canvas.waitForExistence(timeout: 5))
        if UIDevice.current.userInterfaceIdiom == .pad {
            let point = canvas.coordinate(withNormalizedOffset: CGVector(dx: 0.48, dy: 0.51))
            point.click()
            waitForEvent("pointer:1:", in: app)
            let afterClick = eventLog(app)
            let destination = canvas.coordinate(withNormalizedOffset: CGVector(dx: 0.64, dy: 0.49))
            destination.hover()
            // UIKit may deliver the hover update when the wheel first activates the pointer.
            // The wheel handler emits scroll events only. A new pointer packet at a different
            // coordinate therefore exercises independent, button-free motion over the canvas.
            for delta in [54.0, -54.0] where !eventLog(app).contains("scroll:") {
                destination.scroll(byDeltaX: 0, deltaY: delta)
            }
            waitForEvent("scroll:", in: app)
            let moves = String(eventLog(app).dropFirst(afterClick.count))
            let clickRelease = afterClick.split(separator: " ").last { $0.hasPrefix("pointer:0:") }
            XCTAssertTrue(moves.split(separator: " ").contains { $0.hasPrefix("pointer:0:") && $0 != clickRelease },
                          "Hover produced no new remote coordinate: \(moves)")
            point.rightClick()
            waitForEvent("pointer:4:", in: app)
        }
        canvas.tap()
        app.typeKey("t", modifierFlags: [])
        waitForEvent("down:74 up:74", in: app)
        canvas.tap(withNumberOfTaps: 1, numberOfTouches: 2)
        waitForEvent("pointer:4:", in: app)
        XCTAssertFalse(app.keyboards.firstMatch.exists)
        XCTAssertFalse(app.buttons["key.ff09"].exists)
        app.typeKey("a", modifierFlags: [])
        waitForEvent("down:61 up:61", in: app)
        XCTAssertFalse(app.keyboards.firstMatch.exists)
        openSystemKeyboard(app)
        XCTAssertTrue(app.buttons["key.ff09"].waitForExistence(timeout: 5))
    }

    func testMatchedDesktopFillsWindowThroughRotationAndKeyboard() throws {
        let app = XCUIApplication()
        app.launchArguments = ["-ui-fixture", "desktop", "-video-fixture", "-match-fixture"]
        launch(app)
        let canvas = app.otherElements["remote.canvas"]
        let capsule = app.buttons["remote.status"]
        for orientation in [UIDeviceOrientation.portrait, .landscapeLeft] {
            XCUIDevice.shared.orientation = orientation
            let portrait = orientation == .portrait
            let settled = NSPredicate { _, _ in
                canvas.exists && (canvas.frame.width < canvas.frame.height) == portrait
                    && abs(canvas.frame.width - app.frame.width) < (portrait ? 1 : 140)
            }
            XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: settled, object: nil)],
                                          timeout: 8), .completed)
            let available = canvas.frame
            XCTAssertEqual(available.minY, app.frame.minY, accuracy: 1)
            XCTAssertEqual(available.maxY, app.frame.maxY, accuracy: 1)
            openControls(app)
            XCTAssertEqual(capsule.label, copy("高性能", "High Performance"))
            attachScreenshot(portrait ? "Matched Portrait" : "Matched Landscape")
            capsule.tap()
            let row = app.descendants(matching: .any)["details.resolution"].firstMatch
            XCTAssertTrue(row.waitForExistence(timeout: 5))
            let value = try XCTUnwrap(row.value as? String)
            let pixels = value.components(separatedBy: " × ").compactMap(Double.init)
            XCTAssertEqual(pixels.count, 2)
            guard pixels.count == 2 else { return }
            XCTAssertEqual(pixels[0] / pixels[1], available.width / available.height, accuracy: 0.02)
            if UIDevice.current.userInterfaceIdiom == .pad {
                XCTAssertEqual(pixels[0], available.width * 2, accuracy: 8)
                XCTAssertEqual(pixels[1], available.height * 2, accuracy: 8)
            }
            attachScreenshot(portrait ? "Matched Details Portrait" : "Matched Details Landscape")
            app.buttons[copy("完成", "Done")].tap()
            openSystemKeyboard(app)
            XCTAssertTrue(app.buttons["key.ff1b"].waitForExistence(timeout: 5))
            assertKeyboardLayout(app, canvas: canvas)
            XCTAssertEqual(canvas.frame.height, available.height, accuracy: 1)
            XCTAssertEqual(canvas.value as? String, value)
            attachScreenshot(portrait ? "Matched Keyboard Portrait" : "Matched Keyboard Landscape")
            app.buttons["key.ff1b"].tap()
            waitForEvent("down:ff1b up:ff1b", in: app)
            app.buttons["key.close"].tap()
            control("unlock", in: app)
            XCTAssertTrue(app.buttons["unlock.wake"].waitForExistence(timeout: 5))
            XCTAssertEqual(canvas.frame.height, available.height, accuracy: 1)
            XCTAssertEqual(canvas.value as? String, value)
            control("unlock", in: app)
        }
    }

    func testFirstRunHelpAndBundledLicense() {
        let app = XCUIApplication()
        app.launchArguments = ["-ui-fixture", "empty"]
        launch(app)
        let addFirst = app.buttons[copy("添加第一台 Mac", "Add Your First Mac")]
        XCTAssertTrue(addFirst.waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", copy("Mac 无需安装软件", "No Mac app to install"))).firstMatch.exists)
        attachScreenshot("After Empty")
        app.buttons["hosts.help"].tap()
        XCTAssertTrue(app.navigationBars[copy("连接帮助", "Connection Help")].waitForExistence(timeout: 5))
        attachScreenshot("After Help")
        let about = app.buttons["help.about"]
        reveal(about, in: app)
        about.tap()
        let projectLicense = app.buttons["about.projectLicense"]
        XCTAssertTrue(projectLicense.waitForExistence(timeout: 5))
        projectLicense.tap()
        let apache = app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "Version 2.0, January 2004")).firstMatch
        XCTAssertTrue(apache.waitForExistence(timeout: 5))
        app.navigationBars["Apache-2.0"].buttons.firstMatch.tap()
        let licenses = app.buttons["about.licenses"]
        reveal(licenses, in: app)
        XCTAssertTrue(licenses.waitForExistence(timeout: 5))
        attachScreenshot("After About")
        licenses.tap()
        let rootshell = app.buttons["license.rootshell-vnc"]
        XCTAssertTrue(rootshell.waitForExistence(timeout: 5))
        attachScreenshot("After Licenses")
        rootshell.tap()
        let license = app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "Copyright (c) 2026 Rootshell LLC, Kit Knox")).firstMatch
        XCTAssertTrue(license.waitForExistence(timeout: 5))
        attachScreenshot("After MIT")
    }

    func testQuickConnectionCanSaveBothRoutes() {
        let app = XCUIApplication()
        app.launchArguments = ["-ui-fixture", "hosts"]
        launch(app)
        app.buttons["hosts.quick"].tap()
        XCTAssertTrue(app.navigationBars[copy("快速连接", "Quick Connect")].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts[copy("和 Mac 连同一个 Wi-Fi，延迟低，也不走外网。", "Connect on the same Wi-Fi as your Mac for a fast, direct connection.")].exists)
        attachScreenshot("After Quick LAN")
        app.segmentedControls.buttons["Tailscale"].tap()
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", copy("出门时可远程连接", "Connect away from home"))).firstMatch.exists)
        if testLanguage == "en" {
            XCTAssertFalse(app.staticTexts.containing(NSPredicate(format: "label CONTAINS[c] %@", "5G")).firstMatch.exists)
        }
        attachScreenshot("After Quick Tailscale")
        let save = app.switches["editor.quick.save"]
        turnOn(save)
        XCTAssertEqual(app.buttons["editor.submit"].label, copy("保存并连接", "Save & Connect"))
        XCTAssertTrue(app.navigationBars[copy("保存 Mac", "Save Mac")].exists)
        enter("studio-away.tailnet.invalid", into: app.textFields["editor.tailscale.host"])
        enter("studio\n", into: app.textFields["editor.username"])
        let password = app.secureTextFields["editor.password"]
        assertFocus(password)
        password.typeText("fixture\n")
        let lan = app.textFields["editor.lan.host"]
        reveal(lan, in: app)
        enter("studio-home.local\n", into: lan)
        let bitrate = app.buttons["editor.bitrate"]
        reveal(bitrate, in: app)
        bitrate.tap()
        app.buttons[copy("省流稳定（Constrained）", "Data Saver (Constrained)")].tap()
        XCTAssertTrue(app.switches["editor.audio"].exists)
        attachScreenshot("After Quick Save Both")
        app.buttons["editor.submit"].tap()
        openControls(app)
        let status = app.buttons["remote.status"]
        XCTAssertTrue(status.waitForExistence(timeout: 5))
        status.tap()
        XCTAssertTrue(app.descendants(matching: .any)["details.route"].firstMatch.waitForExistence(timeout: 5))
        XCTAssertEqual(detailValue("route", in: app), copy("局域网直连", "Direct Connection"))
        let sessionBitrate = app.buttons["details.bitrate"]
        reveal(sessionBitrate, in: app)
        XCTAssertEqual(sessionBitrate.value as? String, copy("省流稳定（Constrained）", "Data Saver (Constrained)"))
        app.buttons[copy("完成", "Done")].tap()
        disconnectFromControls(app)

        let saved = app.buttons["hosts.saved.studio-home.local"]
        XCTAssertTrue(saved.waitForExistence(timeout: 5))
        app.buttons[copy("管理studio-home.local", "Manage studio-home.local")].tap()
        app.buttons[copy("编辑 Mac", "Edit Mac")].tap()
        XCTAssertEqual(app.textFields["editor.lan.host"].value as? String, "studio-home.local")
        let tailscale = app.textFields["editor.tailscale.host"]
        reveal(tailscale, in: app)
        XCTAssertEqual(tailscale.value as? String, "studio-away.tailnet.invalid")
        XCTAssertEqual(app.switches["editor.remember"].value as? String, "0")
    }

    func testRemoteTimeoutExplainsWhatToCheck() {
        let app = XCUIApplication()
        app.launchArguments = ["-ui-fixture", "hosts", "-timeout-fixture"]
        launch(app)
        app.buttons[copy("管理工作室 Mac", "Manage Studio Mac")].tap()
        app.buttons[copy("通过 Tailscale 连接", "Connect via Tailscale")].tap()
        let password = app.secureTextFields.firstMatch
        XCTAssertTrue(password.waitForExistence(timeout: 5))
        enter("fixture", into: password)
        app.buttons["password.connect"].tap()
        let alert = app.alerts[copy("连接 Mac 超时", "Connection Timed Out")]
        XCTAssertTrue(alert.waitForExistence(timeout: 5))
        XCTAssertTrue(alert.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", copy("两台设备的 Tailscale", "the same Tailscale network"))).firstMatch.exists)
        attachScreenshot("After Timeout")
        alert.buttons[copy("好", "OK")].tap()
        XCTAssertTrue(app.buttons[copy("hosts.saved.工作室 Mac", "hosts.saved.Studio Mac")].isHittable)
    }

    func testConnectPasswordCanBeRememberedAcrossLaunches() {
        let app = XCUIApplication()
        app.launchArguments = ["-ui-fixture", "hosts"]
        app.launchEnvironment["POCKETSCREEN_UI_PROFILE_STORE"] = UUID().uuidString
        launch(app)
        let host = app.buttons[copy("hosts.saved.工作室 Mac", "hosts.saved.Studio Mac")]
        let connect = app.buttons["password.connect"]
        let field = app.secureTextFields["password.field"]
        let remember = app.switches["password.remember"]
        let canvas = app.otherElements["remote.canvas"]
        XCTAssertTrue(host.waitForExistence(timeout: 5))
        host.tap()
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        XCTAssertEqual(remember.label, copy("记住密码", "Remember Password"))
        XCTAssertEqual(remember.value as? String, "0")
        XCTAssertEqual(app.staticTexts["password.explanation"].label,
                       copy("使用平时登录这台 Mac 的密码，以验证 macOS 屏幕共享连接。",
                            "Screen Sharing uses the password you normally enter to sign in to your Mac."))
        attachScreenshot("After Password")
        turnOn(remember)
        enter("fixture", into: field)
        // Wait for SwiftUI to commit the secure field and enable the
        // confirmation item after the keyboard changes the sheet detent.
        XCTAssertTrue(connect.wait(for: \.isEnabled, toEqual: true, timeout: 5))
        XCTAssertTrue(connect.wait(for: \.isHittable, toEqual: true, timeout: 5))
        connect.tap()
        XCTAssertTrue(canvas.waitForExistence(timeout: 5))
        disconnectFromControls(app)
        XCTAssertTrue(host.waitForExistence(timeout: 5))

        app.terminate()
        launch(app)
        host.tap()
        XCTAssertTrue(canvas.waitForExistence(timeout: 5))
        XCTAssertFalse(field.exists)
        disconnectFromControls(app)
        let manage = app.buttons[copy("管理工作室 Mac", "Manage Studio Mac")]
        XCTAssertTrue(manage.waitForExistence(timeout: 5))
        manage.tap()
        app.buttons[copy("移除", "Remove")].tap()
        let alert = app.alerts.firstMatch
        XCTAssertTrue(alert.waitForExistence(timeout: 5))
        alert.buttons[copy("移除并忘记密码", "Remove and Forget Password")].tap()
        XCTAssertTrue(app.buttons[copy("添加第一台 Mac", "Add Your First Mac")].waitForExistence(timeout: 5))
    }

    func testPhysical5KGuidanceAndToolbarTargets() {
        let app = XCUIApplication()
        app.launchArguments = ["-ui-fixture", "desktop", "-video-fixture", "-display-fixture", "5k"]
        launch(app)
        openControls(app)
        let status = app.buttons["remote.status"]
        XCTAssertTrue(status.waitForExistence(timeout: 5))
        let hide = app.buttons["remote.hide"]
        let buttons = [status, app.buttons["remote.audio"], app.buttons["remote.mode"], app.buttons["remote.keyboard"],
                       app.buttons["remote.unlock"], app.buttons[copy("更多操作", "More Actions")], hide]
        for button in buttons {
            XCTAssertTrue(button.isHittable)
            XCTAssertGreaterThanOrEqual(button.frame.width, 44)
            XCTAssertGreaterThanOrEqual(button.frame.height, 44)
        }
        hide.tap()
        XCTAssertFalse(app.buttons["remote.keyboard"].exists)
        attachScreenshot("Collapsed Controls")
        openControls(app)
        XCTAssertTrue(app.buttons["remote.keyboard"].isHittable)
        status.tap()
        let hint = app.staticTexts["details.largeDisplay"]
        reveal(hint, in: app)
        XCTAssertTrue(hint.label.contains("30 fps") && hint.label.contains("60 fps") && hint.label.contains("2× Retina"))
        XCTAssertTrue(hint.label.contains(copy("省流稳定", "Data Saver (Constrained)")))
        attachScreenshot("5K Guidance")
    }

    func testMacAudioToggleAndBitrateSettings() {
        let app = XCUIApplication()
        app.launchArguments = ["-ui-fixture", "desktop", "-video-fixture", "-match-fixture", "-audio-fixture", "mutedRouteLost"]
        launch(app)
        openControls(app)
        let audio = app.buttons["remote.audio"]
        XCTAssertTrue(audio.waitForExistence(timeout: 5))
        XCTAssertEqual(audio.label, copy("播放 Mac 音频", "Play Mac Audio"))
        audio.tap()
        XCTAssertEqual(audio.value as? String, copy("正在播放", "Playing"))
        let notice = app.staticTexts["remote.notice"]
        XCTAssertEqual(notice.label, copy("Mac 音频已开启", "Mac audio on"))
        attachScreenshot("Audio On")
        audio.tap()
        XCTAssertEqual(audio.value as? String, copy("已静音", "Muted"))
        XCTAssertEqual(notice.label, copy("Mac 音频已静音", "Mac audio muted"))
        XCTAssertFalse(app.keyboards.firstMatch.exists)
        attachScreenshot("Audio")
        XCTAssertTrue(notice.waitForNonExistence(timeout: 4))
        app.buttons["remote.status"].tap()
        XCTAssertTrue(app.navigationBars[copy("画面与连接", "Display & Connection")].waitForExistence(timeout: 5))
        let bitrate = app.buttons["details.bitrate"]
        reveal(bitrate, in: app)
        XCTAssertTrue(bitrate.exists)
        attachScreenshot("Bitrate")
    }

    func testStandardAudioExplainsWhyItCannotPlay() {
        let app = XCUIApplication()
        app.launchArguments = ["-ui-fixture", "desktop"]
        launch(app)
        openControls(app)
        let audio = app.buttons["remote.audio"]
        XCTAssertTrue(audio.waitForExistence(timeout: 5))
        audio.tap()
        let notice = app.staticTexts["remote.notice"]
        XCTAssertEqual(notice.label, copy("标准模式下无法播放 Mac 音频。", "Audio is unavailable in Standard mode."))
        attachScreenshot("Audio Standard")
        audio.tap()
        XCTAssertEqual(notice.label, audio.value as? String)
    }

    func testAudioAndHardwareFocusReturnAfterDisplayChange() {
        let app = XCUIApplication()
        app.launchArguments = ["-ui-fixture", "desktop", "-video-fixture", "-audio-fixture", "routeLost"]
        launch(app)
        openControls(app)
        let audio = app.buttons["remote.audio"]
        XCTAssertTrue(audio.waitForExistence(timeout: 5))
        XCTAssertEqual(audio.label, copy("恢复播放 Mac 音频", "Resume Mac Audio"))
        audio.tap()
        XCTAssertEqual(audio.value as? String, copy("正在播放", "Playing"))
        app.buttons["remote.status"].tap()
        app.buttons["details.sizing"].tap()
        app.buttons[copy("物理原屏", "Use Mac Display Size")].tap()
        app.buttons["details.apply"].tap()
        app.buttons[copy("完成", "Done")].tap()
        XCTAssertFalse(app.buttons["remote.reconnect"].exists)
        XCTAssertFalse(app.buttons["remote.back"].exists)
        attachScreenshot("Display Handoff")
        let highPerformance = copy("高性能", "High Performance")
        openControls(app)
        XCTAssertTrue(app.buttons["remote.status"].wait(for: \.label, toEqual: highPerformance, timeout: 6))
        XCTAssertEqual(audio.value as? String, copy("正在播放", "Playing"))
        app.typeKey("r", modifierFlags: [])
        waitForEvent("down:72 up:72", in: app)
        XCTAssertFalse(app.keyboards.firstMatch.exists)
    }

    func testStandaloneShortcutsRotateAndReleaseLockedModifierOnClose() {
        let app = XCUIApplication()
        app.launchArguments = ["-ui-fixture", "desktop", "-video-fixture", "-match-fixture"]
        launch(app)
        let canvas = app.otherElements["remote.canvas"]
        XCTAssertTrue(canvas.waitForExistence(timeout: 5))
        let original = canvas.value as? String
        control("more", in: app)
        app.buttons[copy("快捷键", "Shortcuts")].tap()
        let close = app.buttons["key.close"]
        XCTAssertTrue(close.waitForExistence(timeout: 5))
        XCTAssertTrue(close.isHittable)
        XCTAssertEqual(canvas.value as? String, original)
        let command = app.buttons["key.modifier.Command"]
        command.doubleTap()
        waitForEvent("down:ffeb", in: app)
        XCTAssertEqual(command.value as? String, copy("已锁定", "Locked"))
        attachScreenshot("Shortcuts Locked")
        XCUIDevice.shared.orientation = .landscapeLeft
        XCTAssertTrue(close.wait(for: \.isHittable, toEqual: true, timeout: 5))
        XCTAssertFalse(app.keyboards.firstMatch.exists)
        let escape = app.buttons["key.ff1b"]
        XCTAssertEqual(command.frame.midY, escape.frame.midY, accuracy: 1)
        XCTAssertLessThanOrEqual(close.frame.maxY, canvas.frame.maxY + 1)
        attachScreenshot("Shortcuts Landscape")
        close.tap()
        waitForEvent("up:ffeb", in: app)
        XCTAssertFalse(close.exists)
        app.typeKey("k", modifierFlags: [])
        waitForEvent("down:6b up:6b", in: app)
    }

    func testUnlockCardDismissalRemembersEpisode() {
        let app = XCUIApplication()
        app.launchArguments = ["-ui-fixture", "desktop", "-lock-fixture", "reported", "-auth-fixture", "cancelled"]
        launch(app)
        let unlock = app.buttons["unlock.primary"]
        XCTAssertTrue(unlock.waitForExistence(timeout: 5))
        XCTAssertEqual(unlock.label, copy("使用面容 ID 一键解锁", "Unlock with Face ID"))
        XCTAssertFalse(eventLog(app).contains("auth"))
        attachScreenshot("Locked")
        openControls(app)
        app.buttons["remote.audio"].tap()
        XCTAssertEqual(app.staticTexts["remote.notice"].label,
                       copy("解锁 Mac 后可恢复播放。", "Audio can resume when your Mac is unlocked."))
        attachScreenshot("Audio Locked")
        app.buttons["remote.hide"].tap()
        unlock.tap()
        waitForEvent("auth", in: app)
        XCTAssertFalse(eventLog(app).contains("fill"))
        app.buttons["unlock.dismiss"].tap()
        XCTAssertFalse(unlock.exists)
        control("unlock", in: app)
        XCTAssertTrue(app.buttons["unlock.wake"].exists)
        control("unlock", in: app)
        XCTAssertFalse(unlock.exists)
    }

    func testDisconnectedDesktopOffersSamePageReconnect() {
        let app = XCUIApplication()
        app.launchArguments = ["-ui-fixture", "desktop", "-disconnect-fixture", "recover"]
        launch(app)
        control("more", in: app)
        let trigger = app.buttons["fixture.disconnect"]
        XCTAssertTrue(trigger.waitForExistence(timeout: 5))
        trigger.tap()
        let reconnect = app.buttons["remote.reconnect"]
        XCTAssertTrue(reconnect.waitForExistence(timeout: 5))
        attachScreenshot("Disconnected")
        reconnect.tap()
        openControls(app)
        XCTAssertTrue(app.buttons["remote.keyboard"].waitForExistence(timeout: 5))
        XCTAssertFalse(reconnect.exists)
        XCTAssertFalse(app.keyboards.firstMatch.exists)
    }

    func testSystemPasteControlSendsOnlyAfterExplicitTap() {
        let app = XCUIApplication()
        app.launchArguments = ["-ui-fixture", "desktop", "-clipboard-fixture", "verified"]
        launch(app)
        XCTAssertFalse(app.alerts.firstMatch.exists)
        XCTAssertFalse(eventLog(app).contains("clipboard:send"))
        control("more", in: app)
        app.buttons["fixture.prepareClipboard"].tap()
        app.buttons["key.groups"].tap()
        app.buttons["key.group.clipboard"].tap()
        let paste = app.buttons["clipboard.paste"]
        XCTAssertTrue(paste.waitForExistence(timeout: 5))
        XCTAssertFalse(eventLog(app).contains("clipboard:send"))
        XCTAssertFalse(app.alerts.firstMatch.exists)
        attachScreenshot("Clipboard")
        XCTAssertTrue(paste.isHittable)
        XCTAssertGreaterThanOrEqual(paste.frame.width, 44)
        XCTAssertGreaterThanOrEqual(paste.frame.height, 44)
        paste.tap()
        waitForEvent("clipboard:send down:ffeb down:76 up:76 up:ffeb", in: app)
        let notice = app.staticTexts["remote.notice"]
        XCTAssertEqual(notice.label, copy("已向 Mac 发送粘贴指令", "Paste sent to Mac"))
        attachScreenshot("Clipboard Paste")
        let send = app.buttons["clipboard.send"]
        XCTAssertTrue(send.isHittable)
        send.tap()
        XCTAssertEqual(notice.label, copy("已发送到 Mac", "Sent to Mac"))
        XCTAssertEqual(eventLog(app).components(separatedBy: "down:76").count, 2)
        let get = app.buttons["clipboard.get"]
        if !get.isHittable { send.swipeLeft() }
        get.tap()
        XCTAssertTrue(notice.wait(for: \.label, toEqual: copy("已复制 Mac 剪贴板", "Mac clipboard copied"), timeout: 2))
        XCTAssertFalse(notice.label.contains("Synthetic"))
        attachScreenshot("Clipboard Get")
        XCTAssertFalse(app.alerts.firstMatch.exists)
    }

    func testSuccessfulUnlockTapsRecognizedFieldOnceAndSendsOneReturn() {
        let app = XCUIApplication()
        app.launchArguments = ["-ui-fixture", "desktop", "-lock-fixture", "reported", "-auth-fixture", "success"]
        launch(app)
        let primary = app.buttons["unlock.primary"]
        XCTAssertTrue(primary.waitForExistence(timeout: 5))
        XCTAssertFalse(eventLog(app).contains("auth"))
        primary.tap()
        waitForEvent("down:41 up:41 down:21 up:21 down:ff0d up:ff0d", in: app)
        let events = eventLog(app)
        XCTAssertNotNil(events.range(of: #"auth fill wake pointer:0:[^ ]+ pointer:1:[^ ]+ pointer:0:[^ ]+ down:41"#,
                                     options: .regularExpression))
        XCTAssertEqual(events.components(separatedBy: "down:ff0d").count, 2)
        attachScreenshot("Unlock Verification")
    }

    func testAutoKeyboardScrollAndWindowDrag() {
        let app = XCUIApplication()
        app.launchArguments = ["-ui-fixture", "desktop", "-video-fixture", "-match-fixture", "-finder-fixture"]
        launch(app)
        let canvas = app.otherElements["remote.canvas"]
        XCTAssertTrue(canvas.waitForExistence(timeout: 5))
        XCUIDevice.shared.orientation = .landscapeLeft
        waitForLandscape(app)
        let initial = canvas.frame
        let keyboard = app.buttons["floating.close"]
        let field = canvas.coordinate(withNormalizedOffset: CGVector(dx: 0.7, dy: 0.25))
        canvas.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.14)).tap()
        XCTAssertFalse(keyboard.exists)
        field.tap()
        XCTAssertTrue(keyboard.waitForExistence(timeout: 4))
        XCTAssertEqual(canvas.frame, initial)
        for letter in "mac" { app.buttons["floating.key.\(letter)"].tap() }
        waitForEvent("down:6d up:6d down:61 up:61 down:63 up:63", in: app)
        attachScreenshot("Touch Search")
        keyboard.tap()
        let file = canvas.coordinate(withNormalizedOffset: CGVector(dx: 0.56, dy: 0.59))
        file.press(forDuration: 0.03, thenDragTo: file.withOffset(CGVector(dx: 0, dy: -98)),
                   withVelocity: .fast, thenHoldForDuration: 0)
        waitForEvent("scroll:", in: app)
        XCTAssertFalse(keyboard.exists)
        attachScreenshot("Touch Scroll")
        let title = canvas.coordinate(withNormalizedOffset: CGVector(dx: 0.45, dy: 0.25))
        title.press(forDuration: 0.34, thenDragTo: title.withOffset(CGVector(dx: 54, dy: 51)))
        let events = eventLog(app).split(separator: " ")
        XCTAssertTrue(events.last?.hasPrefix("pointer:0:") == true)
        XCTAssertGreaterThan(events.filter { $0.hasPrefix("pointer:1:") }.count, 4)
        XCTAssertFalse(keyboard.exists)
        attachScreenshot("Touch Drag")
    }

    func testDirectClicksRetargetTypingWhileFloatingKeyboardRemainsOpen() throws {
        let app = XCUIApplication()
        app.launchArguments = ["-ui-fixture", "desktop", "-match-fixture", "-video-fixture", "-finder-fixture", "-focus-fixture"]
        launch(app)
        let canvas = app.otherElements["remote.canvas"]
        XCTAssertTrue(canvas.waitForExistence(timeout: 5))
        XCUIDevice.shared.orientation = .landscapeLeft
        waitForLandscape(app)
        let geometry = canvas.frame
        let resolution = try XCTUnwrap(canvas.value as? String)
        let width = try XCTUnwrap(Double(resolution.components(separatedBy: " × ")[0]))
        control("keyboard", in: app)
        let close = app.buttons["floating.close"]
        XCTAssertTrue(close.wait(for: \.isHittable, toEqual: true, timeout: 5))

        // Check the field contents independently of the visible focus ring.
        let search = canvas.coordinate(withNormalizedOffset: CGVector(dx: 0.70, dy: 0.25))
        let other = canvas.coordinate(withNormalizedOffset: CGVector(dx: 0.30, dy: 0.25))
        search.tap()
        app.buttons["floating.key.a"].tap()
        other.tap()
        app.buttons["floating.key.b"].tap()
        search.tap()
        app.buttons["floating.language"].tap()
        for letter in "nihao" { app.buttons["floating.key.\(letter)"].tap() }
        let first = app.buttons["floating.candidate.0"]
        XCTAssertTrue(first.waitForExistence(timeout: 4))
        XCTAssertEqual(first.label, "你好")
        first.tap()
        let greeting = "down:1004f60 up:1004f60 down:100597d up:100597d"
        waitForEvent(greeting, in: app)
        attachScreenshot("Touch Retarget")

        let log = eventLog(app)
        let targets = log.split(separator: " ").filter { $0.hasPrefix("pointer:1:") }
            .map { String($0.dropFirst("pointer:1:".count)) }
        guard targets.count == 3 else { return XCTFail("Expected three direct clicks. \(log)") }
        let a = targets[0], b = targets[1]
        XCTAssertNotEqual(a, b)
        XCTAssertEqual(try XCTUnwrap(Double(a.components(separatedBy: ",")[0])), width * 0.70, accuracy: width * 0.02)
        XCTAssertEqual(try XCTUnwrap(Double(b.components(separatedBy: ",")[0])), width * 0.30, accuracy: width * 0.02)
        func click(_ point: String) -> String { "pointer:0:\(point) pointer:1:\(point) pointer:0:\(point)" }
        XCTAssertEqual(log, "\(click(a)) down:61 up:61 \(click(b)) down:62 up:62 \(click(a)) \(greeting) A:a你好 B:b")
        XCTAssertTrue(close.isHittable)
        XCTAssertEqual(canvas.frame, geometry)
        XCTAssertEqual(canvas.value as? String, resolution)
    }

    func testAutomaticKeyboardAvoidsFieldWithoutOverwritingDraggedPosition() {
        let app = XCUIApplication()
        app.launchArguments = ["-ui-fixture", "desktop", "-match-fixture", "-video-fixture", "-finder-fixture"]
        launch(app)
        let canvas = app.otherElements["remote.canvas"]
        XCTAssertTrue(canvas.waitForExistence(timeout: 5))
        XCUIDevice.shared.orientation = .landscapeLeft
        waitForLandscape(app)
        let initial = canvas.frame
        let field = canvas.coordinate(withNormalizedOffset: CGVector(dx: 0.70, dy: 0.25))
        let handle = app.descendants(matching: .any)["floating.drag"].firstMatch
        control("keyboard", in: app)
        XCTAssertTrue(handle.waitForExistence(timeout: 5))
        let grip = handle.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        grip.press(forDuration: 0.15, thenDragTo: canvas.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.12)))
        let parked = handle.frame.midY
        // XCUICoordinate.screenPoint is in portrait hardware coordinates.
        // Keep both measurements in the rotated application's frame.
        let fieldY = initial.minY + initial.height * 0.25
        XCTAssertLessThan(parked, fieldY)
        let close = app.buttons["floating.close"]
        close.tap()
        XCTAssertTrue(close.waitForNonExistence(timeout: 3))
        field.tap()
        XCTAssertTrue(close.waitForExistence(timeout: 4))
        XCTAssertGreaterThan(handle.frame.minY, fieldY + 18)
        XCTAssertEqual(canvas.frame, initial)
        close.tap()
        control("keyboard", in: app)
        XCTAssertTrue(handle.waitForExistence(timeout: 4))
        XCTAssertEqual(handle.frame.midY, parked, accuracy: 4)
        handle.doubleTap()
        XCTAssertGreaterThan(handle.frame.minY, fieldY + 18)
    }

    func testMovingHandleAndDisablingAutomaticKeyboardDoNotSendInput() {
        let app = XCUIApplication()
        app.launchArguments = ["-ui-fixture", "desktop", "-match-fixture", "-finder-fixture"]
        launch(app)
        let edge = app.buttons["remote.controls"]
        XCTAssertTrue(edge.waitForExistence(timeout: 6))
        let original = edge.frame.midY
        let start = edge.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        start.press(forDuration: 0.24, thenDragTo: start.withOffset(CGVector(dx: 0, dy: 85)))
        XCTAssertTrue(edge.isHittable)
        XCTAssertFalse(app.buttons["remote.status"].exists)
        XCTAssertEqual(edge.frame.midY, original + 85, accuracy: 10)
        control("automatic", in: app)
        XCTAssertFalse(app.buttons["remote.automatic"].isSelected)
        app.buttons["remote.hide"].tap()
        XCTAssertEqual(eventLog(app), "ready")
        let canvas = app.otherElements["remote.canvas"]
        canvas.coordinate(withNormalizedOffset: CGVector(dx: 0.70, dy: 0.25)).tap()
        waitForEvent("pointer:0:", in: app)
        XCTAssertFalse(app.buttons["floating.close"].exists)
        control("automatic", in: app)
        XCTAssertTrue(app.buttons["remote.automatic"].isSelected)
    }

    func testImmersiveControlsAndMacDesktopShortcuts() {
        let app = XCUIApplication()
        app.launchArguments = ["-ui-fixture", "desktop", "-match-fixture", "-video-fixture", "-finder-fixture"]
        launch(app)
        let canvas = app.otherElements["remote.canvas"]
        XCTAssertTrue(canvas.waitForExistence(timeout: 5))
        XCTAssertEqual(canvas.frame.height, app.frame.height, accuracy: 1)
        XCTAssertEqual(canvas.frame.width, app.frame.width, accuracy: 1)
        XCTAssertFalse(app.buttons["remote.status"].exists)
        canvas.tap(withNumberOfTaps: 1, numberOfTouches: 3)
        XCTAssertTrue(app.buttons["remote.status"].waitForExistence(timeout: 4))
        attachScreenshot("Touch Controls")
        XCTAssertEqual(eventLog(app), "ready")
        app.buttons["remote.mission"].tap()
        waitForEvent("down:ffe3 down:ff52 up:ff52 up:ffe3", in: app)
        for (button, arrow) in [("previous", "ff51"), ("next", "ff53")] {
            control(button, in: app)
            waitForEvent("down:ffe3 down:\(arrow) up:\(arrow) up:ffe3", in: app)
        }
        XCTAssertFalse(eventLog(app).contains("pointer:"))
        XCTAssertFalse(app.buttons["remote.status"].exists)
    }

    func testFloatingKeyboardDragChineseShortcutAndRotation() {
        let app = XCUIApplication()
        app.launchArguments = ["-ui-fixture", "desktop", "-match-fixture", "-video-fixture", "-finder-fixture"]
        launch(app)
        let canvas = app.otherElements["remote.canvas"]
        XCTAssertTrue(canvas.waitForExistence(timeout: 5))
        XCUIDevice.shared.orientation = .landscapeLeft
        waitForLandscape(app)
        let geometry = canvas.frame
        let resolution = canvas.value as? String
        attachScreenshot("Touch Desktop")
        control("keyboard", in: app)
        let handle = app.descendants(matching: .any)["floating.drag"].firstMatch
        XCTAssertTrue(handle.waitForExistence(timeout: 5))
        XCTAssertFalse(app.keyboards.firstMatch.exists)
        XCTAssertEqual(canvas.frame, geometry)
        XCTAssertEqual(canvas.value as? String, resolution)
        attachScreenshot("Touch Keyboard")
        let initial = handle.frame.midY
        let grip = handle.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        grip.press(forDuration: 0.15, thenDragTo: grip.withOffset(CGVector(dx: -88, dy: -120)))
        XCTAssertLessThan(handle.frame.midY, initial - 65)
        XCTAssertEqual(eventLog(app), "ready")
        app.buttons["floating.modifier.Command"].tap()
        app.buttons["floating.key.a"].tap()
        waitForEvent("down:ffeb down:61 up:61 up:ffeb", in: app)
        let prior = eventLog(app)
        app.buttons["floating.modifier.Command"].tap()
        app.buttons["floating.language"].tap()
        app.buttons["floating.key.n"].tap()
        app.buttons["floating.delete"].press(forDuration: 0.9)
        XCTAssertEqual(eventLog(app), prior)
        for letter in "nihao" { app.buttons["floating.key.\(letter)"].tap() }
        let first = app.buttons["floating.candidate.0"]
        XCTAssertTrue(first.waitForExistence(timeout: 4))
        XCTAssertEqual(first.label, "你好")
        XCTAssertEqual(eventLog(app), prior)
        attachScreenshot("Touch Pinyin")
        first.tap()
        waitForEvent("down:1004f60 up:1004f60 down:100597d up:100597d", in: app)
        XCUIDevice.shared.orientation = .portrait
        let close = app.buttons["floating.close"]
        XCTAssertTrue(close.wait(for: \.isHittable, toEqual: true, timeout: 5))
        XCTAssertTrue(app.frame.contains(close.frame))
        XCTAssertEqual(canvas.frame.height, app.frame.height, accuracy: 1)
        attachScreenshot("Touch Portrait")
        close.tap()
        XCTAssertTrue(close.waitForNonExistence(timeout: 3))
    }

    private func waitForLandscape(_ app: XCUIApplication) {
        let canvas = app.otherElements["remote.canvas"]
        let settled = NSPredicate { _, _ in
            canvas.frame.width > canvas.frame.height && abs(canvas.frame.width - app.frame.width) < 1
        }
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: settled, object: nil)],
                                      timeout: 6), .completed)
    }

    private var testLanguage: String {
        let override = ProcessInfo.processInfo.environment["POCKETSCREEN_TEST_LANGUAGE"]
        if let override, ["en", "zh-Hans"].contains(override) { return override }
        return Locale.preferredLanguages.first?.hasPrefix("zh-Hans") == true ? "zh-Hans" : "en"
    }

    private func copy(_ chinese: String, _ english: String) -> String {
        testLanguage == "en" ? english : chinese
    }

    private func launch(_ app: XCUIApplication) {
        if !app.launchArguments.contains("-AppleLanguages") {
            app.launchArguments += ["-AppleLanguages", "(\(testLanguage))",
                                    "-AppleLocale", copy("zh_CN", "en_US")]
        }
        app.launch()
    }

    private func assertFocus(_ field: XCUIElement) {
        let focus = XCTNSPredicateExpectation(predicate: NSPredicate(format: "hasKeyboardFocus == true"), object: field)
        XCTAssertEqual(XCTWaiter.wait(for: [focus], timeout: 5), .completed)
    }

    private func turnOn(_ toggle: XCUIElement) {
        for x in [0.97, 0.93, 0.88, 0.5] {
            if toggle.value as? String == "1" { return }
            toggle.coordinate(withNormalizedOffset: CGVector(dx: x, dy: 0.5)).tap()
        }
        XCTAssertEqual(toggle.value as? String, "1")
    }

    private func enter(_ value: String, into field: XCUIElement) {
        field.tap()
        field.typeText(value)
    }

    private func setSimulatorKeyboardMinimization(enabled: Bool) {
        #if targetEnvironment(simulator)
        // A hosted test can inherit a virtual hardware keyboard from a previous typing test.
        let sharedInstance = NSSelectorFromString("sharedInstance")
        let minimize = NSSelectorFromString("setAutomaticMinimizationEnabled:")
        guard let type = NSClassFromString("UIKeyboardImpl") as? NSObject.Type,
              type.responds(to: sharedInstance),
              let keyboard = type.perform(sharedInstance)?.takeUnretainedValue() as? NSObject,
              keyboard.responds(to: minimize) else { return }
        typealias SetOption = @convention(c) (NSObject, Selector, Bool) -> Void
        let setOption = unsafeBitCast(keyboard.method(for: minimize), to: SetOption.self)
        setOption(keyboard, minimize, enabled)
        #endif
    }

    private func detailValue(_ id: String, in app: XCUIApplication) -> String? {
        app.descendants(matching: .any)["details.\(id)"].firstMatch.value as? String
    }

    private func openControls(_ app: XCUIApplication) {
        let edge = app.buttons["remote.controls"]
        XCTAssertTrue(edge.waitForExistence(timeout: 6))
        edge.tap()
        XCTAssertTrue(app.buttons["remote.status"].waitForExistence(timeout: 4))
    }

    private func control(_ name: String, in app: XCUIApplication) {
        openControls(app)
        app.buttons["remote.\(name)"].tap()
    }

    private func openSystemKeyboard(_ app: XCUIApplication) {
        control("keyboard", in: app)
        let system = app.buttons["floating.system"]
        XCTAssertTrue(system.waitForExistence(timeout: 4))
        system.tap()
    }

    private func disconnectFromControls(_ app: XCUIApplication) {
        control("more", in: app)
        app.buttons[copy("断开连接", "Disconnect")].tap()
    }

    private func reveal(_ element: XCUIElement, in app: XCUIApplication, up: Bool = true) {
        func canTap() -> Bool {
            guard element.exists, !element.frame.isEmpty, app.frame.intersects(element.frame) else { return false }
            return element.isHittable
        }
        for _ in 0..<5 where !canTap() {
            if up { app.swipeUp(velocity: .slow) }
            else { app.swipeDown(velocity: .slow) }
        }
        XCTAssertTrue(canTap(), "\(element) was outside the visible form")
    }

    private func openStudioEditor(_ app: XCUIApplication) {
        let manage = app.buttons[copy("管理工作室 Mac", "Manage Studio Mac")]
        XCTAssertTrue(manage.waitForExistence(timeout: 5))
        manage.tap()
        app.buttons[copy("编辑 Mac", "Edit Mac")].tap()
        XCTAssertTrue(app.navigationBars[copy("编辑 Mac", "Edit Mac")].waitForExistence(timeout: 5))
    }

    private func dismissKeyboardIntroduction(_ app: XCUIApplication) {
        let introduction = app.staticTexts.matching(NSPredicate(format:
            "label CONTAINS[c] %@ OR label CONTAINS %@", "sliding your finger", "滑动")).firstMatch
        let next = app.buttons.matching(NSPredicate(format: "label IN %@", ["Continue", "继续"])).firstMatch
        if introduction.waitForExistence(timeout: 2), next.waitForExistence(timeout: 2) { next.tap() }
    }

    private func assertKeyboardLayout(_ app: XCUIApplication, canvas: XCUIElement) {
        let escape = app.buttons["key.ff1b"]
        XCTAssertEqual(canvas.frame.height, app.frame.height, accuracy: 1)
        XCTAssertGreaterThan(canvas.frame.height, 0)
        XCTAssertEqual(canvas.frame.width, app.frame.width, accuracy: 1)
        let shift = app.buttons["key.modifier.Shift"]
        XCTAssertGreaterThanOrEqual(canvas.frame.maxY, max(shift.frame.maxY, escape.frame.maxY) - 1)
        let q = app.keyboards.keys["q"]
        if q.exists {
            XCTAssertLessThanOrEqual(max(shift.frame.maxY, escape.frame.maxY), q.frame.minY + 1)
        }
        XCTAssertTrue(escape.isHittable, "Escape \(escape.frame), Shift \(shift.frame), canvas \(canvas.frame), keyboard \(app.keyboards.firstMatch.frame)")
    }

    private func eventLog(_ app: XCUIApplication) -> String {
        app.staticTexts["fixture.events"].label
    }

    private func waitForEvent(_ event: String, in app: XCUIApplication) {
        expectation(for: NSPredicate(format: "label CONTAINS %@", event), evaluatedWith: app.staticTexts["fixture.events"])
        waitForExpectations(timeout: 5)
    }

    private func attachScreenshot(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        let device = UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone"
        let orientation = XCUIDevice.shared.orientation.isLandscape ? "landscape" : "portrait"
        attachment.name = "\(device)-\(testLanguage)-\(orientation)-\(name)"
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
