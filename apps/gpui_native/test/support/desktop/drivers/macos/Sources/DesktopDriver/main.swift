import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import ScreenCaptureKit

struct DriverError: Error, CustomStringConvertible {
    let description: String
}

struct WindowInfo {
    let id: CGWindowID
    let ownerPID: pid_t
    let ownerName: String
    let bounds: CGRect
    let title: String
}

struct ActivationState {
    let ready: Bool
    let appActive: Bool
    let axFrontmost: Bool
    let axWindowFound: Bool
    let focusedMatches: Bool
    let isMain: Bool
    let frame: CGRect
    let content: CGRect
    let covering: [WindowInfo]
}

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(1)
}

func parseWindowInfo(_ value: [String: Any]) -> WindowInfo? {
    guard
        let number = value[kCGWindowNumber as String] as? NSNumber,
        let ownerPID = value[kCGWindowOwnerPID as String] as? NSNumber,
        let boundsValue = value[kCGWindowBounds as String] as? [String: Any],
        let bounds = CGRect(dictionaryRepresentation: boundsValue as CFDictionary),
        let layer = value[kCGWindowLayer as String] as? NSNumber,
        layer.intValue == 0
    else { return nil }

    let alpha = (value[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1.0
    guard alpha > 0, bounds.width > 0, bounds.height > 0 else { return nil }

    return WindowInfo(
        id: CGWindowID(number.uint32Value),
        ownerPID: pid_t(ownerPID.int32Value),
        ownerName: value[kCGWindowOwnerName as String] as? String ?? "",
        bounds: bounds,
        title: value[kCGWindowName as String] as? String ?? ""
    )
}

func windows() throws -> [WindowInfo] {
    guard let values = CGWindowListCopyWindowInfo(
        [.optionOnScreenOnly, .excludeDesktopElements],
        kCGNullWindowID
    ) as? [[String: Any]] else {
        throw DriverError(description: "unable to enumerate windows")
    }

    return values.compactMap(parseWindowInfo)
}

func coveringWindows(above windowID: CGWindowID, intersecting frame: CGRect) -> [WindowInfo] {
    guard let values = CGWindowListCopyWindowInfo(
        [.optionOnScreenAboveWindow, .excludeDesktopElements],
        windowID
    ) as? [[String: Any]] else {
        return []
    }

    return values.compactMap(parseWindowInfo).filter { $0.bounds.intersects(frame) }
}

/// Prints whether process `pid` has a window titled `title` (`on_screen`, `off_screen` or
/// `missing`) and whether the process is the active application (`active`, `inactive`).
func windowPresence(pid: String, title: String) throws {
    guard let pid = pid_t(pid) else { throw DriverError(description: "invalid pid: \(pid)") }
    guard let values = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]] else {
        throw DriverError(description: "unable to enumerate windows")
    }
    let matches = values.filter {
        ($0[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == pid
            && ($0[kCGWindowName as String] as? String) == title
    }
    let onScreen = matches.contains { ($0[kCGWindowIsOnscreen as String] as? Bool) == true }
    let presence = matches.isEmpty ? "missing" : (onScreen ? "on_screen" : "off_screen")
    let active = NSRunningApplication(processIdentifier: pid)?.isActive == true
    print("\(presence)\t\(active ? "active" : "inactive")")
}

func window(id: String) throws -> WindowInfo {
    guard let parsed = UInt32(id), let match = try windows().first(where: { $0.id == parsed }) else {
        throw DriverError(description: "window not found: \(id)")
    }
    return match
}

func axAttribute(_ element: AXUIElement, _ attribute: String) -> CFTypeRef? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else {
        return nil
    }
    return value
}

func axString(_ element: AXUIElement, _ attribute: String) -> String? {
    axAttribute(element, attribute) as? String
}

func axBool(_ element: AXUIElement, _ attribute: String) -> Bool? {
    guard let value = axAttribute(element, attribute) else { return nil }
    if let flag = value as? Bool { return flag }
    if let number = value as? NSNumber { return number.boolValue }
    return nil
}

func axPoint(_ value: CFTypeRef?) -> CGPoint? {
    guard let value else { return nil }
    var point = CGPoint.zero
    return AXValueGetValue(value as! AXValue, .cgPoint, &point) ? point : nil
}

func axSize(_ value: CFTypeRef?) -> CGSize? {
    guard let value else { return nil }
    var size = CGSize.zero
    return AXValueGetValue(value as! AXValue, .cgSize, &size) ? size : nil
}

func axFrame(_ element: AXUIElement) -> CGRect? {
    guard let origin = axPoint(axAttribute(element, kAXPositionAttribute as String)),
          let size = axSize(axAttribute(element, kAXSizeAttribute as String)),
          size.width > 0, size.height > 0
    else { return nil }
    return CGRect(origin: origin, size: size)
}

func frameDistance(_ lhs: CGRect, _ rhs: CGRect) -> Double {
    Double(
        abs(lhs.minX - rhs.minX) + abs(lhs.minY - rhs.minY)
            + abs(lhs.width - rhs.width) + abs(lhs.height - rhs.height)
    )
}

func framesMatchWithinAnimationTolerance(_ lhs: CGRect, _ rhs: CGRect) -> Bool {
    abs(lhs.minX - rhs.minX) <= 12
        && abs(lhs.minY - rhs.minY) <= 12
        && abs(lhs.width - rhs.width) <= 12
        && abs(lhs.height - rhs.height) <= 12
}

/// Non-minimized Accessibility windows for `ownerPID` matching `title`, preserving
/// AppKit's front-to-back order. Returns `nil` when `kAXWindowsAttribute` is unavailable.
func liveAXWindows(ownerPID: pid_t, title: String) -> [AXUIElement]? {
    let app = AXUIElementCreateApplication(ownerPID)
    guard let axWindows = axAttribute(app, kAXWindowsAttribute as String) as? [AXUIElement] else {
        return nil
    }
    return axWindows.filter {
        axString($0, kAXTitleAttribute as String) == title
            && axBool($0, kAXMinimizedAttribute as String) != true
    }
}

func accessibilityWindow(_ info: WindowInfo) -> AXUIElement? {
    guard let liveAX = liveAXWindows(ownerPID: info.ownerPID, title: info.title), !liveAX.isEmpty else {
        return nil
    }
    guard liveAX.count > 1 else { return liveAX[0] }

    let samePIDCG = ((try? windows()) ?? []).filter {
        $0.ownerPID == info.ownerPID && $0.title == info.title
    }
    let cgRank = samePIDCG.firstIndex(where: { $0.id == info.id })

    // Both on-screen CGWindowList and non-minimized kAXWindowsAttribute are ordered
    // front-to-back; when the frames match at the same z-order rank, prefer exact rank
    // so identical-title, identical-frame siblings map 1-to-1 instead of aliasing.
    if let cgRank, liveAX.indices.contains(cgRank) {
        let candidate = liveAX[cgRank]
        if let frame = axFrame(candidate) {
            if framesMatchWithinAnimationTolerance(frame, info.bounds) {
                return candidate
            }
        } else {
            return candidate
        }
    }

    let targetRank = cgRank ?? 0
    return liveAX.enumerated().min { left, right in
        let leftDist = axFrame(left.element).map { frameDistance($0, info.bounds) } ?? .infinity
        let rightDist = axFrame(right.element).map { frameDistance($0, info.bounds) } ?? .infinity
        if abs(leftDist - rightDist) > 12 {
            return leftDist < rightDist
        }
        return abs(left.offset - targetRank) < abs(right.offset - targetRank)
    }?.element
}

/// Logical window frame: prefers Accessibility position/size over CGWindowBounds because
/// macOS animates CGWindowBounds with a spring zoom for ~200ms after a window opens while
/// AX already reports the true logical frame.
func windowFrame(_ info: WindowInfo) -> CGRect {
    if let axWindow = accessibilityWindow(info), let frame = axFrame(axWindow) {
        return frame
    }
    return info.bounds
}

func contentBounds(_ info: WindowInfo) -> CGRect {
    guard let axWindow = accessibilityWindow(info) else { return info.bounds }
    let frame = axFrame(axWindow) ?? info.bounds
    guard let children = axAttribute(axWindow, kAXChildrenAttribute as String) as? [AXUIElement] else {
        return frame
    }

    for child in children {
        guard axString(child, kAXRoleAttribute as String) == kAXGroupRole as String,
              let origin = axPoint(axAttribute(child, kAXPositionAttribute as String)),
              let size = axSize(axAttribute(child, kAXSizeAttribute as String)),
              size.height > 0,
              abs(size.width - frame.width) < 1,
              abs(origin.x - frame.minX) < 1,
              origin.y >= frame.minY - 1,
              size.height <= frame.height + 1
        else { continue }
        return CGRect(origin: origin, size: size)
    }
    return frame
}

func activationState(_ info: WindowInfo) -> ActivationState {
    let app = AXUIElementCreateApplication(info.ownerPID)
    let appActive = NSRunningApplication(processIdentifier: info.ownerPID)?.isActive == true
    let axFrontmost = axBool(app, kAXFrontmostAttribute as String) == true
    let axWindow = accessibilityWindow(info)
    let frame = axWindow.flatMap(axFrame) ?? info.bounds
    let content = contentBounds(info)
    let focusedWindow = axAttribute(app, kAXFocusedWindowAttribute as String)
    let focusedMatches: Bool
    if let axWindow, let focusedWindow {
        focusedMatches = CFEqual(focusedWindow, axWindow)
    } else {
        focusedMatches = false
    }
    let isMain = axWindow.flatMap { axBool($0, kAXMainAttribute as String) } ?? false
    let covering = coveringWindows(above: info.id, intersecting: frame)
    let windowReady = axWindow != nil && (focusedMatches || (focusedWindow == nil && isMain))
    let ready = appActive && axFrontmost && windowReady && covering.isEmpty

    return ActivationState(
        ready: ready,
        appActive: appActive,
        axFrontmost: axFrontmost,
        axWindowFound: axWindow != nil,
        focusedMatches: focusedMatches,
        isMain: isMain,
        frame: frame,
        content: content,
        covering: covering
    )
}

func requestActivation(_ info: WindowInfo) {
    let app = AXUIElementCreateApplication(info.ownerPID)
    // Since macOS 14, NSRunningApplication.activate is cooperative and ignored when invoked
    // from an unactivated helper CLI while another app is frontmost; Accessibility's
    // kAXFrontmostAttribute + kAXMainAttribute + kAXRaiseAction reliably bring the target
    // app and window forward across processes.
    _ = AXUIElementSetAttributeValue(app, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
    _ = NSRunningApplication(processIdentifier: info.ownerPID)?.activate(options: [.activateAllWindows])
    if let axWindow = accessibilityWindow(info) {
        _ = AXUIElementSetAttributeValue(axWindow, kAXMainAttribute as CFString, kCFBooleanTrue)
        _ = AXUIElementPerformAction(axWindow, kAXRaiseAction as CFString)
    }
}

func formatRect(_ rect: CGRect) -> String {
    "(\(rect.minX), \(rect.minY), \(rect.width), \(rect.height))"
}

func activate(_ info: WindowInfo) throws -> WindowInfo {
    let initial = activationState(info)
    if initial.ready {
        return info
    }

    let deadline = Date().addingTimeInterval(2.0)
    var lastRequest = Date.distantPast
    var current = info
    var state = initial

    while Date() < deadline {
        if Date().timeIntervalSince(lastRequest) >= 0.15 {
            requestActivation(current)
            lastRequest = Date()
        }
        Thread.sleep(forTimeInterval: 0.015)
        if let refreshed = try? window(id: String(info.id)) {
            current = refreshed
        }
        state = activationState(current)
        if state.ready {
            // Brief settle for WindowServer input routing after a focus/z-order transition.
            Thread.sleep(forTimeInterval: 0.02)
            return (try? window(id: String(info.id))) ?? current
        }
    }

    let front = NSWorkspace.shared.frontmostApplication
    let frontDesc = "\(front?.localizedName ?? "nil")(pid=\(front?.processIdentifier ?? -1))"
    let coveringDesc = state.covering.map {
        "id=\($0.id) pid=\($0.ownerPID) owner=\($0.ownerName) title=\"\($0.title)\" bounds=\(formatRect($0.bounds))"
    }.joined(separator: "; ")

    throw DriverError(
        description: "window activation timed out: id=\(current.id) pid=\(current.ownerPID) title=\"\(current.title)\" "
            + "app_active=\(state.appActive) ax_frontmost=\(state.axFrontmost) frontmost=\(frontDesc) "
            + "ax_window_found=\(state.axWindowFound) focused_matches=\(state.focusedMatches) is_main=\(state.isMain) "
            + "cg_bounds=\(formatRect(current.bounds)) ax_frame=\(formatRect(state.frame)) "
            + "content_bounds=\(formatRect(state.content)) covering=[\(coveringDesc)]"
    )
}

func screenPoint(_ info: WindowInfo, x: String, y: String) throws -> CGPoint {
    guard let x = Double(x), let y = Double(y) else {
        throw DriverError(description: "coordinates must be numbers")
    }
    let content = contentBounds(info)
    return CGPoint(x: content.minX + x, y: content.minY + y)
}

func cleanEventSource() throws -> CGEventSource {
    // Use .privateState instead of .hidSystemState so host modifier keys (e.g. Shift,
    // Command, Caps Lock) or stale HID button state cannot leak into synthetic events.
    guard let source = CGEventSource(stateID: .privateState) else {
        throw DriverError(description: "unable to create event source")
    }
    return source
}

func postMouse(_ type: CGEventType, point: CGPoint, button: CGMouseButton = .left) throws {
    let source = try cleanEventSource()
    guard let event = CGEvent(
        mouseEventSource: source,
        mouseType: type,
        mouseCursorPosition: point,
        mouseButton: button
    ) else {
        throw DriverError(description: "unable to create mouse event")
    }
    event.flags = []
    event.post(tap: .cghidEventTap)
}

func move(windowID: String, x: String, y: String) throws {
    let info = try activate(try window(id: windowID))
    try postMouse(.mouseMoved, point: screenPoint(info, x: x, y: y))
}

func scroll(windowID: String, x: String, y: String, deltaX: String, deltaY: String) throws {
    let info = try activate(try window(id: windowID))
    let point = try screenPoint(info, x: x, y: y)
    let source = try cleanEventSource()
    guard let deltaX = Int32(deltaX), let deltaY = Int32(deltaY),
          abs(Int64(deltaX)) <= 100_000, abs(Int64(deltaY)) <= 100_000,
          let event = CGEvent(
              scrollWheelEvent2Source: source,
              units: .pixel,
              wheelCount: 2,
              wheel1: deltaY,
              wheel2: deltaX,
              wheel3: 0
          )
    else { throw DriverError(description: "invalid scroll delta") }
    try postMouse(.mouseMoved, point: point)
    // Pace pointer move before scroll wheel (matching click): WindowServer resolves the
    // cursor location asynchronously before routing the wheel event.
    Thread.sleep(forTimeInterval: 0.03)
    event.location = point
    event.flags = []
    event.post(tap: .cghidEventTap)
    Thread.sleep(forTimeInterval: 0.08)
}

func click(windowID: String, x: String, y: String) throws {
    let info = try activate(try window(id: windowID))
    let point = try screenPoint(info, x: x, y: y)
    try postMouse(.mouseMoved, point: point)
    Thread.sleep(forTimeInterval: 0.03)
    try postMouse(.leftMouseDown, point: point)
    Thread.sleep(forTimeInterval: 0.05)
    try postMouse(.leftMouseUp, point: point)
    Thread.sleep(forTimeInterval: 0.05)
}

let keyCodes: [String: CGKeyCode] = [
    "a": 0, "c": 8, "i": 34, "v": 9,
    "tab": 48, "space": 49, "return": 36, "enter": 36,
    "escape": 53, "esc": 53, "backspace": 51, "delete": 51,
    "end": 119, "home": 115,
    "left": 123, "right": 124, "down": 125, "up": 126
]

func key(windowID: String, description: String) throws {
    _ = try activate(try window(id: windowID))
    let parts = description.lowercased().split(separator: "+").map(String.init)
    guard let name = parts.last, let code = keyCodes[name] else {
        throw DriverError(description: "unsupported key: \(description)")
    }
    var flags: CGEventFlags = []
    for modifier in parts.dropLast() {
        let resolved = modifier == "primary" ? "command" : modifier
        switch resolved {
        case "super", "cmd", "command": flags.insert(.maskCommand)
        case "ctrl", "control": flags.insert(.maskControl)
        case "alt", "option": flags.insert(.maskAlternate)
        case "shift": flags.insert(.maskShift)
        default: throw DriverError(description: "unsupported modifier: \(modifier)")
        }
    }
    let source = try cleanEventSource()
    for down in [true, false] {
        guard let event = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down) else {
            throw DriverError(description: "unable to create keyboard event")
        }
        event.flags = flags
        event.post(tap: .cghidEventTap)
        // Paced like typeText: a press and release posted back to back, with the driver
        // exiting right after, can be dropped before the window server delivers them.
        Thread.sleep(forTimeInterval: down ? 0.02 : 0.05)
    }
}

func typeText(windowID: String, text: String) throws {
    _ = try activate(try window(id: windowID))
    let source = try cleanEventSource()
    for character in text {
        let units = Array(String(character).utf16)
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: false)
        else { throw DriverError(description: "unable to create text event") }
        down.flags = []
        up.flags = []
        down.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
        up.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
        Thread.sleep(forTimeInterval: 0.03)
    }
}

