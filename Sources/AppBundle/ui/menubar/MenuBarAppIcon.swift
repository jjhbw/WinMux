import AppKit
import SwiftUI

/// A compact rendering of the windows in the app icon.
struct MenuBarAppIcon: View {
    @EnvironmentObject private var viewModel: TrayMenuModel

    var body: some View {
        let isColor = viewModel.experimentalUISettings.iconAppearance == .color
        menuBarIconImage(isColor: isColor)
            .renderingMode(isColor ? .original : .template)
            .accessibilityLabel("WinMux")
    }
}

/// Local builds are made without Xcode's asset-catalog compiler, so the icons ship as loose SVG
/// resources in the bundle. Falls back to the asset catalog for Xcode builds.
@MainActor
private func menuBarIconImage(isColor: Bool) -> Image {
    let name = isColor ? "menu-bar-icon" : "menu-bar-icon-monochrome"
    if let url = Bundle.main.url(forResource: name, withExtension: "svg"), let image = NSImage(contentsOf: url) {
        image.isTemplate = !isColor
        return Image(nsImage: image)
    }
    return Image(isColor ? "MenuBarIcon" : "MenuBarIconMonochrome")
}
