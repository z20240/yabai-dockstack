import Foundation

/// Feed the shared cache on arrival, independently of changes to stack indicators.
/// Called on the main queue. Coalesce signals during Space transitions.
final class ThumbnailWarmer {
    private let cache: ThumbnailCache
    private let capturer = ThumbnailCapturer()
    private var visible: Set<Int> = []
    private var pending: Task<Void, Never>?

    init(cache: ThumbnailCache) { self.cache = cache }

    func update(_ windows: [YabaiWindow], enabled: Bool) {
        let ids = enabled ? Set(windows.filter(\.isVisible).map(\.id)) : []
        guard ids != visible else { return }
        visible = ids
        pending?.cancel()
        guard !ids.isEmpty, PermissionsHelper.hasScreenRecording() else { return }
        pending = Task { [cache, capturer] in
            do { try await Task.sleep(nanoseconds: 350_000_000) } catch { return }
            let images = await capturer.captureOnScreen(windowIDs: ids)
            guard !Task.isCancelled else { return }
            for (id, image) in images { cache.put(id, image) }
        }
    }
}
