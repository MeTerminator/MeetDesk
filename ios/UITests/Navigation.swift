import XCTest

final class Navigation: XCTestCase {
  @MainActor func testControllerFlow() throws {
    try runFlow(terminalKeyboard: false)
  }
  @MainActor func testTerminalKeyboard() throws {
    try runFlow(terminalKeyboard: true)
  }
  @MainActor func testClientLock() throws {
    try runFlow(terminalKeyboard: false, clientLock: true)
  }
  @MainActor func testWirelessDisplay() throws {
    guard ProcessInfo.processInfo.environment["MEETDESK_WIRELESS"] == "1" else {
      throw XCTSkip("需要单独的无线副屏测试对端")
    }
    try runFlow(terminalKeyboard: false, wireless: true)
  }
  @MainActor private func runFlow(terminalKeyboard: Bool, clientLock: Bool = false,
    wireless: Bool = false) throws {
    #if targetEnvironment(simulator)
      guard ProcessInfo.processInfo.environment["SIMULATOR_DEVICE_NAME"] == "MDParityUITests" else {
        throw XCTSkip("仅在装有本地测试 CA 的临时 MDParityUITests 模拟器运行")
      }
      continueAfterFailure = false
      let app = XCUIApplication()
      app.launch()
      func tap(
        _ label: String, _ timeout: Double = 8, file: StaticString = #filePath, line: UInt = #line
      ) {
        let exact = app.buttons.matching(NSPredicate(format: "label == %@", label)).firstMatch
        let button =
          exact.exists
          ? exact : app.buttons.matching(NSPredicate(format: "label CONTAINS %@", label)).firstMatch
        XCTAssertTrue(
          button.exists || button.waitForExistence(timeout: timeout),
          "找不到 " + label + " " + String(app.debugDescription.prefix(2400)), file: file, line: line)
        button.tap()
      }
      func snap(_ name: String) {
        let path = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appending(
          path: "../../.build/ios/live-" + name + ".png")
        try? XCUIScreen.main.screenshot().pngRepresentation.write(to: path)
      }
      func select(_ id: String, file: StaticString = #filePath, line: UInt = #line) {
        let item = app.descendants(matching: .any).matching(identifier: id).firstMatch
        XCTAssertTrue(
          item.waitForExistence(timeout: 5), id + " " + String(app.debugDescription.suffix(2700)),
          file: file, line: line)
        item.tap()
      }
      let host = app.textFields.firstMatch
      XCTAssertTrue(host.waitForExistence(timeout: 8))
      if app.buttons["登录"].exists {
        func focusAfterRotation(_ field: XCUIElement, landscape: Bool) {
          let ready = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in
              (app.frame.width > app.frame.height) == landscape && field.isHittable
                && (field.frame.width > app.frame.height) == landscape
            }, object: field)
          XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 5), .completed)
          field.tap()
          XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
        }
        XCUIDevice.shared.orientation = .landscapeLeft
        let validation = app.staticTexts["请填写账号和密码"]
        let pass = app.secureTextFields.firstMatch
        for _ in 0..<2 {
          focusAfterRotation(pass, landscape: true)
          pass.typeText("\n")
          XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 5))
          XCTAssertTrue(validation.waitForExistence(timeout: 5))
          let visible = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in
              validation.isHittable && app.staticTexts["MeetDesk"].isHittable
                && validation.frame.maxY < host.frame.minY
            }, object: validation)
          XCTAssertEqual(XCTWaiter.wait(for: [visible], timeout: 5), .completed)
        }
        snap("login-validation")
        XCUIDevice.shared.orientation = .portrait
        focusAfterRotation(host, landscape: false)
        if (host.value as? String)?.hasPrefix("https") != true {
          host.typeText("https://127.0.0.1:43781")
        }
        let user = app.textFields.element(boundBy: 1)
        user.tap()
        if user.value as? String != "fixture" { user.typeText("fixture") }
        pass.tap()
        pass.typeText("fixture-test")
        tap("登录")
      }
      let search = app.textFields["查找设备名称或 ID"]
      XCTAssertTrue(search.waitForExistence(timeout: 14))
      // A fresh simulator can offer to save the synthetic login after navigation.
      let dismiss = app.buttons.matching(
        NSPredicate(format: "label IN %@", ["Not Now", "暂不", "以后再说"])
      ).firstMatch
      if dismiss.waitForExistence(timeout: 7) {
        // The system button can appear in the accessibility tree mid-animation.
        for _ in 0..<3 {
          if dismiss.exists && dismiss.isHittable { dismiss.tap() }
          let gone = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in !dismiss.exists }, object: dismiss)
          if XCTWaiter.wait(for: [gone], timeout: 2) == .completed { break }
        }
        XCTAssertFalse(dismiss.exists)
      }
      if wireless {
        XCTAssertTrue(app.staticTexts["无线副屏邀请"].waitForExistence(timeout: 12))
        XCTAssertTrue(app.staticTexts["Fixture Wireless"].exists)
        snap("wireless-invite")
        tap("拒绝")
        XCTAssertTrue(app.buttons["拒绝"].waitForNonExistence(timeout: 3))
        tap("接受并连接", 12)
        XCTAssertTrue(app.buttons["断开"].waitForExistence(timeout: 12))
        XCTAssertFalse(app.buttons["操作"].exists)
        XCTAssertFalse(app.buttons["键盘"].exists)
        snap("wireless-screen")
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        tap("断开")
        XCTAssertTrue(search.waitForExistence(timeout: 6))
        return
      }
      let canSearch = XCTNSPredicateExpectation(
        predicate: NSPredicate { _, _ in search.isHittable }, object: search)
      XCTAssertEqual(XCTWaiter.wait(for: [canSearch], timeout: 6), .completed)
      if clientLock {
        func enter(_ title: String, _ value: String) {
          let field = app.secureTextFields[title]
          XCTAssertTrue(field.waitForExistence(timeout: 6))
          field.tap()
          field.typeText(value)
        }
        func checkLocked() {
          XCTAssertTrue(app.buttons["立即解锁"].waitForExistence(timeout: 10))
          XCTAssertTrue(app.staticTexts["客户端已锁定"].exists)
          XCTAssertFalse(search.exists)
          XCTAssertFalse(app.buttons["我的"].exists)
          XCTAssertFalse(app.buttons["退出登录"].exists)
          XCTAssertFalse(app.buttons["登录"].exists)
          XCTAssertFalse(app.staticTexts["fixture"].exists)
          XCTAssertFalse(app.staticTexts["https://127.0.0.1:43781"].exists)
        }
        tap("我的")
        tap("锁定客户端")
        enter("新锁定密码", "fixture-only-1")
        enter("确认新锁定密码", "fixture-only-1\n")
        checkLocked()
        snap("client-locked")
        tap("立即解锁")
        tap("取消")
        checkLocked()
        app.terminate()
        app.launch()
        checkLocked()
        tap("立即解锁")
        enter("原账号密码", "fixture-test")
        enter("客户端锁定密码", "fixture-only-1\n")
        XCTAssertTrue(search.waitForExistence(timeout: 12))
        tap("我的")
        tap("锁定客户端")
        XCTAssertFalse(app.secureTextFields["新锁定密码"].exists)
        tap("确认锁定")
        checkLocked()
        tap("立即解锁")
        enter("客户端锁定密码", "fixture-only-1\n")
        XCTAssertTrue(search.waitForExistence(timeout: 12))
        tap("我的")
        tap("退出登录")
        XCTAssertTrue(app.buttons["登录"].waitForExistence(timeout: 6))
        return
      }
      if terminalKeyboard {
        tap("Fixture", 14)
        let locked = app.staticTexts["Fixture Windows"].exists
        tap("终端")
        if locked {
          let password = app.secureTextFields["Windows 登录密码"]
          XCTAssertTrue(password.waitForExistence(timeout: 12))
          XCTAssertFalse(app.buttons["验证并进入终端"].isEnabled)
          password.tap()
          password.typeText("fixture-local-only\n")
          tap("验证并进入终端")
        }
        let keyboard = app.keyboards.firstMatch
        let connected = app.buttons["保留会话并断开"]
        XCTAssertTrue(connected.waitForExistence(timeout: 15))
        XCTAssertTrue(keyboard.waitForNonExistence(timeout: 3))
        // The controller test can leave the renamed second shell selected.
        // Wait for its PID before reading the restored title.
        XCTAssertTrue(app.staticTexts["已连接 · PID 42"].waitForExistence(timeout: 5))
        let current = app.buttons.matching(
          NSPredicate(format: "label == %@ OR label CONTAINS %@", "会话 1", "qa")
        ).firstMatch
        XCTAssertTrue(current.waitForExistence(timeout: 5))
        let original = current.label
        let created = original == "会话 1" ? "会话 2" : "会话 3"
        current.tap()
        tap("新建会话")
        XCTAssertTrue(app.buttons[created].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["已连接 · PID 42"].waitForExistence(timeout: 5))
        XCTAssertTrue(keyboard.waitForNonExistence(timeout: 3))
        snap("terminal-touch")
        app.webViews.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.4)).tap()
        XCTAssertTrue(keyboard.waitForExistence(timeout: 5))
        snap("terminal-keyboard")
        tap(created)
        tap(original)
        XCTAssertTrue(app.buttons[original].waitForExistence(timeout: 5))
        snap("terminal-switch")
        XCTAssertTrue(keyboard.waitForNonExistence(timeout: 5))
        tap("保留会话并断开")
        tap("返回")
        tap("我的")
        tap("退出登录")
        XCTAssertTrue(app.buttons["登录"].waitForExistence(timeout: 6))
        return
      }
      search.tap()
      search.typeText("nomatchzzz")
      tap("清除搜索")
      search.typeText("fix")
      let online = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "在线设备 · ")).firstMatch
      XCTAssertTrue(online.waitForExistence(timeout: 10))
      XCTAssertEqual(online.label, "在线设备 · 1")
      XCTAssertEqual(online.value as? String, "已展开")
      online.tap()
      XCTAssertEqual(online.value as? String, "已收起")
      search.tap()
      search.typeText("\n")
      XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
      XCTAssertEqual(online.value as? String, "已收起")
      search.typeText("t")
      XCTAssertEqual(search.value as? String, "fixt")
      XCTAssertEqual(online.value as? String, "已展开")
      tap("Fixture", 14)
      tap("返回")
      XCTAssertTrue(search.waitForExistence(timeout: 5))
      XCTAssertEqual(search.value as? String, "fixt")
      XCTAssertTrue(app.buttons["我的"].isHittable)
      tap("我的")
      XCTAssertTrue(app.buttons["画质"].waitForExistence(timeout: 5))
      XCTAssertFalse(search.exists && search.isHittable)
      tap("我的设备")
      XCTAssertEqual(search.value as? String, "fixt")
      tap("清空设备搜索")
      tap("Fixture", 14)
      if app.staticTexts["Fixture Windows"].exists {
        defer { XCUIDevice.shared.orientation = .portrait }
        tap("编辑快速启动")
        tap("任务管理器")
        XCTAssertTrue(app.buttons["任务管理器"].isSelected)
        tap("保存")
        tap("从主机添加应用")
        let filter = app.textFields["搜索主机应用"]
        XCTAssertTrue(filter.waitForExistence(timeout: 12))
        XCUIDevice.shared.orientation = .landscapeLeft
        let rotated = XCTNSPredicateExpectation(
          predicate: NSPredicate { _, _ in
            filter.isHittable && filter.frame.width > 450
          }, object: filter)
        XCTAssertEqual(XCTWaiter.wait(for: [rotated], timeout: 6), .completed)
        filter.tap()
        snap("pin-focused")
        filter.typeText("beta")
        snap("pin-compact")
        XCTAssertTrue(app.buttons["Beta Viewer"].isHittable)
        tap("Beta Viewer")
        XCTAssertTrue(app.buttons["Beta Viewer"].isSelected)
        filter.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 4) + "alpha")
        tap("Alpha Editor")
        tap("保存")
        XCUIDevice.shared.orientation = .portrait
        XCTAssertTrue(app.buttons["Beta Viewer"].waitForExistence(timeout: 5))
        XCTAssertLessThan(app.buttons["任务管理器"].frame.minY, app.buttons["Alpha Editor"].frame.minY)
        XCTAssertLessThan(app.buttons["Alpha Editor"].frame.minY, app.buttons["Beta Viewer"].frame.minY)
        tap("从主机添加应用")
        XCTAssertTrue(filter.waitForExistence(timeout: 12))
        let beta = app.buttons["windows.catalog." + String(format: "%064x", 2)]
        let alpha = app.buttons["windows.catalog." + String(format: "%064x", 1)]
        XCTAssertTrue(beta.isSelected)
        XCTAssertTrue(alpha.isSelected)
        beta.tap()
        tap("取消")
        XCTAssertTrue(filter.waitForNonExistence(timeout: 5))
        tap("Beta Viewer")
        let desktop = app.descendants(matching: .any)["remote.canvas"]
        XCTAssertTrue(desktop.waitForExistence(timeout: 15))
        let unlock = app.buttons["desktop.unlock"]
        XCTAssertTrue(unlock.waitForExistence(timeout: 5))
        XCTAssertTrue(unlock.isHittable)
        unlock.tap()
        XCTAssertTrue(app.secureTextFields["Windows 登录密码"].waitForExistence(timeout: 5))
        tap("返回")
        let pointer = app.buttons["desktop.toolbar.pointer"]
        XCTAssertTrue(pointer.waitForExistence(timeout: 5))
        let hint = app.staticTexts["desktop.pointer.hint"]
        let editor = app.buttons["编辑快捷栏"]
        if pointer.label != "屏幕触控" { pointer.tap() }
        desktop.pinch(withScale: 2.1, velocity: 1.8)
        let zoomButton = app.buttons["remote.fit"]
        XCTAssertTrue(zoomButton.waitForExistence(timeout: 4))
        let zoomBeforeToggle = zoomButton.label
        tap("操作")
        XCTAssertTrue(editor.waitForExistence(timeout: 4))
        let activeMode = app.buttons.matching(NSPredicate(
          format: "label == %@ AND identifier != %@", "屏幕触控", "desktop.toolbar.pointer"
        )).firstMatch
        XCTAssertTrue(activeMode.waitForExistence(timeout: 4))
        XCTAssertTrue(activeMode.isSelected)
        activeMode.tap()
        XCTAssertTrue(editor.exists)
        tap("鼠标指针")
        XCTAssertTrue(hint.waitForExistence(timeout: 2))
        XCTAssertEqual(hint.label, "单指移动指针，双指滚动")
        XCTAssertFalse(editor.exists)
        XCTAssertEqual(pointer.label, "鼠标指针")
        XCTAssertTrue(zoomButton.exists)
        XCTAssertEqual(zoomButton.label, zoomBeforeToggle)
        XCTAssertFalse(hint.frame.intersects(zoomButton.frame))
        snap("pointer-zoom")
        pointer.tap()
        XCTAssertEqual(hint.label, "单指直接触控远端，滑动可滚动页面。")
        XCTAssertEqual(pointer.label, "屏幕触控")
        XCTAssertEqual(zoomButton.label, zoomBeforeToggle)
        zoomButton.tap()
        XCTAssertTrue(zoomButton.waitForNonExistence(timeout: 4))
        tap("操作")
        tap("会话设置")
        tap("安全")
        tap("自动解锁")
        let password = app.secureTextFields["Windows 登录密码"]
        XCTAssertTrue(password.waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["保存并启用"].isEnabled)
        XCTAssertFalse(app.buttons["关闭并清除"].exists)
        password.tap()
        password.typeText("fixture-local-only\n")
        tap("保存并启用")
        let change = app.secureTextFields["输入新的 Windows 密码"]
        if change.waitForExistence(timeout: 3) {
          XCTAssertFalse(app.buttons["保存并启用"].isEnabled)
          tap("返回")
          tap("自动解锁")
          XCTAssertTrue(change.waitForExistence(timeout: 5))
          XCTAssertTrue(app.buttons["验证并解锁这台电脑"].exists)
          snap("unlock-configured")
          tap("关闭并清除")
        } else {
          XCTAssertTrue(app.staticTexts["请先为本机设置锁屏密码，再保存电脑的系统密码"].exists)
        }
        XCTAssertTrue(password.waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["关闭并清除"].exists)
        tap("返回")
        tap("返回")
        tap("操作方式")
        tap("编辑快捷栏")
        select("choice.rotate")
        select("choice.pointer")
        tap("保存")
        let shortcut = app.buttons["pin.pointer"]
        XCTAssertTrue(shortcut.waitForExistence(timeout: 5))
        let firstPin = app.buttons["pin.exit"]
        let available = app.frame.width - 2 * (firstPin.frame.minX - app.frame.minX)
        if available >= 360 {
          XCTAssertLessThanOrEqual(shortcut.frame.maxX, firstPin.frame.minX + available + 1)
        }
        snap("shortcut-width")
        func editLauncher(expected: String) {
          tap("编辑快捷栏")
          let launcher = app.buttons["choice.apps"]
          XCTAssertTrue(launcher.waitForExistence(timeout: 4))
          for _ in 0..<4 where !launcher.isHittable {
            app.swipeUp()
          }
          XCTAssertTrue(launcher.isHittable)
          XCTAssertEqual(launcher.value as? String, expected)
          launcher.tap()
        }
        editLauncher(expected: "未选")
        tap("保存")
        let pinnedLauncher = app.buttons["pin.apps"]
        XCTAssertTrue(pinnedLauncher.waitForExistence(timeout: 4))
        editLauncher(expected: "已选")
        tap("取消")
        XCTAssertTrue(pinnedLauncher.waitForExistence(timeout: 4))
        editLauncher(expected: "已选")
        tap("保存")
        XCTAssertTrue(pinnedLauncher.waitForNonExistence(timeout: 4))
        select("pin.pointer")
        XCTAssertTrue(hint.waitForExistence(timeout: 2))
        XCTAssertEqual(hint.label, "单指移动指针，双指滚动")
        XCTAssertFalse(editor.exists)
        XCTAssertEqual(pointer.label, "鼠标指针")
        snap("pointer-hint")
        func swipeBar(_ y: CGFloat, right: Bool) {
          // The fixture video is 4:3. Both endpoints must lie outside the image.
          let inset = (desktop.frame.height - desktop.frame.width * 0.75) / 2
          XCTAssertGreaterThan(inset, desktop.frame.height * min(y, 1 - y))
          let left = desktop.coordinate(withNormalizedOffset: CGVector(dx: 0.33, dy: y))
          let rightEdge = desktop.coordinate(withNormalizedOffset: CGVector(dx: 0.67, dy: y))
          (right ? left : rightEdge).press(forDuration: 0.05, thenDragTo: right ? rightEdge : left)
        }
        swipeBar(0.18, right: true)
        swipeBar(0.82, right: false)
        XCUIDevice.shared.orientation = .landscapeLeft
        let wide = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
          desktop.frame.width > desktop.frame.height
        }, object: desktop)
        XCTAssertEqual(XCTWaiter.wait(for: [wide], timeout: 5), .completed)
        tap("操作")
        tap("会话设置")
        let display = app.buttons.matching(NSPredicate(format: "label == '显示'")).firstMatch
        XCTAssertTrue(display.waitForExistence(timeout: 5))
        display.tap()
        tap("分辨率")
        let currentSize = app.buttons["128 × 96"]
        XCTAssertTrue(currentSize.waitForExistence(timeout: 5))
        XCTAssertTrue(currentSize.isHittable)
        XCTAssertTrue(currentSize.isSelected)
        snap("resolution-current")
        tap("返回")
        XCTAssertTrue(app.buttons["画质与帧率"].isHittable)
        tap("画质与帧率")
        let quality = app.buttons.matching(NSPredicate(format: "label BEGINSWITH '高清 · 60 FPS'")).firstMatch
        XCTAssertTrue(quality.waitForExistence(timeout: 5))
        XCTAssertTrue(quality.isHittable)
        XCTAssertTrue(quality.isSelected)
        quality.tap()
        func bitrateMenu() {
          XCTAssertTrue(pointer.waitForExistence(timeout: 5))
          tap("操作")
          tap("会话设置")
          display.tap()
          tap("自定义码率")
        }
        bitrateMenu()
        tap("高清 · 8 Mbps")
        bitrateMenu()
        tap("输入自定义码率")
        let rate = app.textFields.firstMatch
        let apply = app.buttons["应用"]
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
        XCTAssertEqual(rate.value as? String, "8")
        rate.typeText("12")
        snap("rate-wide")
        XCTAssertEqual(rate.value as? String, "12")
        let estimate = app.staticTexts["预计视频流量 · 约 5.40 GB/小时"]
        XCTAssertTrue(estimate.waitForExistence(timeout: 4))
        XCTAssertTrue(rate.isHittable && apply.isHittable && estimate.isHittable)
        XCTAssertLessThanOrEqual(rate.frame.maxX, estimate.frame.minX)
        rate.typeText("00")
        XCTAssertFalse(apply.isEnabled)
        XCTAssertTrue(app.staticTexts["请输入 0.5 至 500 Mbps，最多三位小数"].isHittable)
        rate.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 2))
        XCTAssertTrue(apply.isEnabled)
        apply.tap()
        bitrateMenu()
        XCTAssertTrue(app.buttons["输入自定义码率 · 12 Mbps"].isSelected)
        tap("自动 · 跟随画质与分辨率")
        XCTAssertTrue(pointer.waitForExistence(timeout: 5))
        XCUIDevice.shared.orientation = .portrait
        let tall = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
          desktop.frame.width < desktop.frame.height
        }, object: desktop)
        XCTAssertEqual(XCTWaiter.wait(for: [tall], timeout: 5), .completed)
        XCTAssertEqual(pointer.label, "鼠标指针")
        swipeBar(0.82, right: true)
        snap("portrait-pointer")
        tap("操作")
        select("pin.sound")
        XCTAssertTrue(editor.waitForNonExistence(timeout: 4))
        tap("操作")
        XCTAssertEqual(app.buttons["pin.sound"].label, "声音已关闭，点按开启")
        tap("工具与连接")
        tap("系统快捷操作")
        tap("显示桌面")
        XCTAssertTrue(editor.waitForNonExistence(timeout: 4))
        tap("操作")
        tap("系统快捷操作")
        tap("重启远程电脑")
        let warning = app.alerts["重启远程电脑？"]
        XCTAssertTrue(warning.waitForExistence(timeout: 4))
        XCTAssertTrue(warning.staticTexts["远程电脑将重新启动，当前会话会断开。请先保存远端工作。"].exists)
        warning.buttons["取消"].tap()
        XCTAssertTrue(warning.waitForNonExistence(timeout: 4))
        XCTAssertFalse(editor.exists)
        tap("操作")
        tap("退出远控")
        tap("返回")
        tap("我的")
        tap("退出登录")
        XCTAssertTrue(app.buttons["登录"].waitForExistence(timeout: 6))
        return
      }
      snap("detail")
      tap("更多")
      tap("调整顺序")
      snap("order")
      func placeTunnel(_ position: Int) {
        tap("端口映射")
        tap("第 \(position) 位")
        XCTAssertTrue(app.buttons["第 1 位 · 设备详情"].waitForNonExistence(timeout: 4))
        let tool = app.buttons["端口映射"].firstMatch
        let moved = XCTNSPredicateExpectation(
          predicate: NSPredicate { _, _ in
            (tool.value as? String)?.hasPrefix("第 \(position) 位") == true
          }, object: tool)
        XCTAssertEqual(XCTWaiter.wait(for: [moved], timeout: 5), .completed)
      }
      placeTunnel(3)
      tap("取消调整顺序")
      XCTAssertTrue(app.buttons["调整顺序"].waitForExistence(timeout: 5))
      tap("调整顺序")
      XCTAssertTrue((app.buttons["端口映射"].value as? String)?.hasPrefix("第 4 位") == true)
      placeTunnel(3)
      tap("保存")
      tap("返回")
      XCTAssertTrue(app.buttons["端口映射"].waitForExistence(timeout: 5))
      XCTAssertFalse(app.buttons["终端"].exists)
      tap("返回")
      tap("Fixture")
      XCTAssertTrue(app.buttons["端口映射"].waitForExistence(timeout: 5))
      tap("更多")
      tap("调整顺序")
      placeTunnel(4)
      tap("保存")
      tap("返回设备详情")
      XCTAssertTrue(app.buttons["终端"].waitForExistence(timeout: 5))
      tap("文件传输")
      tap("从电脑下载", 15)
      snap("browse")
      let address = app.textFields["电脑接收目录"]
      XCTAssertTrue(address.waitForExistence(timeout: 5))
      address.tap()
      address.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 5) + "/unicode")
      tap("前往")
      XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label CONTAINS '.txt' AND NOT (label CONTAINS 'test.txt')"))
        .firstMatch.waitForExistence(timeout: 5))
      tap("多选下载")
      let review = app.staticTexts["选择要下载的文件"]
      XCTAssertTrue(review.waitForExistence(timeout: 5))
      let names = app.buttons.matching(NSPredicate(
        format: "label CONTAINS '.txt' AND NOT (label CONTAINS '更多操作') AND NOT (label CONTAINS '点按保存')"))
      XCTAssertEqual(names.count, 2)
      names.element(boundBy: 0).tap()
      XCTAssertTrue(names.element(boundBy: 0).isSelected)
      XCTAssertFalse(names.element(boundBy: 1).isSelected)
      names.element(boundBy: 1).tap()
      XCTAssertTrue(names.element(boundBy: 0).isSelected && names.element(boundBy: 1).isSelected)
      snap("distinct-names")
      let filter = app.textFields["按文件名筛选"]
      XCUIDevice.shared.orientation = .landscapeLeft
      let landscapePicker = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
        app.frame.width > app.frame.height && filter.isHittable && app.buttons["下载到手机"].isHittable
      }, object: filter)
      XCTAssertEqual(XCTWaiter.wait(for: [landscapePicker], timeout: 5), .completed)
      filter.tap()
      filter.typeText("txt")
      XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
      XCTAssertTrue(names.element(boundBy: 0).isHittable)
      XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label == '返回'"))
        .allElementsBoundByIndex.contains(where: { $0.isHittable }))
      snap("download-filter-landscape")
      filter.typeText("\n")
      XCTAssertTrue(app.buttons["下载到手机"].waitForExistence(timeout: 5))
      XCTAssertTrue(names.element(boundBy: 0).isSelected && names.element(boundBy: 1).isSelected)
      snap("download-landscape")
      XCUIDevice.shared.orientation = .portrait
      XCTAssertTrue(review.waitForExistence(timeout: 5))
      tap("只看已选")
      func reconnectFiles() {
        XCUIDevice.shared.press(.home)
        XCTAssertTrue(app.wait(for: .runningBackground, timeout: 5))
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 5))
        let reconnect = app.buttons["重新连接"]
        XCTAssertTrue(reconnect.waitForExistence(timeout: 5))
        XCTAssertTrue(reconnect.isHittable && reconnect.isEnabled)
        reconnect.tap()
      }
      reconnectFiles()
      XCTAssertTrue(review.waitForExistence(timeout: 12))
      XCTAssertTrue(app.buttons["只看已选"].isSelected)
      XCTAssertFalse(filter.exists)
      XCTAssertEqual(names.count, 2)
      XCTAssertTrue(names.element(boundBy: 0).isSelected && names.element(boundBy: 1).isSelected)
      tap("只看已选")
      XCTAssertEqual(filter.value as? String, "txt")
      tap("清除")
      filter.typeText("\n")
      tap("取消全选")
      XCTAssertFalse(names.element(boundBy: 0).isSelected || names.element(boundBy: 1).isSelected)
      try XCTUnwrap(app.buttons.matching(NSPredicate(format: "label == '返回'"))
        .allElementsBoundByIndex.first(where: { $0.isHittable })).tap()
      XCTAssertTrue(review.waitForNonExistence(timeout: 5))
      tap("后退")
      XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label CONTAINS 'test.txt'"))
        .firstMatch.waitForExistence(timeout: 5))
      let renameField = app.textFields["files.name"]
      for (original, stem) in [("test", "renamed"), ("renamed", "test")] {
        tap(original + ".txt · 更多操作")
        tap("重命名")
        XCTAssertTrue(renameField.waitForExistence(timeout: 5))
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
        renameField.typeText(stem)
        XCTAssertEqual(renameField.value as? String, stem + ".txt")
        if original == "test" {
          XCUIDevice.shared.orientation = .landscapeLeft
          let compact = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            app.frame.width > app.frame.height && renameField.isHittable && app.buttons["确定"].isHittable
          }, object: renameField)
          XCTAssertEqual(XCTWaiter.wait(for: [compact], timeout: 5), .completed)
          XCTAssertEqual(renameField.value as? String, stem + ".txt")
          snap("rename-landscape")
          tap("确定")
          XCUIDevice.shared.orientation = .portrait
        } else {
          renameField.typeText("\n")
        }
        XCTAssertTrue(renameField.waitForNonExistence(timeout: 5))
        XCTAssertTrue(app.buttons[stem + ".txt · 更多操作"].waitForExistence(timeout: 6))
      }
      let historyFilter = app.textFields["按文件名或路径筛选"]
      func checkHistoryReconnect(_ title: String) throws {
        XCTAssertTrue(historyFilter.waitForExistence(timeout: 5))
        historyFilter.tap()
        historyFilter.typeText("test.txt\n")
        reconnectFiles()
        XCTAssertTrue(historyFilter.waitForExistence(timeout: 12))
        XCTAssertEqual(historyFilter.value as? String, "test.txt")
        XCTAssertTrue(app.staticTexts[title].exists)
        XCTAssertTrue(app.buttons["打开文件"].waitForExistence(timeout: 4))
        try closeRecordPage()
      }
      func closeRecordPage() throws {
        try XCTUnwrap(app.buttons.matching(NSPredicate(format: "label == '返回'"))
          .allElementsBoundByIndex.first(where: { $0.isHittable })).tap()
      }
      tap("test.txt")
      tap("更多操作")
      tap("传输记录")
      try checkHistoryReconnect("传输记录")
      XCTAssertTrue(address.waitForExistence(timeout: 5))
      XCTAssertEqual(address.value as? String, "/test")
      tap("返回")
      tap("传输中 · 0")
      tap("查看已接收文件")
      try checkHistoryReconnect("已接收")
      XCTAssertTrue(app.staticTexts["传输队列"].waitForExistence(timeout: 5))
      try closeRecordPage()
      XCTAssertTrue(app.buttons["从电脑下载"].waitForExistence(timeout: 5))
      tap("返回")
      tap("观看模式")
      let canvas = app.descendants(matching: .any)["remote.canvas"]
      XCTAssertTrue(canvas.waitForExistence(timeout: 15))
      canvas.pinch(withScale: 2, velocity: 1.8)
      let fit = app.buttons["remote.fit"]
      XCTAssertTrue(fit.waitForExistence(timeout: 4))
      canvas.swipeLeft()
      snap("watch-zoom")
      let zoomLabel = fit.label
      let remoteKeyboard = app.buttons["desktop.toolbar.keyboard"]
      XCTAssertFalse(remoteKeyboard.exists)
      tap("操作")
      select("pin.sound")
      XCTAssertTrue(app.buttons["编辑快捷栏"].waitForNonExistence(timeout: 4))
      tap("操作")
      let mutedLabel = "声音已关闭，点按开启"
      XCTAssertEqual(app.buttons["pin.sound"].label, mutedLabel)
      select("pin.watch")
      XCTAssertTrue(remoteKeyboard.waitForExistence(timeout: 15))
      XCTAssertTrue(fit.waitForExistence(timeout: 6))
      XCTAssertEqual(fit.label, zoomLabel)
      tap("操作")
      XCTAssertEqual(app.buttons["pin.sound"].label, mutedLabel)
      select("pin.watch")
      XCTAssertTrue(remoteKeyboard.waitForNonExistence(timeout: 6))
      XCTAssertTrue(canvas.waitForExistence(timeout: 15))
      XCTAssertTrue(fit.waitForExistence(timeout: 6))
      XCTAssertEqual(fit.label, zoomLabel)
      XCTAssertFalse(remoteKeyboard.exists)
      fit.tap()
      XCTAssertTrue(fit.waitForNonExistence(timeout: 3))
      tap("操作", 15)
      XCTAssertFalse(app.buttons["键盘"].exists)
      snap("watch")
      tap("编辑快捷栏")
      snap("watch-pins")
      select("choice.exit")
      tap("保存")
      XCTAssertFalse(app.buttons["pin.exit"].exists)
      XCTAssertTrue(app.buttons["退出观看"].exists)
      tap("编辑快捷栏")
      select("choice.exit")
      tap("保存")
      XCTAssertTrue(app.buttons["pin.exit"].waitForExistence(timeout: 4))
      tap("退出观看")
      tap("更多")
      tap("端口映射")
      let remote = app.textFields["远端目标端口"]
      XCTAssertTrue(remote.waitForExistence(timeout: 5))
      remote.tap()
      remote.typeText("80")
      tap("添加映射")
      let bound = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH '127.0.0.1:'"))
      XCTAssertTrue(bound.firstMatch.waitForExistence(timeout: 15))
      tap("添加映射")
      XCTAssertTrue(bound.element(boundBy: 1).waitForExistence(timeout: 15))
      snap("tunnels")
      let retained = bound.firstMatch.label
      tap("收起")
      if !app.buttons["调整顺序"].exists { tap("更多") }
      tap("端口映射")
      XCTAssertTrue(bound.element(boundBy: 1).waitForExistence(timeout: 5))
      XCTAssertEqual(bound.firstMatch.label, retained)
      tap("断开")
      if app.buttons["调整顺序"].exists { tap("返回") }
      tap("进入桌面")
      XCTAssertTrue(canvas.waitForExistence(timeout: 15))
      canvas.pinch(withScale: 2.4, velocity: 2)
      XCTAssertTrue(fit.waitForExistence(timeout: 4))
      canvas.swipeRight()
      snap("control-zoom")
      fit.tap()
      tap("操作")
      snap("mouse-menu")
      let mouseToggle = app.descendants(matching: .any).matching(identifier: "toggle.mouse").firstMatch
      XCTAssertTrue(mouseToggle.waitForExistence(timeout: 5))
      XCTAssertGreaterThanOrEqual(mouseToggle.frame.height, 48)
      mouseToggle.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.1)).tap()
      app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.18)).tap()
      let left = app.descendants(matching: .any).matching(identifier: "mouse.left").firstMatch
      XCTAssertTrue(left.waitForExistence(timeout: 4))
      snap("mouse")
      left.press(forDuration: 0.4)
      tap("操作")
      let dock = app.descendants(matching: .any).matching(identifier: "toggle.dock").firstMatch
      XCTAssertTrue(dock.waitForExistence(timeout: 4))
      XCTAssertLessThan(dock.frame.midY, mouseToggle.frame.midY)
      XCTAssertGreaterThanOrEqual(dock.frame.height, 48)
      dock.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.9)).tap()
      app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.18)).tap()
      XCTAssertLessThan(left.frame.midX, app.frame.midX)
      snap("mouse-left")
      tap("操作")
      snap("mouse-menu")
      select("toggle.mouse")
      app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.18)).tap()
      tap("键盘", 15)
      snap("keyboard")
      tap("Shift")
      tap("A")
      tap("Fn")
      snap("functions")
      tap("F12")
      tap("数字区")
      snap("numpad")
      tap("7")
      tap("符号")
      snap("symbols")
      tap("{")
      tap("ABC")
      tap("输入法")
      let editor =
        app.textViews.firstMatch.waitForExistence(timeout: 2)
        ? app.textViews.firstMatch : app.textFields.firstMatch
      XCTAssertTrue(editor.waitForExistence(timeout: 5))
      editor.typeText("Meet")
      XCUIDevice.shared.orientation = .landscapeLeft
      XCTAssertTrue(editor.waitForExistence(timeout: 5))
      XCTAssertEqual(editor.value as? String, "Meet")
      editor.typeText("Desk")
      XCTAssertEqual(editor.value as? String, "MeetDesk")
      XCTAssertTrue(app.buttons["remote.text.send"].isHittable)
      snap("composer-landscape")
      tap("发送")
      XCUIDevice.shared.orientation = .portrait
      tap("操作", 15)
      snap("ops")
      tap("编辑快捷栏")
      snap("pins")
      select("choice.display")
      tap("保存")
      XCTAssertTrue(app.buttons["pin.display"].waitForExistence(timeout: 5))
      snap("pins-six")
      tap("编辑快捷栏")
      select("choice.display")
      tap("保存")
      tap("切换为八向方向盘")
      let stick = app.buttons["pad.八向方向盘"]
      XCTAssertTrue(stick.waitForExistence(timeout: 5))
      snap("pad")
      stick.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).press(
        forDuration: 0.15,
        thenDragTo: stick.coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: 0.2)))
      tap("操作")
      snap("pad-ops")
      tap("编辑当前方案")
      let a = app.buttons["pad.A"]
      XCTAssertTrue(app.buttons["重置"].waitForExistence(timeout: 5))
      XCTAssertEqual(a.label, "A → 空格")
      let origin = a.frame
      let center = a.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
      center.press(forDuration: 0.2, thenDragTo: center.withOffset(CGVector(dx: -100, dy: -160)))
      XCTAssertLessThan(a.frame.midX, origin.midX - 60)
      a.tap()
      tap("150%")
      tap("保存")
      XCTAssertEqual(a.frame.width, 60, accuracy: 1)
      let changed = a.frame
      snap("pad-edited")
      tap("操作")
      tap("屏幕快捷键")
      snap("pad-list")
      tap("Ctrl")
      tap("保存")
      XCTAssertTrue(app.buttons["pad.Ctrl"].waitForExistence(timeout: 5))
      snap("pad-shortcuts")
      tap("操作")
      tap("会话设置")
      snap("settings")
      tap("外设")
      XCTAssertTrue(app.buttons["键盘外设设置"].waitForExistence(timeout: 4))
      snap("peripherals")
      tap("键盘外设设置")
      snap("external-keyboard")
      tap("返回")
      tap("返回")
      XCTAssertTrue(app.buttons["编辑快捷栏"].waitForExistence(timeout: 4))
      tap("显示")
      snap("display")
      let needStream = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'HDR'"))
        .firstMatch
      XCTAssertTrue(needStream.exists)
      XCTAssertFalse(needStream.isEnabled)
      tap("自定义码率")
      tap("输入自定义码率")
      XCTAssertTrue(app.buttons["应用"].waitForExistence(timeout: 5))
      tap("返回")
      XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label BEGINSWITH '输入自定义码率'"))
        .firstMatch.waitForExistence(timeout: 5))
      app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.15)).tap()
      XCTAssertTrue(app.buttons["网络状态"].waitForExistence(timeout: 5))
      tap("返回")
      XCTAssertTrue(app.buttons["编辑快捷栏"].waitForExistence(timeout: 5))
      tap("显示")
      tap("网络状态")
      let timing = app.staticTexts.matching(
        NSPredicate(format: "label CONTAINS %@", "会话首帧提交 · RustDesk ")).firstMatch
      XCTAssertTrue(timing.waitForExistence(timeout: 5))
      XCTAssertTrue(timing.label.contains(" ms"))
      snap("network-status")
      tap("返回")
      tap("画质与帧率")
      tap("均衡")
      XCTAssertTrue(app.buttons["操作"].waitForExistence(timeout: 5))
      tap("操作")
      tap("安全")
      tap("同步文字剪贴板")
      let restricted = app.staticTexts["仅观看 · 对方已关闭远程输入"]
      XCTAssertTrue(restricted.waitForExistence(timeout: 6))
      XCTAssertFalse(app.buttons["键盘"].exists)
      tap("操作")
      tap("安全")
      let paused = app.staticTexts.matching(NSPredicate(format: "label CONTAINS '文字剪贴板同步已暂停'"))
      XCTAssertTrue(paused.firstMatch.waitForExistence(timeout: 4))
      snap("clipboard-paused")
      tap("关闭文字剪贴板同步")
      tap("操作")
      tap("显示")
      tap("刷新画面")
      XCTAssertTrue(app.buttons["键盘"].waitForExistence(timeout: 6))
      XCTAssertFalse(restricted.exists)
      tap("操作")
      tap("安全")
      XCTAssertTrue(app.buttons["同步文字剪贴板"].waitForExistence(timeout: 5))
      XCTAssertFalse(app.buttons["关闭文字剪贴板同步"].exists)
      tap("返回")
      tap("操作方式")
      tap("编辑当前方案")
      tap("重置")
      XCTAssertEqual(a.frame.width, 40, accuracy: 1)
      XCUIDevice.shared.orientation = .landscapeLeft
      XCTAssertTrue(app.staticTexts["已切换布局，未保存的调整已撤销"].waitForExistence(timeout: 3))
      tap("取消")
      XCTAssertTrue(app.buttons["操作"].waitForExistence(timeout: 6))
      XCTAssertEqual(a.frame.width, 40, accuracy: 1)
      snap("pad-wide")
      tap("键盘")
      XCTAssertTrue(app.buttons["remote.key.F12"].waitForExistence(timeout: 4))
      snap("keyboard-wide")
      tap("收起")
      XCUIDevice.shared.orientation = .portrait
      let restored = XCTNSPredicateExpectation(
        predicate: NSPredicate { _, _ in
          abs(a.frame.midX - changed.midX) < 2 && abs(a.frame.width - 60) < 1
        }, object: a)
      XCTAssertEqual(XCTWaiter.wait(for: [restored], timeout: 5), .completed)
      XCTAssertEqual(a.frame.midX, changed.midX, accuracy: 2)
      XCTAssertEqual(a.frame.midY, changed.midY, accuracy: 2)
      XCTAssertEqual(a.frame.width, 60, accuracy: 1)
      tap("操作")
      tap("工具与连接")
      tap("端口映射")
      XCTAssertTrue(remote.waitForExistence(timeout: 10))
      XCTAssertTrue(app.staticTexts["选择远端目标后添加映射"].waitForExistence(timeout: 10))
      snap("desktop-tunnel")
      remote.tap()
      remote.typeText("80")
      tap("添加映射")
      XCTAssertTrue(bound.firstMatch.waitForExistence(timeout: 15))
      let firstMapping = bound.firstMatch.label
      tap("收起")
      tap("端口映射")
      XCTAssertTrue(bound.firstMatch.waitForExistence(timeout: 5))
      XCTAssertEqual(firstMapping, bound.firstMatch.label)
      tap("断开")
      tap("操作")
      tap("工具与连接")
      tap("远程终端")
      XCTAssertTrue(app.buttons["桌面"].waitForExistence(timeout: 15))
      XCTAssertTrue(app.buttons["保留会话并断开"].waitForExistence(timeout: 10))
      snap("terminal")
      tap("输入行")
      let draft = app.descendants(matching: .any).matching(identifier: "terminal.draft").firstMatch
      XCTAssertTrue(draft.waitForExistence(timeout: 5))
      draft.typeText("abc")
      XCUIDevice.shared.orientation = .landscapeLeft
      let pasteOnly = app.buttons["仅粘贴"]
      let rotated = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
        app.frame.width > app.frame.height && pasteOnly.isHittable
          && app.frame.contains(pasteOnly.frame) && app.frame.contains(draft.frame)
      }, object: pasteOnly)
      XCTAssertEqual(XCTWaiter.wait(for: [rotated], timeout: 5), .completed)
      XCTAssertEqual(draft.value as? String, "abc")
      snap("terminal-line-wide")
      tap("仅粘贴")
      XCUIDevice.shared.orientation = .portrait
      tap("输入行")
      tap("上一条命令")
      XCTAssertEqual(draft.value as? String, "abc")
      tap("发送")
      tap("桌面", 15)
      XCTAssertTrue(canvas.waitForExistence(timeout: 5))
      XCTAssertEqual(canvas.label, "远控画面")
      tap("键盘")
      select("remote.key.a")
      tap("收起")
      canvas.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
      tap("终端")
      XCTAssertTrue(app.buttons["保留会话并断开"].waitForExistence(timeout: 10))
      tap("会话 1")
      tap("新建会话")
      XCTAssertTrue(app.buttons["会话 2"].waitForExistence(timeout: 5))
      XCTAssertTrue(app.staticTexts["已连接 · PID 42"].waitForExistence(timeout: 5))
      tap("会话 2")
      tap("重命名会话")
      let nameField = app.alerts.textFields.firstMatch
      XCTAssertTrue(nameField.waitForExistence(timeout: 5))
      nameField.tap()
      nameField.typeText("qa")
      tap("保存")
      let renamed = app.buttons.matching(NSPredicate(format: "label CONTAINS[c] %@", "qa")).firstMatch
      XCTAssertTrue(renamed.waitForExistence(timeout: 5))
      let savedName = renamed.label
      tap("Ctrl+C")
      XCTAssertTrue(app.staticTexts["上次输出只读 · 测试连接中断"].waitForExistence(timeout: 8))
      XCTAssertFalse(app.buttons["输入行"].exists)
      snap("transcript")
      // Browsing tab 1 of the read-only transcript must not change the resume target.
      tap(savedName)
      tap("会话 1")
      tap("重新连接终端")
      XCTAssertTrue(app.staticTexts["上次输出只读 · 测试重连失败"].waitForExistence(timeout: 12))
      XCTAssertTrue(app.buttons["复制输出"].exists)
      snap("retry-failed")
      tap("复制输出")
      let findOutput = app.textFields["查找终端输出"]
      XCTAssertTrue(findOutput.waitForExistence(timeout: 4))
      findOutput.tap()
      // "Fixture terminal ready" has three matches, "PASTE OK" adds a fourth.
      findOutput.typeText("e")
      XCTAssertTrue(app.staticTexts["1/4"].waitForExistence(timeout: 5))
      tap("上一处匹配")
      XCTAssertTrue(app.staticTexts["4/4"].exists)
      tap("下一处匹配")
      XCTAssertTrue(app.staticTexts["1/4"].exists)
      snap("terminal-output")
      tap("复制全部")
      tap("重新连接终端")
      XCTAssertTrue(app.buttons["保留会话并断开"].waitForExistence(timeout: 15))
      XCTAssertTrue(app.buttons[savedName].waitForExistence(timeout: 5))
      snap("terminal-resumed")
      tap("保留会话并断开", 15)
      tap("操作")
      tap("退出远控")
      tap("终端")
      XCTAssertTrue(app.buttons["保留会话并断开"].waitForExistence(timeout: 15))
      snap("standalone-terminal")
      tap("桌面")
      XCTAssertTrue(canvas.waitForExistence(timeout: 15))
      tap("终端")
      XCTAssertTrue(app.buttons["保留会话并断开"].waitForExistence(timeout: 5))
      tap("桌面")
      tap("操作")
      tap("退出远控")
      XCTAssertTrue(app.buttons["保留会话并断开"].waitForExistence(timeout: 5))
      tap("保留会话并断开")
      tap("返回")
      tap("我的")
      tap("画质")
      tap("高清")
      tap("退出登录")
      XCTAssertTrue(app.buttons["登录"].waitForExistence(timeout: 6))
    #else
      throw XCTSkip("仅在模拟器运行")
    #endif
  }
}