func close(windowID: String) throws {
    let info = try activate(try window(id: windowID))
    guard let axWindow = accessibilityWindow(info) else {
        throw DriverError(description: "accessibility window not found")
    }
    guard let closeButton = axAttribute(axWindow, kAXCloseButtonAttribute as String) else {
        throw DriverError(description: "window has no accessibility close button")
    }
    let result = AXUIElementPerformAction(closeButton as! AXUIElement, kAXPressAction as CFString)
    guard result == .success else { throw DriverError(description: "close action failed: \(result.rawValue)") }
}

func repeatClick(windowID: String, x: String, y: String, count: String) throws {
    guard let count = Int(count), count > 0 else {
        throw DriverError(description: "repeat count must be positive")
    }
    for _ in 0..<count { try click(windowID: windowID, x: x, y: y) }
}

func drag(windowID: String, fromX: String, fromY: String, toX: String, toY: String) throws {
    let info = try activate(try window(id: windowID))
    let start = try screenPoint(info, x: fromX, y: fromY)
    let finish = try screenPoint(info, x: toX, y: toY)
    try postMouse(.mouseMoved, point: start)
    Thread.sleep(forTimeInterval: 0.03)
    try postMouse(.leftMouseDown, point: start)
    Thread.sleep(forTimeInterval: 0.05)
    try postMouse(.leftMouseDragged, point: finish)
    Thread.sleep(forTimeInterval: 0.05)
    try postMouse(.leftMouseUp, point: finish)
    // Pace mouseUp before returning so NSWindow.performWindowDrag exits its modal loop
    // before any follow-up click or window-info query.
    Thread.sleep(forTimeInterval: 0.05)
}

