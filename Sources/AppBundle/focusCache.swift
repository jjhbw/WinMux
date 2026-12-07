import Common
import Foundation

@MainActor private var lastKnownNativeFocusedWindowId: UInt32? = nil

@MainActor private struct WorkspaceProjectFocusHold {
    let projectId: WorkspaceProjectId
    let expiresAt: Date
}

@MainActor private var workspaceProjectFocusHold: WorkspaceProjectFocusHold? = nil

@MainActor
func resetFocusCacheForTests() {
    lastKnownNativeFocusedWindowId = nil
    workspaceProjectFocusHold = nil
    resetNewWindowReturnTargetForTests()
}

@MainActor
func holdFocusOnWorkspaceProject(_ projectId: WorkspaceProjectId, for duration: TimeInterval) {
    workspaceProjectFocusHold = WorkspaceProjectFocusHold(
        projectId: projectId,
        expiresAt: Date().addingTimeInterval(duration),
    )
}

@MainActor
func clearFocusOnWorkspaceProjectHold(_ projectId: WorkspaceProjectId? = nil) {
    guard projectId == nil || workspaceProjectFocusHold?.projectId == projectId else { return }
    workspaceProjectFocusHold = nil
}

@MainActor
private func activeWorkspaceProjectFocusHold(now: Date = .now) -> WorkspaceProjectFocusHold? {
    guard let hold = workspaceProjectFocusHold else { return nil }
    if hold.expiresAt <= now {
        workspaceProjectFocusHold = nil
        return nil
    }
    return hold
}

@MainActor
private func shouldIgnoreNativeFocusDuringProjectHold(_ nativeFocused: Window?) -> Bool {
    guard let hold = activeWorkspaceProjectFocusHold(),
          let nativeFocused
    else {
        return false
    }
    return nativeFocused.visualWorkspace?.projectId != hold.projectId
}

/// 'switch-workspace-on-app-activation = false'. An app was activated from outside WinMux (Dock, Cmd-Tab, a
/// launcher) and macOS focused one of its windows that lives on a hidden workspace. Don't follow it there, so
/// that a window the user opens next lands on the workspace they are looking at.
///
/// Focus changes that WinMux makes itself show the target workspace before the native focus arrives, so they
/// never get here.
@MainActor
private func shouldStayInsteadOfFollowingNativeFocus(_ nativeFocused: Window?) -> Bool {
    guard !config.switchWorkspaceOnAppActivation,
          let workspace = nativeFocused?.visualWorkspace
    else { return false }
    return !workspace.isVisible
}

/// The data should flow (from nativeFocused to focused) and
///                      (from nativeFocused to lastKnownNativeFocusedWindowId)
/// Alternative names: takeFocusFromMacOs, syncFocusFromMacOs
@MainActor func updateFocusCache(_ nativeFocused: Window?) {
    if nativeFocused?.parent is MacosPopupWindowsContainer {
        return
    }
    let lastKnownNativeFocusedWindowIdBefore = lastKnownNativeFocusedWindowId
    if shouldIgnoreNativeFocusDuringProjectHold(nativeFocused) {
        lastKnownNativeFocusedWindowId = nil
        debugFocusLog(
            "updateFocusCache ignoredProjectHold event=\(refreshSessionEvent.prettyDescription) nativeFocused=\(nativeFocused?.windowId.description ?? "nil") lastKnownNative=\(lastKnownNativeFocusedWindowIdBefore?.description ?? "nil") heldProject=\(activeWorkspaceProjectFocusHold()?.projectId.rawValue ?? "nil") logicalFocus=\(debugDescribe(focus))"
        )
        return
    }
    if nativeFocused?.windowId != lastKnownNativeFocusedWindowId {
        if shouldStayInsteadOfFollowingNativeFocus(nativeFocused) {
            // Remember the window so the same activation isn't reconsidered on every refresh
            lastKnownNativeFocusedWindowId = nativeFocused?.windowId
            (nativeFocused?.app as? MacApp)?.lastNativeFocusedWindowId = nativeFocused?.windowId
            return
        }
        let focusBefore = focus
        if nativeFocused?.focusWindow() == true, let nativeFocused {
            recordNativeActivationFocusJump(from: focusBefore, to: nativeFocused)
        }
        lastKnownNativeFocusedWindowId = nativeFocused?.windowId
    }
    (nativeFocused?.app as? MacApp)?.lastNativeFocusedWindowId = nativeFocused?.windowId
    debugFocusLog(
        "updateFocusCache event=\(refreshSessionEvent.prettyDescription) nativeFocused=\(nativeFocused?.windowId.description ?? "nil") lastKnownNative=\(lastKnownNativeFocusedWindowIdBefore?.description ?? "nil") -> \(lastKnownNativeFocusedWindowId?.description ?? "nil") logicalFocus=\(debugDescribe(focus))"
    )
}
