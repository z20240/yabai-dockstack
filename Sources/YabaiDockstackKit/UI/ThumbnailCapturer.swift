import ScreenCaptureKit
import CoreGraphics

public final class ThumbnailCapturer {
    public init() {}

    private func capture(_ win: SCWindow, maxWidth: CGFloat) async -> CGImage? {
        guard win.frame.width > 1, win.frame.height > 1 else { return nil }
        let filter = SCContentFilter(desktopIndependentWindow: win)
        let cfg = SCStreamConfiguration()
        let scale = min(1.0, maxWidth / win.frame.width)
        cfg.width = max(2, Int(win.frame.width * scale))
        cfg.height = max(2, Int(win.frame.height * scale))
        cfg.showsCursor = false
        if !win.isOnScreen {
            #if compiler(>=6.2)
            if #available(macOS 26, *) {
                let screenshot = SCScreenshotConfiguration()
                screenshot.width = cfg.width
                screenshot.height = cfg.height
                screenshot.showsCursor = false
                screenshot.dynamicRange = .sdr
                return try? await SCScreenshotManager.captureScreenshot(
                    contentFilter: filter, configuration: screenshot).sdrImage
            }
            #endif
            return nil
        }
        return try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg)
    }

    /// Capture one window by CGWindowID, or nil if macOS can't supply it.
    public func capture(windowID: Int, maxWidth: CGFloat = 480) async -> CGImage? {
        guard let content = try? await SCShareableContent.excludingDesktopWindows(
            false, onScreenWindowsOnly: false),
            let win = content.windows.first(where: { Int($0.windowID) == windowID }) else { return nil }
        return await capture(win, maxWidth: maxWidth)
    }

    /// Capture all currently on-screen windows among `windowIDs` (for cache warming).
    public func captureOnScreen(windowIDs: Set<Int>, maxWidth: CGFloat = 480) async -> [Int: CGImage] {
        await capturePreviews(windowIDs: windowIDs, missing: [], maxWidth: maxWidth)
    }

    /// Refresh visible windows first. Only request off-Space images for cache misses.
    func capturePreviews(windowIDs: Set<Int>, missing: Set<Int>, maxWidth: CGFloat = 480) async -> [Int: CGImage] {
        guard !windowIDs.isEmpty else { return [:] }
        var visibleOnly = true
        #if compiler(>=6.2)
        if #available(macOS 26, *) { visibleOnly = missing.isEmpty }
        #endif
        guard let content = try? await SCShareableContent.excludingDesktopWindows(
            false, onScreenWindowsOnly: visibleOnly) else { return [:] }
        var out: [Int: CGImage] = [:]
        let targets = content.windows.filter {
            let id = Int($0.windowID)
            return windowIDs.contains(id) && ($0.isOnScreen || missing.contains(id))
        }
        for win in targets.sorted(by: { $0.isOnScreen && !$1.isOnScreen }) {
            if Task.isCancelled { break }
            if let img = await capture(win, maxWidth: maxWidth) {
                out[Int(win.windowID)] = img
            }
        }
        return out
    }
}