func resize(windowID: String, width: String, height: String) throws {
    guard let width = Double(width), let height = Double(height),
          let axWindow = accessibilityWindow(try window(id: windowID))
    else { throw DriverError(description: "unable to resolve resizable window") }
    var size = CGSize(width: width, height: height)
    guard let value = AXValueCreate(.cgSize, &size) else {
        throw DriverError(description: "unable to encode window size")
    }
    let result = AXUIElementSetAttributeValue(axWindow, kAXSizeAttribute as CFString, value)
    guard result == .success else {
        throw DriverError(description: "resize failed: \(result.rawValue)")
    }
}

func quartzFrame(_ screen: NSScreen) -> CGRect {
    guard let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID else {
        return screen.frame
    }
    return CGDisplayBounds(id)
}

func containingScreen(_ bounds: CGRect) -> NSScreen? {
    NSScreen.screens.max { left, right in
        quartzFrame(left).intersection(bounds).width * quartzFrame(left).intersection(bounds).height <
            quartzFrame(right).intersection(bounds).width * quartzFrame(right).intersection(bounds).height
    }
}

func windowInfo(windowID: String) throws {
    let info = try window(id: windowID)
    let frame = windowFrame(info)
    let content = contentBounds(info)
    guard let screen = containingScreen(frame),
          let displayID = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
    else { throw DriverError(description: "target display not found") }
    let display = quartzFrame(screen)
    var values: [String] = []
    values.append(String(info.id))
    for value in [frame.minX, frame.minY, frame.width, frame.height] {
        values.append(String(Double(value)))
    }
    for value in [content.minX, content.minY, content.width, content.height] {
        values.append(String(Double(value)))
    }
    values.append(String(displayID))
    for value in [display.minX, display.minY, display.width, display.height] {
        values.append(String(Double(value)))
    }
    values.append(String(Double(screen.backingScaleFactor)))
    print(values.joined(separator: "\t"))
}

