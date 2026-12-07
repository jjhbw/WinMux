import AppKit
import Common
import Foundation

private let persistedFrozenWorldVersion = 1
private let persistedFrozenWorldFilename = "window-state.json"
@MainActor private var pendingPersistedFrozenWorld: FrozenWorld? = nil
@MainActor private var didRestorePersistedFrozenWorldDuringCurrentSession = false
@MainActor private var pendingPersistedWorkspaceOrder: [String]? = nil

@MainActor private var lastPersistedFrozenWorldData: Data? = nil
@MainActor private var scheduledPersistFrozenWorldTask: Task<Void, Never>? = nil

private struct PersistedFrozenWorldEnvelope: Codable {
    let version: Int
    let world: FrozenWorld
    /// Absent in files written by upstream builds
    var windowSessionId: String? = nil
    /// Workspace names in sidebar order, which is also what numeric workspace shortcuts count by
    var workspaceOrder: [String]? = nil
}

/// Window ids start over after a logout or a reboot, so saved state is only valid within the login session
/// that wrote it. In a later session the same ids belong to unrelated windows.
private func currentWindowSessionId() -> String {
    var bootTime = timeval()
    var size = MemoryLayout<timeval>.size
    sysctlbyname("kern.boottime", &bootTime, &size, nil, 0)
    let session = (CGSessionCopyCurrentDictionary() as? [String: Any])?["kCGSSessionAuditIDKey"] as? Int ?? 0
    return "\(bootTime.tv_sec)-\(session)"
}

/// 'floating-only' keeps the saved state current while WinMux runs, so workspaces also survive a crash,
/// a forced quit or a reinstall, none of which reach the save in beforeTermination.
@MainActor
func schedulePersistFrozenWorldIfFloatingOnly() {
    guard config.floatingOnly, isWinMuxRuntimeReady, pendingPersistedFrozenWorld == nil,
          scheduledPersistFrozenWorldTask == nil
    else { return }
    scheduledPersistFrozenWorldTask = Task { @MainActor in
        try? await Task.sleep(for: .seconds(2))
        scheduledPersistFrozenWorldTask = nil
        guard pendingPersistedFrozenWorld == nil else { return }
        persistFrozenWorldForRestartIfPossible()
    }
}

@MainActor
private func persistedFrozenWorldUrl() throws -> URL {
    let appSupport = try FileManager.default.url(
        for: .applicationSupportDirectory,
        in: .userDomainMask,
        appropriateFor: nil,
        create: true,
    )
    let directory = appSupport.appendingPathComponent(winMuxAppName, isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    return directory.appendingPathComponent(persistedFrozenWorldFilename, isDirectory: false)
}

@MainActor
func persistFrozenWorldForRestartIfPossible() {
    do {
        let url = try persistedFrozenWorldUrl()
        let world = snapshotCurrentFrozenWorld()
        guard !world.windowIds.isEmpty else {
            lastPersistedFrozenWorldData = nil
            try? FileManager.default.removeItem(at: url)
            return
        }
        let data = try JSONEncoder.winMuxDefault.encode(
            PersistedFrozenWorldEnvelope(
                version: persistedFrozenWorldVersion,
                world: world,
                windowSessionId: currentWindowSessionId(),
                workspaceOrder: orderedWorkspacesForPresentation().map(\.name),
            ),
        )
        if data == lastPersistedFrozenWorldData { return }
        try data.write(to: url, options: .atomic)
        lastPersistedFrozenWorldData = data
    } catch {
        // Best effort. Failure to save restart state must not block termination.
    }
}

@discardableResult
@MainActor
func loadPersistedFrozenWorldForStartupIfPresent() -> Bool {
    do {
        let url = try persistedFrozenWorldUrl()
        // A persisted tiling tree would otherwise resize every existing window before the
        // new-window policy gets a chance to keep it floating.
        // 'floating-only' has no tiling tree to restore, only which window belongs to which workspace.
        guard config.automaticallyTileNewWindows || config.floatingOnly else {
            try? FileManager.default.removeItem(at: url)
            return false
        }
        guard FileManager.default.fileExists(atPath: url.path) else { return false }
        let data = try Data(contentsOf: url)
        let envelope = try JSONDecoder().decode(PersistedFrozenWorldEnvelope.self, from: data)
        guard envelope.version == persistedFrozenWorldVersion else { return false }
        if let savedSessionId = envelope.windowSessionId, savedSessionId != currentWindowSessionId() {
            try? FileManager.default.removeItem(at: url)
            return false
        }
        pendingPersistedFrozenWorld = envelope.world
        pendingPersistedWorkspaceOrder = envelope.workspaceOrder
        didRestorePersistedFrozenWorldDuringCurrentSession = false
        return true
    } catch {
        return false
    }
}

@MainActor
func restorePersistedFrozenWorldIfNeeded(newlyDetectedWindow: Window) async throws -> Bool {
    guard let pendingPersistedFrozenWorld else { return false }
    let didRestore = try await restoreFrozenWorldIfNeeded(pendingPersistedFrozenWorld, newlyDetectedWindow: newlyDetectedWindow)
    if didRestore {
        didRestorePersistedFrozenWorldDuringCurrentSession = true
    }
    return didRestore
}

@MainActor
func finalizePersistedFrozenWorldAfterRefresh(aliveWindowIds: Set<UInt32>) {
    guard let world = pendingPersistedFrozenWorld else { return }
    let knownWindowIds = Set(MacWindow.allWindowsMap.keys)
    if world.windowIds.isSubset(of: knownWindowIds) ||
        world.windowIds.isDisjoint(with: aliveWindowIds) ||
        (didRestorePersistedFrozenWorldDuringCurrentSession &&
            !world.windowIds.isSubset(of: aliveWindowIds))
    {
        pendingPersistedFrozenWorld = nil
        didRestorePersistedFrozenWorldDuringCurrentSession = false
        lastPersistedFrozenWorldData = nil
        // Workspaces are recreated as their windows are detected, so their order is only settled now
        if let order = pendingPersistedWorkspaceOrder {
            winMuxWorkspaceState.applyWorkspaceOrder(byName: order)
        }
        pendingPersistedWorkspaceOrder = nil
        try? FileManager.default.removeItem(at: persistedFrozenWorldUrl())
    }
}
