import AppKit
import Common
import CoreGraphics

private struct MonitorImpl {
    let monitorAppKitNsScreenScreensId: Int
    let name: String
    let rect: Rect
    let visibleRect: Rect
    let isMain: Bool
}

extension MonitorImpl: Monitor {
    var height: CGFloat { rect.height }
    var width: CGFloat { rect.width }
}

/// Use it instead of NSScreen because it can be mocked in tests
protocol Monitor: WinMuxAny {
    /// The index in NSScreen.screens array. 1-based index
    var monitorAppKitNsScreenScreensId: Int { get }
    var name: String { get }
    var rect: Rect { get }
    var visibleRect: Rect { get }
    var width: CGFloat { get }
    var height: CGFloat { get }
    var isMain: Bool { get }
}

final class LazyMonitor: Monitor {
    private let screen: NSScreen
    let monitorAppKitNsScreenScreensId: Int
    let name: String
    let width: CGFloat
    let height: CGFloat
    let isMain: Bool
    private var _rect: Rect?
    private var _visibleRect: Rect?

    init(monitorAppKitNsScreenScreensId: Int, isMain: Bool, _ screen: NSScreen) {
        self.monitorAppKitNsScreenScreensId = monitorAppKitNsScreenScreensId
        self.name = screen.localizedName
        self.width = screen.frame.width // Don't call rect because it would cause recursion during mainMonitor init
        self.height = screen.frame.height // Don't call rect because it would cause recursion during mainMonitor init
        self.screen = screen
        self.isMain = isMain
    }

    var rect: Rect {
        _rect ?? screen.rect.also { _rect = $0 }
    }

    var visibleRect: Rect {
        _visibleRect ?? screen.visibleRect.also { _visibleRect = $0 }
    }
}

// Note to myself: Don't use NSScreen.main, it's garbage
// 1. The name is misleading, it's supposed to be called "focusedScreen"
// 2. It's inaccurate because NSScreen.main doesn't work correctly from NSWorkspace.didActivateApplicationNotification &
//    kAXFocusedWindowChangedNotification callbacks.
extension NSScreen {
    var displayId: CGDirectDisplayID? {
        (deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber).map { CGDirectDisplayID(truncating: $0) }
    }

    fileprivate func toMonitor(monitorAppKitNsScreenScreensId: Int) -> Monitor {
        MonitorImpl(
            monitorAppKitNsScreenScreensId: monitorAppKitNsScreenScreensId,
            name: localizedName,
            rect: rect,
            visibleRect: visibleRect,
            isMain: isMainScreen,
        )
    }

    fileprivate var isMainScreen: Bool {
        displayId == CGMainDisplayID()
    }

    /// The property is a replacement for Apple's crazy ``frame``
    ///
    /// - For ``MacWindow.topLeftCorner``, (0, 0) is main screen top left corner, and positive y-axis goes down.
    /// - For ``frame``, (0, 0) is main screen bottom left corner, and positive y-axis goes up (which is crazy).
    ///
    /// The property "normalizes" ``frame``
    fileprivate var rect: Rect { frame.monitorFrameNormalized() }

    /// Same as ``rect`` but for ``visibleFrame``
    fileprivate var visibleRect: Rect { visibleFrame.monitorFrameNormalized() }
}

private let testMonitorRect = Rect(topLeftX: 0, topLeftY: 0, width: 1920, height: 1080)
private let testMonitor = MonitorImpl(
    monitorAppKitNsScreenScreensId: 1,
    name: "Test Monitor",
    rect: testMonitorRect,
    visibleRect: testMonitorRect,
    isMain: true,
)
nonisolated(unsafe) private var monitorsOverrideForTests: [Monitor]? = nil

@MainActor
func setMonitorsForTests(_ monitors: [Monitor]?) {
    monitorsOverrideForTests = monitors
}

/// 'span-workspaces-across-monitors'. All screens are presented to the rest of WinMux as one monitor whose rect is
/// their bounding box, so a single workspace covers every display. Latched on the first config load: switching
/// it while running would need the same handling as plugging displays in and out.
nonisolated(unsafe) private var spanWorkspacesAcrossMonitorsLatched: Bool? = nil

func latchSpanWorkspacesAcrossMonitors(_ value: Bool) {
    guard spanWorkspacesAcrossMonitorsLatched == nil else { return }
    spanWorkspacesAcrossMonitorsLatched = value
    monitorsCache = nil
    sortedMonitorsCache = nil
}

