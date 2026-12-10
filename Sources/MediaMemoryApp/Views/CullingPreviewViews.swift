import AppKit
import AVKit
import SwiftUI

/// A true source-pixel view. At 100%, one image pixel occupies one backing pixel.
/// The caller owns decoding, cancellation, source verification and memory limits.
struct CullingImageView: NSViewRepresentable {
    static let canvasColor = NSColor(white: 0.105, alpha: 1)

    let image: CGImage
    var zoom: Double = 0
    @Binding var center: CGPoint

    func makeCoordinator() -> Coordinator { Coordinator(center: $center) }

    func makeNSView(context: Context) -> PixelScrollView {
        let scroll = PixelScrollView()
        scroll.contentView = CenteredClipView()
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        // Explicit fit/100% controls keep both comparison panes at the same scale.
        scroll.allowsMagnification = false
        scroll.minMagnification = 0.01
        scroll.maxMagnification = 8
        scroll.backgroundColor = Self.canvasColor
        scroll.contentView.backgroundColor = Self.canvasColor
        scroll.drawsBackground = true
        let imageView = NSImageView()
        imageView.imageScaling = .scaleNone
        imageView.imageAlignment = .alignCenter
        scroll.documentView = imageView
        scroll.contentView.postsBoundsChangedNotifications = true
        context.coordinator.observer = NotificationCenter.default.addObserver(
            forName: NSView.boundsDidChangeNotification,
            object: scroll.contentView,
            queue: .main
        ) { [weak scroll, weak coordinator = context.coordinator] _ in
            MainActor.assumeIsolated {
                guard let scroll, let coordinator, !coordinator.isUpdating,
                      [.scrollWheel, .leftMouseDragged].contains(NSApp.currentEvent?.type),
                      scroll.documentView?.bounds.width ?? 0 > 0 else { return }
                let rect = scroll.documentVisibleRect
                let size = scroll.documentView!.bounds.size
                let value = CGPoint(x: rect.midX / size.width, y: rect.midY / size.height)
                guard abs(value.x - coordinator.center.wrappedValue.x) > 0.001
                        || abs(value.y - coordinator.center.wrappedValue.y) > 0.001 else { return }
                coordinator.center.wrappedValue = value
            }
        }
        return scroll
    }

    func updateNSView(_ scroll: PixelScrollView, context: Context) {
        let coordinator = context.coordinator
        coordinator.center = $center
        coordinator.isUpdating = true
        defer { coordinator.isUpdating = false }
        let identity = ObjectIdentifier(image)
        let scale = scroll.window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        if coordinator.imageID != identity || coordinator.backingScale != scale {
            coordinator.imageID = identity
            coordinator.backingScale = scale
            let size = NSSize(width: CGFloat(image.width) / scale, height: CGFloat(image.height) / scale)
            let view = scroll.documentView as! NSImageView
            view.image = NSImage(cgImage: image, size: size)
            view.frame = NSRect(origin: .zero, size: size)
        }
        scroll.fitImage = zoom == 0
        if zoom == 0 {
            scroll.fitToWindow()
        } else if abs(scroll.magnification - zoom) > 0.001 {
            scroll.setMagnification(zoom, centeredAt: NSPoint(
                x: center.x * scroll.documentView!.bounds.width,
                y: center.y * scroll.documentView!.bounds.height
            ))
        }
        if zoom != 0, let view = scroll.documentView {
            let rect = scroll.documentVisibleRect
            let point = NSPoint(
                x: max(0, center.x * view.bounds.width - rect.width / 2),
                y: max(0, center.y * view.bounds.height - rect.height / 2)
            )
            scroll.contentView.scroll(to: point)
            scroll.reflectScrolledClipView(scroll.contentView)
        }
    }

    static func dismantleNSView(_ view: PixelScrollView, coordinator: Coordinator) {
        if let observer = coordinator.observer { NotificationCenter.default.removeObserver(observer) }
        coordinator.observer = nil
    }

    final class PixelScrollView: NSScrollView {
        var fitImage = true
        override func layout() {
            super.layout()
            if fitImage { fitToWindow() }
        }
        func fitToWindow() {
            guard let size = documentView?.bounds.size, size.width > 0, size.height > 0,
                  contentSize.width > 0, contentSize.height > 0 else { return }
            let value = max(0.01, min(contentSize.width / size.width, contentSize.height / size.height))
            if abs(magnification - value) > 0.001 { magnification = value }
        }
    }

    final class CenteredClipView: NSClipView {
        override func constrainBoundsRect(_ proposedBounds: NSRect) -> NSRect {
            var result = super.constrainBoundsRect(proposedBounds)
            guard let documentView else { return result }
            if proposedBounds.width > documentView.frame.width {
                result.origin.x = (documentView.frame.width - proposedBounds.width) / 2
            }
            if proposedBounds.height > documentView.frame.height {
                result.origin.y = (documentView.frame.height - proposedBounds.height) / 2
            }
            return result
        }
    }

    @MainActor final class Coordinator {
        var center: Binding<CGPoint>
        var imageID: ObjectIdentifier?
        var backingScale: CGFloat = 0
        var observer: NSObjectProtocol?
        var isUpdating = false
        init(center: Binding<CGPoint>) { self.center = center }
    }
}

struct CullingVideoView: NSViewRepresentable {
    let player: AVPlayer
    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.player = player
        return view
    }
    func updateNSView(_ view: AVPlayerView, context: Context) {
        if view.player !== player { view.player = player }
    }
}
