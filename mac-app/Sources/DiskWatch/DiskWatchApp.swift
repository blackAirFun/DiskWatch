import AppKit
import SwiftUI

/// 菜单栏只有一个图标,异常时亮红点;点开是今日总量 + 进程排行卡片。
/// 不进 Dock、不占任务栏,后台每分钟醒一次。
@main
struct DiskWatchApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var monitor = Monitor()

    var body: some Scene {
        MenuBarExtra {
            PopoverView(monitor: monitor)
        } label: {
            if monitor.isAlert {
                Image(nsImage: Self.makeAlertIcon())
                    .renderingMode(.original)
            } else {
                Image(systemName: "internaldrive")
            }
        }
        .menuBarExtraStyle(.window)
    }

    /// 在 18x18 像素框内绘制带红点的非模板图标,避免被系统变成黑白或裁切。
    private static func makeAlertIcon() -> NSImage {
        let size = NSSize(width: 18, height: 18)
        let image = NSImage(size: size, flipped: false) { rect in
            let appearance = NSApp?.effectiveAppearance ?? NSAppearance.currentDrawing()
            appearance.performAsCurrentDrawingAppearance {
                if let symbol = NSImage(systemSymbolName: "internaldrive", accessibilityDescription: "DiskWatch 报警") {
                    let config = NSImage.SymbolConfiguration(pointSize: 13.5, weight: .regular)
                    let configured = symbol.withSymbolConfiguration(config) ?? symbol
                    let tinted = configured.copy() as! NSImage
                    tinted.lockFocus()
                    NSColor.labelColor.set()
                    NSRect(origin: .zero, size: tinted.size).fill(using: .sourceAtop)
                    tinted.unlockFocus()

                    let iconSize = configured.size
                    let origin = NSPoint(
                        x: (rect.width - iconSize.width) / 2 - 1,
                        y: (rect.height - iconSize.height) / 2
                    )
                    tinted.draw(
                        in: NSRect(origin: origin, size: iconSize),
                        from: .zero,
                        operation: .sourceOver,
                        fraction: 1.0
                    )
                }

                let dotSize: CGFloat = 5.5
                let dotRect = NSRect(
                    x: rect.maxX - dotSize - 0.5,
                    y: rect.maxY - dotSize - 1.5,
                    width: dotSize,
                    height: dotSize
                )
                NSColor.systemRed.setFill()
                NSBezierPath(ovalIn: dotRect).fill()
            }
            return true
        }
        image.isTemplate = false
        return image
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)   // 不显示 Dock 图标
    }
}