private func spanningMonitor(_ physical: [Monitor]) -> Monitor? {
    guard spanWorkspacesAcrossMonitorsLatched == true, !isUnitTest, physical.count > 1 else { return nil }
    func boundingBox(_ rects: [Rect]) -> Rect {
        let minX = rects.map(\.minX).min() ?? 0
        let minY = rects.map(\.minY).min() ?? 0
        let maxX = rects.map(\.maxX).max() ?? 0
        let maxY = rects.map(\.maxY).max() ?? 0
        return Rect(topLeftX: minX, topLeftY: minY, width: maxX - minX, height: maxY - minY)
    }
    let main = physical.first(where: \.isMain) ?? physical[0]
    return MonitorImpl(
        // The sidebar and other panels map a monitor back to its NSScreen through this id
        monitorAppKitNsScreenScreensId: main.monitorAppKitNsScreenScreensId,
        name: "All Displays",
        rect: boundingBox(physical.map(\.rect)),
        visibleRect: boundingBox(physical.map(\.visibleRect)),
        isMain: true,
    )
}

/// The real screens. Same as `monitors` unless workspaces span the displays.
var physicalMonitors: [Monitor] {
    spanWorkspacesAcrossMonitorsLatched == true && !isUnitTest ? computePhysicalMonitors() : monitors
}

/// The real screen behind a monitor: where its sidebar sits and where its hidden windows are parked.
func physicalAnchorMonitor(for monitor: Monitor) -> Monitor {
    guard spanWorkspacesAcrossMonitorsLatched == true, !isUnitTest else { return monitor }
    return physicalMainMonitor
}

var mainMonitor: Monitor {
    if let spanning = spanningMonitor(computePhysicalMonitors()) { return spanning }
    return physicalMainMonitor
}

/// The main screen itself. Screen coordinates are flipped around its height, so geometry conversions must use
/// this rather than `mainMonitor`.
var physicalMainMonitor: Monitor {
    if isUnitTest, let monitor = monitorsOverrideForTests?.first(where: \.isMain) ?? monitorsOverrideForTests?.first {
        return monitor
    }
    if isUnitTest { return testMonitor }
    let screens = NSScreen.screens
    // Fallback: If main screen can't be found (e.g., during display reconfiguration),
    // return screens.first or testMonitor to avoid crash
    let screen = screens.withIndex.singleOrNil(where: \.value.isMainScreen) ?? screens.first.map { (0, $0) }
    guard let screen else { return testMonitor }
    return LazyMonitor(monitorAppKitNsScreenScreensId: screen.index + 1, isMain: true, screen.value)
}

// Rebuilding the monitor list from NSScreen on every access is wasteful: `monitors` and
// `sortedMonitors` are hit on every focus change, layout pass, and pointer event. Cache the
// result and invalidate when macOS reports a screen configuration change. Main-thread only:
// NSScreen must be accessed from the main thread anyway, so off-main callers compute fresh.
nonisolated(unsafe) private var monitorsCache: [Monitor]? = nil
nonisolated(unsafe) private var sortedMonitorsCache: [Monitor]? = nil
nonisolated(unsafe) private var monitorsCacheObserver: NSObjectProtocol? = nil

private func computeMonitors() -> [Monitor] {
    let physical = computePhysicalMonitors()
    return spanningMonitor(physical).map { [$0] } ?? physical
}

private func computePhysicalMonitors() -> [Monitor] {
    let screens = NSScreen.screens
    guard !screens.isEmpty else { return [physicalMainMonitor] }
    return screens.withIndex.map { index, screen in
        screen.toMonitor(monitorAppKitNsScreenScreensId: index + 1)
    }
}

var monitors: [Monitor] {
    if isUnitTest, let override = monitorsOverrideForTests {
        return override
    }
    if isUnitTest { return [mainMonitor] }
    guard Thread.isMainThread else { return computeMonitors() }
    if monitorsCacheObserver == nil {
        monitorsCacheObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main,
        ) { _ in
            monitorsCache = nil
            sortedMonitorsCache = nil
        }
    }
    if let cached = monitorsCache { return cached }
    let computed = computeMonitors()
    monitorsCache = computed
    return computed
}

var sortedMonitors: [Monitor] {
    if Thread.isMainThread, !isUnitTest, let cached = sortedMonitorsCache { return cached }
    let sorted = monitors.sorted {
        if $0.rect.minX != $1.rect.minX {
            return $0.rect.minX < $1.rect.minX
        }
        if $0.rect.minY != $1.rect.minY {
            return $0.rect.minY < $1.rect.minY
        }
        return $0.monitorAppKitNsScreenScreensId < $1.monitorAppKitNsScreenScreensId
    }
    if Thread.isMainThread, !isUnitTest { sortedMonitorsCache = sorted }
    return sorted
}
