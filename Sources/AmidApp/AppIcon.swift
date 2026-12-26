import SwiftUI
import AppKit
import AmidCore

/// Icons of running apps, as macOS already has them. Amid never opens an app or a folder to find one.
@MainActor final class AppIcons {
    static let shared = AppIcons()
    private var images: [String: NSImage] = [:]
    private var lastLook: ContinuousClock.Instant?
    /// Nil for anything that isn't a running app. Looks at the running apps again at most every 30 seconds.
    func image(for id: String) -> NSImage? {
        guard id.hasPrefix("bundle:") else { return nil }
        let key = Self.key(id)
        if let image = images[key] { return image }
        if let lastLook, ContinuousClock.now - lastLook < .seconds(30) { return nil }
        lastLook = .now
        for app in NSWorkspace.shared.runningApplications {
            guard let path = app.bundleURL?.path else { continue }
            let key = Self.key(ApplicationIdentity.canonical("bundle:" + path))
            // A helper inside another app belongs to that app, which has its own icon.
            guard images[key] == nil, path.components(separatedBy: ".app/").count == 1, let icon = app.icon else { continue }
            images[key] = Self.small(icon)
        }
        return images[key]
    }
    var isEmpty: Bool { images.isEmpty }
    func forget() { images.removeAll(); lastLook = nil }
    /// Safari and other apps in a Cryptex have one path for the kernel and another for the rest of macOS.
    static func key(_ id: String) -> String { id.range(of: "/Cryptexes/").map { String(id[$0.upperBound...]) } ?? id }
    /// One bitmap for a 20-point icon, not every size up to 1,024 pixels.
    private static func small(_ icon: NSImage) -> NSImage {
        let size = NSSize(width: 20, height: 20)
        guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 40, pixelsHigh: 40, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                            isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return icon }
        bitmap.size = size
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
        icon.draw(in: NSRect(origin: .zero, size: size))
        NSGraphicsContext.restoreGraphicsState()
        let image = NSImage(size: size); image.addRepresentation(bitmap)
        return image
    }
}

/// An app's own icon, or a symbol for what kind of program it is.
struct AppIcon: View {
    let id: String
    let kind: GroupKind
    private var symbol: String {
        if id.hasPrefix("simruntime:") { return "iphone" }
        switch kind {
        case .app: return "macwindow"
        case .developer: return "terminal"
        case .system, .background: return "gearshape"
        }
    }
    var body: some View {
        Group {
            if let image = AppIcons.shared.image(for: id) { Image(nsImage: image) }
            else { Image(systemName: symbol).foregroundStyle(.secondary) }
        }.frame(width: 20, height: 20).accessibilityHidden(true)
    }
}
