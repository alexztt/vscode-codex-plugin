import AppKit
import ApplicationServices

@main
struct WindowFixture {
    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        let names = CommandLine.arguments[1] == "host" ? ["first", "second"] : ["target"]
        var windows: [String: NSWindow] = [:]
        for (index, name) in names.enumerated() {
            let frame = NSRect(x: -2400 + index * 800, y: -900, width: name == "target" ? 500 : 640, height: 420)
            let window = NSWindow(contentRect: frame, styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
            window.title = "测试窗口 \(name)"
            window.isReleasedWhenClosed = false
            window.contentView!.setAccessibilityElement(true)
            window.contentView!.setAccessibilityRole(.group)
            window.contentView!.setAccessibilityIdentifier(name)
            window.orderFrontRegardless()
            windows[name] = window
        }
        let height = NSScreen.screens.first?.frame.height ?? 0
        _ = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { _ in
            var status: [String: Any] = ["pid": getpid(), "hidden": NSRunningApplication.current.isHidden,
                                      "frontmostPID": NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0,
                                      "keyWindow": app.keyWindow?.windowNumber ?? 0]
            for (name, window) in windows {
                let frame = window.frame
                let content = window.contentRect(forFrameRect: frame)
                status[name] = [
                    "id": window.windowNumber,
                    "frame": ["x": frame.minX, "y": height - frame.maxY, "width": frame.width, "height": frame.height],
                    "content": ["x": content.minX, "y": height - content.maxY, "width": content.width, "height": content.height]
                ]
            }
            let data = try! JSONSerialization.data(withJSONObject: status)
            FileHandle.standardOutput.write(data + Data([10]))
        }
        DispatchQueue.global().async {
            while let line = readLine() {
                DispatchQueue.main.async {
                    if let window = windows[line] {
                        window.makeKeyAndOrderFront(nil)
                        app.activate(ignoringOtherApps: true)
                    } else if line.hasPrefix("restore:"), let pid = Int32(line.dropFirst(8)) {
                        NSRunningApplication(processIdentifier: pid)?.activate(options: [])
                    } else if line == "stop" {
                        app.terminate(nil)
                    }
                }
            }
        }
        app.run()
    }
}
