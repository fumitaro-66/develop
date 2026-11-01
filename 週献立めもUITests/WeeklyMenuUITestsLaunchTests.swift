//
//  WeeklyMenuUITestsLaunchTests.swift
//  週献立めも
//
//  Created by 酒井郁海也 on 2026/10/26.
//

import XCTest

final class WeeklyMenuUITestsLaunchTests: XCTestCase {

    override class var runsForEachTargetApplicationUIConfiguration: Bool {
        true
    }

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    func testLaunch() throws {
        let app = XCUIApplication()
        // UIテストは必ずUIテスト用の起動の引数を付けて起動する（本来の Application Support のデータに触れない。test-design 第3段階aの共通事項）
        app.launchArguments = ["-WeeklyMenuUITestDatabase"]
        app.launch()

        // Insert steps here to perform after app launch but before taking a screenshot,
        // such as logging into a test account or navigating somewhere in the app

        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "Launch Screen"
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
