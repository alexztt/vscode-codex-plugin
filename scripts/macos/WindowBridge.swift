import AppKit
import ApplicationServices

func bridgeEvent(_ type: String, _ message: String) {
    if let data = try? JSONSerialization.data(withJSONObject: ["type": type, "message": message]) {
        FileHandle.standardOutput.write(data + Data([10]))
    }
}

func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
    var value: CFTypeRef?
    return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
}

func elements(_ element: AXUIElement, _ name: String) -> [AXUIElement] {
    attribute(element, name) as? [AXUIElement] ?? []
}

func windowFrame(_ element: AXUIElement) -> WindowFrame? {
    guard let position = attribute(element, kAXPositionAttribute), CFGetTypeID(position) == AXValueGetTypeID(),
          let size = attribute(element, kAXSizeAttribute), CFGetTypeID(size) == AXValueGetTypeID() else { return nil }
    var point = CGPoint.zero
    var dimensions = CGSize.zero
    guard AXValueGetValue(position as! AXValue, .cgPoint, &point),
          AXValueGetValue(size as! AXValue, .cgSize, &dimensions) else { return nil }
    return WindowFrame(x: point.x, y: point.y, width: dimensions.width, height: dimensions.height)
}

func setAttribute(_ element: AXUIElement, _ name: String, _ value: CFTypeRef) throws {
    let error = AXUIElementSetAttributeValue(element, name as CFString, value)
    guard error == .success else { throw BridgeFailure("无法调整 Codex 窗口（macOS 辅助功能错误 \(error.rawValue)），已保留恢复信息。") }
}

func setFrame(_ window: AXUIElement, _ frame: WindowFrame) throws {
    guard windowFrame(window) != frame else { return }
    var position = CGPoint(x: frame.x, y: frame.y)
    var size = CGSize(width: frame.width, height: frame.height)
    try setAttribute(window, kAXSizeAttribute, AXValueCreate(.cgSize, &size)!)
    try setAttribute(window, kAXPositionAttribute, AXValueCreate(.cgPoint, &position)!)
}

func requireAccessibility(prompt: Bool) throws {
    AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), 0.3)
    let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: prompt] as CFDictionary
    guard AXIsProcessTrustedWithOptions(options) else {
        throw BridgeFailure("请在“系统设置 → 隐私与安全性 → 辅助功能”中允许 VS Code 或 codex-window-bridge 控制电脑，然后重新加载 VS Code 并点击“重新连接”。")
    }
}

func windowInfo() -> [[String: Any]] {
    CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
}

