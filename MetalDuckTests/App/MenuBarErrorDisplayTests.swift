import AppKit
import Testing
@testable import MetalDuck

@MainActor
@Suite(.serialized)
struct MenuBarErrorDisplayTests {
    private let appState = AppState()

    private func makeController(alertPresenter: @escaping (String) -> Void = { _ in }) -> MenuBarController {
        MenuBarController(appState: appState, updaterController: nil, alertPresenter: alertPresenter)
    }

    private func menu() throws -> NSMenu {
        try #require(appState.menuBarItem?.menu)
    }

    private func visibleTitles() throws -> [String] {
        try menu().items.filter { !$0.isHidden && !$0.isSeparatorItem }.map(\.title)
    }

    private var toolTip: String? { appState.menuBarItem?.button?.toolTip }

    @Test("Without an error the menu has no error items", .tags(.capture))
    func hiddenWithoutError() throws {
        let controller = makeController()
        controller.menuNeedsUpdate(try menu())

        let titles = try visibleTitles()
        #expect(!titles.contains { $0.hasPrefix("Error") })
        #expect(!titles.contains("Dismiss Error"))
        #expect(try menu().items.first { !$0.isHidden }?.isSeparatorItem == false)
        #expect(toolTip == "MetalDuck")
    }

    @Test("An error is shown at the top of the menu and in the tooltip", .tags(.capture))
    func shownWithError() throws {
        let controller = makeController()
        appState.setError("Stream failed")
        controller.menuNeedsUpdate(try menu())

        #expect(try visibleTitles().prefix(2) == ["Error: Stream failed", "Dismiss Error"])
        #expect(toolTip == "Stream failed")
    }

    @Test("Dismiss Error clears the error", .tags(.capture))
    func dismissClearsError() throws {
        let controller = makeController()
        appState.setError("Stream failed")
        controller.menuNeedsUpdate(try menu())

        let index = try menu().indexOfItem(withTitle: "Dismiss Error")
        try #require(index >= 0)
        try menu().performActionForItem(at: index)

        #expect(appState.captureError == nil)
        #expect(try !visibleTitles().contains("Dismiss Error"))
        #expect(toolTip == "MetalDuck")
    }

    @Test("Presenting an error alerts the user and refreshes the menu", .tags(.capture))
    func presentErrorAlerts() throws {
        var alerts: [String] = []
        let controller = makeController { alerts.append($0) }
        appState.setError("Stream failed")

        controller.presentError("Stream failed")

        #expect(alerts == ["Stream failed"])
        #expect(try visibleTitles().first == "Error: Stream failed")
        #expect(toolTip == "Stream failed")
    }
}