func isLiveWindowCandidate(_ candidate: WindowInfo, among sameTitleMatches: [WindowInfo]) -> Bool {
    if let app = NSRunningApplication(processIdentifier: candidate.ownerPID), app.isTerminated {
        return false
    }
    guard let liveAX = liveAXWindows(ownerPID: candidate.ownerPID, title: candidate.title) else {
        return true
    }
    guard !liveAX.isEmpty else { return false }

    let samePID = sameTitleMatches.filter { $0.ownerPID == candidate.ownerPID }
    guard samePID.count > liveAX.count else { return true }
    guard let rank = samePID.firstIndex(where: { $0.id == candidate.id }), rank < liveAX.count else {
        return false
    }
    return liveAX.contains { axWin in
        guard let frame = axFrame(axWin) else { return true }
        return framesMatchWithinAnimationTolerance(frame, candidate.bounds)
    }
}

func findWindow(title: String) throws -> WindowInfo? {
    // Preserve CGWindowListCopyWindowInfo front-to-back z-order; only skip records
    // demonstrably stale or minimized for their owning process.
    let matches = try windows().filter { $0.title == title }
    return matches.first { isLiveWindowCandidate($0, among: matches) }
}

func capture(windowID: String, path: String) async throws {
    let info = try window(id: windowID)
    let frame = windowFrame(info)
    let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
    guard let window = content.windows.first(where: { $0.windowID == info.id }) else {
        throw DriverError(description: "capture window not found")
    }
    let display = containingScreen(frame)
    let scale = display?.backingScaleFactor ?? 1
    let configuration = SCStreamConfiguration()
    configuration.width = Int(frame.width * scale)
    configuration.height = Int(frame.height * scale)
    configuration.showsCursor = false
    let filter = SCContentFilter(desktopIndependentWindow: window)
    let image = try await SCScreenshotManager.captureImage(
        contentFilter: filter,
        configuration: configuration
    )
    guard let destination = CGImageDestinationCreateWithURL(
        URL(fileURLWithPath: path) as CFURL,
        "public.png" as CFString,
        1,
        nil
    ) else { throw DriverError(description: "unable to create capture destination") }
    CGImageDestinationAddImage(destination, image, nil)
    guard CGImageDestinationFinalize(destination) else {
        throw DriverError(description: "unable to write capture")
    }
}