func windowID(_ window: AXUIElement, pid: Int32, info: [[String: Any]]) -> UInt32? {
    guard let frame = windowFrame(window) else { return nil }
    let matches = info.filter {
        guard ($0[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == pid,
              ($0[kCGWindowLayer as String] as? NSNumber)?.intValue == 0,
              let bounds = $0[kCGWindowBounds as String] as? NSDictionary,
              let rect = CGRect(dictionaryRepresentation: bounds) else { return false }
        return frame.matches(WindowFrame(x: rect.minX, y: rect.minY, width: rect.width, height: rect.height))
    }
    guard matches.count == 1 else { return nil }
    return (matches[0][kCGWindowNumber as String] as? NSNumber)?.uint32Value
}

func standardWindows(_ app: AXUIElement) -> [AXUIElement] {
    elements(app, kAXWindowsAttribute).filter {
        (attribute($0, kAXSubroleAttribute) as? String) == kAXStandardWindowSubrole
    }
}

func restoreWindow(_ saved: SavedWindow) throws {
    guard let current = ProcessIdentity.current(pid: saved.target.pid) else {
        if saved.target.isAlive { throw BridgeFailure("无法核验 Codex 进程身份，已保留恢复信息。") }
        return
    }
    guard current == saved.target else { return }
    let info = windowInfo()
    guard info.contains(where: {
        ($0[kCGWindowNumber as String] as? NSNumber)?.uint32Value == saved.windowID &&
        ($0[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == saved.target.pid
    }) else { return }
    try requireAccessibility(prompt: false)
    let app = AXUIElementCreateApplication(saved.target.pid)
    if attribute(app, kAXHiddenAttribute) as? Bool == true {
        try setAttribute(app, kAXHiddenAttribute, kCFBooleanFalse)
    }
    let windows = standardWindows(app)
    guard let window = windows.first(where: { windowID($0, pid: saved.target.pid, info: info) == saved.windowID }) else {
        throw BridgeFailure("无法定位需要恢复的 Codex 窗口，已保留恢复信息。")
    }
    if attribute(window, "AXFullScreen") as? Bool == true {
        throw BridgeFailure("请先退出 Codex 全屏模式，再恢复独立窗口；已保留恢复信息。")
    }
    if attribute(window, kAXMinimizedAttribute) as? Bool == true {
        try setAttribute(window, kAXMinimizedAttribute, kCFBooleanFalse)
    }
    try setFrame(window, saved.frame)
    try setAttribute(window, kAXMinimizedAttribute, saved.minimized ? kCFBooleanTrue : kCFBooleanFalse)
    try setAttribute(app, kAXHiddenAttribute, saved.hidden ? kCFBooleanTrue : kCFBooleanFalse)

}

struct HostDocument {
    let pid: Int32
    let window: AXUIElement
    let document: AXUIElement

    var isActive: Bool {
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
              attribute(window, kAXMinimizedAttribute) as? Bool != true else { return false }
        let application = AXUIElementCreateApplication(pid)
        for name in [kAXFocusedWindowAttribute, kAXMainWindowAttribute] {
            if let focused = attribute(application, name), CFGetTypeID(focused) == AXUIElementGetTypeID(), CFEqual(focused, window) { return true }
        }
        let info = windowInfo()
        guard let hostID = windowID(window, pid: pid, info: info) else { return false }
        let front = info.first {
            ($0[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == pid &&
            ($0[kCGWindowLayer as String] as? NSNumber)?.intValue == 0 &&
            ($0[kCGWindowIsOnscreen as String] as? Bool) == true
        }
        return (front?[kCGWindowNumber as String] as? NSNumber)?.uint32Value == hostID
    }
}

func findHostDocument(_ marker: String) -> HostDocument? {
    let deadline = Date().addingTimeInterval(3)
    for bundle in ["com.microsoft.VSCode", "com.microsoft.VSCodeInsiders"] {
        for app in NSRunningApplication.runningApplications(withBundleIdentifier: bundle) {
            let application = AXUIElementCreateApplication(app.processIdentifier)
            AXUIElementSetMessagingTimeout(application, 0.3)
            _ = AXUIElementSetAttributeValue(application, "AXManualAccessibility" as CFString, kCFBooleanTrue)
            for window in elements(application, kAXWindowsAttribute) {
                var stack = [(window, 0)]
                var visited = 0
                while let (element, depth) = stack.popLast(), visited < 20_000, Date() < deadline {
                    visited += 1
                    if [kAXDescriptionAttribute, kAXTitleAttribute, kAXIdentifierAttribute].contains(where: {
                        attribute(element, $0) as? String == marker
                    }), windowFrame(element)?.isUsable == true {
                        return HostDocument(pid: app.processIdentifier, window: window, document: element)
                    }
                    if depth < 40 { stack.append(contentsOf: elements(element, kAXChildrenAttribute).reversed().map { ($0, depth + 1) }) }
                }
            }
        }
    }
    return nil
}

final class WindowBridge {
    private let marker: String
    private let owner: ProcessIdentity
    private let store: StateStore
    private let target: ProcessIdentity
    private let targetApplication: AXUIElement
    private let targetWindow: AXUIElement
    private let targetID: UInt32
    private var host: HostDocument?
    private var waitingSince = Date()
    private var lastStatus = ""
    private var displayWaitingSince: Date?
    private var wasVisible = true

    init(marker: String, owner: ProcessIdentity, store: StateStore) throws {
        self.marker = marker
        self.owner = owner
        self.store = store
        try requireAccessibility(prompt: true)
        let apps = NSRunningApplication.runningApplications(withBundleIdentifier: "com.openai.codex")
        let candidates = apps.flatMap { app in
            standardWindows(AXUIElementCreateApplication(app.processIdentifier)).map { (app, $0) }
        }
        guard !candidates.isEmpty else { throw BridgeFailure("没有找到运行中的 Codex 桌面窗口。请先打开 Codex，然后点击“重新连接”。") }
        guard candidates.count == 1 else { throw BridgeFailure("检测到多个 Codex 主窗口；当前版本只能连接一个主窗口。") }
        let targetApp = candidates[0].0
        targetWindow = candidates[0].1
        targetApplication = AXUIElementCreateApplication(targetApp.processIdentifier)
        guard attribute(targetWindow, "AXFullScreen") as? Bool != true else {
            throw BridgeFailure("请先退出 Codex 全屏模式，再重新连接。")
        }
        guard let identity = ProcessIdentity.current(pid: targetApp.processIdentifier),
              let id = windowID(targetWindow, pid: identity.pid, info: windowInfo()) else {
            throw BridgeFailure("无法识别 Codex 窗口，请确认窗口已显示且未最小化，然后重新连接。")
        }
        target = identity
        targetID = id
        bridgeEvent("status", "正在定位 VS Code 编辑区……")
    }

    func update(visible: Bool) throws {
        guard ProcessIdentity.current(pid: target.pid) == target,
              windowInfo().contains(where: { ($0[kCGWindowNumber as String] as? NSNumber)?.uint32Value == targetID }) else {
            throw BridgeFailure("Codex 窗口已关闭。")
        }
        if attribute(targetWindow, "AXFullScreen") as? Bool == true {
            throw BridgeFailure("请先退出 Codex 全屏模式，再重新连接。")
        }
        if visible && !wasVisible { waitingSince = Date() }
        wasVisible = visible
        if visible && (host == nil || windowFrame(host!.document)?.isUsable != true) {
            host = findHostDocument(marker)
            if host == nil && Date().timeIntervalSince(waitingSince) > 20 {
                throw BridgeFailure("无法定位 VS Code 编辑区，请重新加载 VS Code 并重新打开 Codex 标签。")
            }
        }
        if let host = host, attribute(host.window, "AXFullScreen") as? Bool == true {
            throw BridgeFailure("请先退出 VS Code 全屏模式，再重新连接 Codex。")
        }
        _ = try store.withLock {
            var saved = try store.read()
            if let previous = saved, previous.target != target || previous.windowID != targetID {
                if previous.owner.isAlive { throw BridgeFailure("另一个 VS Code 窗口正在管理不同的 Codex 窗口。") }
                try store.restore(marker: nil, owner: nil, restoreWindow)
                saved = nil
            }
            let owns = saved?.owns(marker: marker, owner: owner) == true
            let hostActive = host?.isActive == true
            let targetActive = NSWorkspace.shared.frontmostApplication?.processIdentifier == target.pid
            let frame = host.flatMap { windowFrame($0.document) }
            switch BridgeAction.decide(visible: visible, hostActive: hostActive, targetActive: targetActive,
                                       ownsWindow: owns, frame: frame) {
            case .follow:
                if saved == nil {
                    guard let original = windowFrame(targetWindow) else { throw BridgeFailure("无法读取 Codex 窗口位置。") }
                    saved = SavedWindow(target: target, windowID: targetID, frame: original,
                                        minimized: attribute(targetWindow, kAXMinimizedAttribute) as? Bool == true,
                                        hidden: attribute(targetApplication, kAXHiddenAttribute) as? Bool == true,
                                        owner: owner, ownerMarker: marker)
                    try store.write(saved!)
                } else if !owns {
                    saved = saved!.claimed(marker: marker, owner: owner)
                    try store.write(saved!)
                }
                if attribute(targetApplication, kAXHiddenAttribute) as? Bool == true {
                    try setAttribute(targetApplication, kAXHiddenAttribute, kCFBooleanFalse)
                }
                if attribute(targetWindow, kAXMinimizedAttribute) as? Bool == true {
                    try setAttribute(targetWindow, kAXMinimizedAttribute, kCFBooleanFalse)
                }
                try setFrame(targetWindow, frame!)
                let info = windowInfo()
                let hostID = host.flatMap { windowID($0.window, pid: $0.pid, info: info) }
                let ordered = info.compactMap { ($0[kCGWindowNumber as String] as? NSNumber)?.uint32Value }
                let aboveHost = hostID.map { WindowOrder.isAbove(target: targetID, host: $0, ordered: ordered) } ?? false
                if hostActive {
                    if !aboveHost {
                        let result = AXUIElementPerformAction(targetWindow, kAXRaiseAction as CFString)
                        if result != .success { throw BridgeFailure("无法将 Codex 窗口显示在编辑区。") }
                        let raised = windowInfo().compactMap { ($0[kCGWindowNumber as String] as? NSNumber)?.uint32Value }
                        if let hostID = hostID, !WindowOrder.isAbove(target: targetID, host: hostID, ordered: raised) {
                            try setAttribute(targetApplication, kAXFrontmostAttribute, kCFBooleanTrue)
                        }
                    }
                }
                let currentInfo = windowInfo()
                let currentOrder = currentInfo.compactMap { ($0[kCGWindowNumber as String] as? NSNumber)?.uint32Value }
                let onScreen = currentInfo.first { ($0[kCGWindowNumber as String] as? NSNumber)?.uint32Value == targetID }?[kCGWindowIsOnscreen as String] as? Bool == true
                let displayed = onScreen && windowFrame(targetWindow)?.matches(frame!) == true &&
                    hostID.map { WindowOrder.isAbove(target: targetID, host: $0, ordered: currentOrder) } == true
                if displayed {
                    displayWaitingSince = nil
                    status("已连接 Codex。切换 VS Code 窗口时会自动转移。")
                } else {
                    if displayWaitingSince == nil { displayWaitingSince = Date() }
                    if Date().timeIntervalSince(displayWaitingSince!) > 3 {
                        throw BridgeFailure("Codex 窗口未能显示在编辑区前方，请点击“重新连接”重试。")
                    }
                    status("正在显示 Codex 窗口……")
                }
            case .hide:
                if attribute(targetApplication, kAXHiddenAttribute) as? Bool != true {
                    try setAttribute(targetApplication, kAXHiddenAttribute, kCFBooleanTrue)
                }
                displayWaitingSince = nil
                status("Codex 已暂时隐藏，返回此标签后会重新显示。")
            case .idle:
                displayWaitingSince = nil
                if host != nil { status("已找到编辑区，等待此 VS Code 窗口激活……") }
            }
        }
    }

    private func status(_ message: String) {
        if lastStatus != message {
            lastStatus = message
            bridgeEvent("status", message)
        }
    }

    func stop() throws {
        let result: Bool? = try store.withLock(wait: true) {
            try store.restore(marker: marker, owner: owner, restoreWindow)
            return true
        }
        guard result != nil else { throw BridgeFailure("无法取得窗口恢复锁，请稍后运行恢复命令。") }
    }
}
