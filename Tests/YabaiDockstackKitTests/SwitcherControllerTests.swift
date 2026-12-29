import AppKit
import XCTest
@testable import YabaiDockstackKit

final class SwitcherControllerTests: XCTestCase {
    @MainActor
    func testDropRestoresOutlineOnDestinationWithoutPointerMovement() async throws {
        _ = NSApplication.shared
        let window = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 100, height: 100),
                             styleMask: .borderless, backing: .buffered, defer: false)
        let id = window.windowNumber
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let executable = dir.appendingPathComponent("yabai")
        try """
        #!/bin/sh
        case "$*" in
          *--spaces*) echo '[{"index":1,"display":1},{"index":2,"display":1}]' ;;
          *--windows*)
            space=1
            if test -f "$0.moved"; then space=2; fi
            echo '[{"id":\(id),"pid":\(getpid()),"app":"Test","frame":{"x":0,"y":0,"w":100,"h":100},"display":1,"space":'$space',"stack-index":0,"has-focus":false}]' ;;
          *"--space 2") touch "$0.moved" ;;
        esac
        """.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
        let client = YabaiClient(yabaiPath: executable.path)
        let panel = SpacesPanel()
        let controller = SwitcherController(client: client, cache: ThumbnailCache(), config: .defaults,
                                            panel: SwitcherPanel(), spacesPanel: panel, saAvailable: true)
        controller.mover = WindowSpaceMover(client: client, spaceMover: SpaceMover(client: client),
                                            saAvailable: { true })
        defer { controller.cancel(); window.orderOut(nil) }
        XCTAssertTrue(controller.open(scope: .allWindows, sticky: true))
        let loaded = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            panel.tileFrames[id] != nil
        }, object: nil)
        await fulfillment(of: [loaded], timeout: 5)
        let source = try XCTUnwrap(panel.tileFrames[id])
        controller.cycle(forward: true)
        XCTAssertEqual(panel.selectedID, id)
        panel.onHoverExit?(id)
        XCTAssertNil(panel.selectedID)
        panel.onWindowDrop?(id, 2)
        let moved = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            panel.tileFrames[id].map { $0 != source } ?? false
        }, object: nil)
        await fulfillment(of: [moved], timeout: 5)
        XCTAssertEqual(panel.selectedID, id)
    }

    @MainActor
    func testClickSelectedTileAfterDragExitNeedsNoHoverReentry() async throws {
        _ = NSApplication.shared
        // Use a real window number so the visibility probe keeps the fixture.
        let window = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 100, height: 100),
                             styleMask: .borderless, backing: .buffered, defer: false)
        let id = window.windowNumber
        let panel = SpacesPanel()
        let controller = SwitcherController(client: YabaiClient(yabaiPath: "/usr/bin/true"),
                                            cache: ThumbnailCache(), config: .defaults,
                                            panel: SwitcherPanel(), spacesPanel: panel)
        defer { controller.cancel(); window.orderOut(nil) }
        controller.noteWindows([YabaiWindow(id: id, pid: Int(getpid()), app: "Test", title: "Moved",
            frame: YRect(x: 0, y: 0, w: 100, h: 100), display: 1, space: 2, stackIndex: 0, hasFocus: false)])
        // Drain noteWindows before opening, then exercise the callbacks before the async refresh.
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        XCTAssertTrue(controller.open(scope: .allWindows, sticky: true))
        XCTAssertNotNil(panel.tileFrames[id])
        panel.onHoverExit?(id)
        controller.commit()
        XCTAssertTrue(controller.isOpen, "Enter still requires a highlight")
        panel.onClick?(id)
        XCTAssertFalse(controller.isOpen, "Clicking the moved tile must commit without another hover")
    }

    @MainActor
    func testFirstSearchOpenUsesOnlySpacesPanelBeforeAndAfterLoading() async throws {
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("switcher-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let executable = directory.appendingPathComponent("yabai")
        try """
        #!/bin/sh
        case "$*" in
          *--spaces*) echo '[{"index":1,"display":1,"is-visible":true,"has-focus":true}]' ;;
          *) echo '[]' ;;
        esac
        """.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)

        let holdPanel = SwitcherPanel()
        let searchPanel = SpacesPanel()
        let controller = SwitcherController(client: YabaiClient(yabaiPath: executable.path),
                                            cache: ThumbnailCache(), config: .defaults,
                                            panel: holdPanel, spacesPanel: searchPanel)
        defer { controller.cancel() }
        let existingWindows = Set(NSApp.windows.map(ObjectIdentifier.init))

        XCTAssertTrue(controller.open(scope: .allWindows, sticky: true))
        XCTAssertTrue(searchPanel.isVisible, "The search panel must open even before spaces are cached")
        XCTAssertFalse(holdPanel.isVisible, "Cold search must never fall back to the Alt-Tab panel")
        let window = try XCTUnwrap(NSApp.windows.first {
            !existingWindows.contains(ObjectIdentifier($0)) && $0.isVisible
        })
        let initialHeight = window.frame.height

        // A populated space card makes the initial search-only panel taller.
        // Wait for that actual render, rather than assuming a query duration.
        let loaded = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            window.frame.height > initialHeight
        }, object: nil)
        await fulfillment(of: [loaded], timeout: 5)
        XCTAssertTrue(searchPanel.isVisible)
        XCTAssertFalse(holdPanel.isVisible)

        controller.cancel()
        XCTAssertFalse(controller.isOpen)
        XCTAssertTrue(controller.open(scope: .allWindows, sticky: true))
        XCTAssertTrue(searchPanel.isVisible, "Warm opens must use the same panel as cold opens")
        XCTAssertFalse(holdPanel.isVisible)
    }
}