func main() async throws {
    let args = Array(CommandLine.arguments.dropFirst())
    switch args.count {
    case 2 where args[0] == "window-info": try windowInfo(windowID: args[1])
    case 2 where args[0] == "find-window":
        let title = args[1]
        let deadline = Date().addingTimeInterval(10)
        repeat {
            if let match = try findWindow(title: title) {
                print(match.id)
                return
            }
            try await Task.sleep(for: .milliseconds(50))
        } while Date() < deadline
        throw DriverError(description: "window lookup timed out: \(title)")
    case 4 where args[0] == "move": try move(windowID: args[1], x: args[2], y: args[3])
    case 4 where args[0] == "click": try click(windowID: args[1], x: args[2], y: args[3])
    case 6 where args[0] == "scroll": try scroll(windowID: args[1], x: args[2], y: args[3], deltaX: args[4], deltaY: args[5])
    case 3 where args[0] == "key": try key(windowID: args[1], description: args[2])
    case 3 where args[0] == "type": try typeText(windowID: args[1], text: args[2])
    case 6 where args[0] == "drag": try drag(windowID: args[1], fromX: args[2], fromY: args[3], toX: args[4], toY: args[5])
    case 5 where args[0] == "repeat-click": try repeatClick(windowID: args[1], x: args[2], y: args[3], count: args[4])
    case 4 where args[0] == "resize": try resize(windowID: args[1], width: args[2], height: args[3])
    case 3 where args[0] == "window-presence": try windowPresence(pid: args[1], title: args[2])
    case 3 where args[0] == "capture": try await capture(windowID: args[1], path: args[2])
    case 2 where args[0] == "close": try close(windowID: args[1])
    default:
        throw DriverError(description: "usage: gpui-desktop-driver find-window TITLE | move WINDOW X Y | click WINDOW X Y | scroll WINDOW X Y DELTA_X DELTA_Y | key WINDOW KEY | type WINDOW TEXT | capture WINDOW PATH | close WINDOW")
    }
}

do {
    try await main()
} catch {
    fail(String(describing: error))
}
