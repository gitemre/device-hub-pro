import Foundation
import UIKit
import XCTest
import AVFoundation

// Endpoint handlers. Everything here runs on the main thread (the UI-test thread) and
// uses only public XCTest API.
enum AgentActions {
    static let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
    static var stopRequested = false
    static var startedAt = Date()
    static var lastTapCall = 0.0

    /// Runs one action so that an XCTest issue (e.g. "no keyboard focus") becomes a 500
    /// answer instead of ending the long-running test.
    static func guarded(_ body: () -> HTTPResponse) -> HTTPResponse {
        var issues: [String] = []
        var result = HTTPResponse.error(500, "no result")
        let options = XCTExpectedFailure.Options()
        options.isStrict = false
        options.issueMatcher = { issue in issues.append(issue.compactDescription); return true }
        XCTExpectFailure("agent action", options: options) { result = body() }
        if !issues.isEmpty { return .error(500, issues.joined(separator: "; ")) }
        return result
    }

    static func interfaceAddresses() -> [[String: String]] {
        var out: [[String: String]] = []
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return out }
        defer { freeifaddrs(head) }
        var p: UnsafeMutablePointer<ifaddrs>? = first
        while let cur = p {
            if let sa = cur.pointee.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET) || sa.pointee.sa_family == UInt8(AF_INET6) {
                var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                if getnameinfo(sa, socklen_t(sa.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                    out.append(["name": String(cString: cur.pointee.ifa_name), "addr": String(cString: host)])
                }
            }
            p = cur.pointee.ifa_next
        }
        return out
    }

    static let springboardID = "com.apple.springboard"
    /// The runner's own bundle identifiers: an XCUIApplication for one of them hangs the runner.
    static let refusedPrefixes = ["com.devicehubpro.agent.uitests"]
    static func isRefused(_ id: String) -> Bool { refusedPrefixes.contains { id.hasPrefix($0) } }
    /// Overlay services that always report `runningForeground`: never a reference (a tap resolved
    /// against one waits on a snapshot that never comes). Measured on iOS 27.0.
    static let overlayIDs: Set<String> = ["com.apple.HangHUD"]

    /// One XCUIApplication per bundle id, kept: making one and asking its state is an XPC round trip.
    static var appCache: [String: XCUIApplication] = [:]
    static func app(_ id: String) -> XCUIApplication? {
        if isRefused(id) { return nil }
        if id == springboardID { return springboard }
        if let cached = appCache[id] { return cached }
        let made = XCUIApplication(bundleIdentifier: id)
        appCache[id] = made
        return made
    }

    /// The app that was the foreground reference last time (a hint, re-checked every time).
    static var lastForegroundRef: String?

    /// The last full scan of `refs` that found no foreground app (home screen): when it ran and
    /// for which list. Repeated taps within `emptyScanReuse` seconds use Springboard without
    /// scanning again; another refs list, or any hit, resets it.
    static var lastEmptyScan: (at: TimeInterval, refs: [String])?
    static let emptyScanReuse: TimeInterval = 1.0

    static func invalidateEmptyScan() {
        lastEmptyScan = nil
    }

    /// Which app the coordinates of a tap or swipe are resolved against. `ref` wins; else the
    /// first of `refs` in the foreground (the sticky one first); else Springboard.
    static func reference(_ body: [String: Any], emptyScanTTL: TimeInterval = emptyScanReuse) -> (app: XCUIApplication, id: String)? {
        if let id = body["ref"] as? String {
            guard let a = app(id) else { return nil }
            return (a, id)
        }
        if let refs = body["refs"] as? [String] {
            let usable = refs.filter { $0 != springboardID && !isRefused($0) && !overlayIDs.contains($0) }
            if let sticky = lastForegroundRef, usable.contains(sticky), let a = app(sticky), a.state == .runningForeground {
                return (a, sticky)
            }
            let now = ProcessInfo.processInfo.systemUptime
            if let scan = lastEmptyScan, scan.refs == usable, now - scan.at < emptyScanTTL {
                lastForegroundRef = nil
                return (springboard, springboardID)
            }
            for id in usable {
                if let a = app(id), a.state == .runningForeground {
                    lastForegroundRef = id
                    lastEmptyScan = nil
                    return (a, id)
                }
            }
            lastForegroundRef = nil
            lastEmptyScan = (ProcessInfo.processInfo.systemUptime, usable)
        }
        return (springboard, springboardID)
    }

    static func coordinate(_ ref: XCUIApplication, _ x: Double, _ y: Double) -> XCUICoordinate {
        ref.coordinate(withNormalizedOffset: CGVector(dx: 0, dy: 0)).withOffset(CGVector(dx: x, dy: y))
    }

    static func milliseconds(_ from: Double, _ to: Double) -> Double { (to - from) * 1000 }

    static func number(_ d: [String: Any], _ k: String) -> Double? {
        if let n = d[k] as? NSNumber { return n.doubleValue }
        return nil
    }

    static func orientationName(_ o: UIDeviceOrientation) -> String {
        switch o {
        case .portrait: return "portrait"
        case .portraitUpsideDown: return "portraitUpsideDown"
        case .landscapeLeft: return "landscapeLeft"
        case .landscapeRight: return "landscapeRight"
        case .faceUp: return "faceUp"
        case .faceDown: return "faceDown"
        default: return "unknown"
        }
    }

    static func orientation(named n: String) -> UIDeviceOrientation? {
        switch n {
        case "portrait": return .portrait
        case "portraitUpsideDown": return .portraitUpsideDown
        case "landscapeLeft": return .landscapeLeft
        case "landscapeRight": return .landscapeRight
        case "faceUp": return .faceUp
        case "faceDown": return .faceDown
        default: return nil
        }
    }

    static func screenInfo() -> [String: Any] {
        let s = UIScreen.main
        return [
            "widthPoints": s.fixedCoordinateSpace.bounds.width,
            "heightPoints": s.fixedCoordinateSpace.bounds.height,
            "scale": s.scale,
            "nativeScale": s.nativeScale,
            "currentBoundsWidth": s.bounds.width,
            "currentBoundsHeight": s.bounds.height,
        ]
    }

    static func handle(_ req: HTTPRequest) -> HTTPResponse {
        guarded { handleUnguarded(req) }
    }

    static func handleUnguarded(_ req: HTTPRequest) -> HTTPResponse {
        let body = (try? JSONSerialization.jsonObject(with: req.body)) as? [String: Any] ?? [:]
        switch (req.method, req.path) {
        case ("GET", "/status"):
            return .json([
                "ok": true,
                "uptimeSeconds": Date().timeIntervalSince(startedAt),
                "orientation": orientationName(XCUIDevice.shared.orientation),
                "volume": Double(AVAudioSession.sharedInstance().outputVolume),
                "iosVersion": UIDevice.current.systemVersion,
            ])

        case ("GET", "/screen"):
            var info = screenInfo()
            let f = springboard.frame
            info["springboardFrameWidth"] = f.width
            info["springboardFrameHeight"] = f.height
            let shot = XCUIScreen.main.screenshot().image
            info["screenshotWidthPixels"] = (shot.cgImage?.width ?? 0)
            info["screenshotHeightPixels"] = (shot.cgImage?.height ?? 0)
            info["screenshotWidthPoints"] = shot.size.width
            info["screenshotHeightPoints"] = shot.size.height
            return .json(info)

        case ("GET", "/ifaddrs"):  // spike only: lets the Mac probe the phone's LAN address
            return .json(["addresses": interfaceAddresses()])

        case ("POST", "/tap"):
            guard let x = number(body, "x"), let y = number(body, "y") else { return .error(400, "x, y required") }
            let m0 = CACurrentMediaTime()
            guard let ref = reference(body) else { return .error(400, "ref refused") }
            let target = coordinate(ref.app, x, y)
            let m1 = CACurrentMediaTime()
            let t0 = Date().timeIntervalSince1970  // phone clock, for the touch-delivery measurement
            defer {
                lastTapCall = t0
                invalidateEmptyScan()
            }
            let hold = number(body, "hold") ?? 0
            let doubleTap = (number(body, "doubleTap") ?? 0) != 0
            let requestedCount = Int(number(body, "count") ?? 1)
            let effectiveCount = max(1, min(3, doubleTap ? 2 : requestedCount))
            if hold > 0 {
                for _ in 0..<effectiveCount { target.press(forDuration: hold) }
            } else if effectiveCount == 2 {
                target.doubleTap()
            } else {
                for _ in 0..<effectiveCount { target.tap() }
            }
            let m2 = CACurrentMediaTime()
            return .json(["ok": true, "t0": t0, "ref": ref.id,
                          "timing": ["resolveMs": milliseconds(m0, m1), "actionMs": milliseconds(m1, m2)]])

        case ("POST", "/swipe"):
            guard let x1 = number(body, "x1"), let y1 = number(body, "y1"),
                  let x2 = number(body, "x2"), let y2 = number(body, "y2") else { return .error(400, "x1,y1,x2,y2 required") }
            let duration = max(number(body, "duration") ?? 0.3, 0.05)
            let dist = ((x2 - x1) * (x2 - x1) + (y2 - y1) * (y2 - y1)).squareRoot()
            let m0 = CACurrentMediaTime()
            guard let ref = reference(body) else { return .error(400, "ref refused") }
            let from = coordinate(ref.app, x1, y1), to = coordinate(ref.app, x2, y2)
            let m1 = CACurrentMediaTime()
            defer { invalidateEmptyScan() }
            // Public API: a press of 0.05 s then a drag at the velocity that covers the distance in `duration`.
            from.press(forDuration: 0.05, thenDragTo: to,
                       withVelocity: XCUIGestureVelocity(rawValue: CGFloat(max(dist / duration, 1))),
                       thenHoldForDuration: 0)
            let m2 = CACurrentMediaTime()
            return .json(["ok": true, "ref": ref.id,
                          "timing": ["resolveMs": milliseconds(m0, m1), "actionMs": milliseconds(m1, m2)]])

        case ("POST", "/type"):
            guard let text = body["text"] as? String else { return .error(400, "text required") }
            let targetRef: (app: XCUIApplication, id: String)
            if let bundle = body["bundleId"] as? String {
                if isRefused(bundle) { return .error(400, "bundleId refused") }
                targetRef = (app(bundle) ?? springboard, bundle)
            } else if let resolved = reference(body, emptyScanTTL: 0.5) {
                targetRef = resolved
            } else {
                return .error(400, "ref refused")
            }
            defer { invalidateEmptyScan() }
            // typeText raises an XCTest issue when nothing has keyboard focus; refuse first.
            let typingApp: XCUIApplication
            let typingRefID: String
            if targetRef.app.keyboards.firstMatch.exists {
                typingApp = targetRef.app
                typingRefID = targetRef.id
            } else if targetRef.id != springboardID && springboard.keyboards.firstMatch.exists {
                typingApp = springboard
                typingRefID = springboardID
            } else {
                return .error(409, "no keyboard is showing")
            }
            typingApp.typeText(text)
            return .json(["ok": true, "chars": text.count, "ref": typingRefID])

        case ("POST", "/button"):
            defer { invalidateEmptyScan() }
            switch body["name"] as? String {
            case "home": XCUIDevice.shared.press(.home)
            case "volumeUp": XCUIDevice.shared.press(.volumeUp)
            case "volumeDown": XCUIDevice.shared.press(.volumeDown)
            default: return .error(400, "name must be home|volumeUp|volumeDown")
            }
            return .json(["ok": true])

        case ("POST", "/siri"):
            // Public XCUISiriService: presents Siri and, with a text, processes it as recognised
            // speech. A phone or an OS without it makes XCTest raise an issue, which `guarded`
            // answers as 500 (the Mac reports "unsupported").
            let text = (body["text"] as? String) ?? ""
            XCUIDevice.shared.siriService.activate(voiceRecognitionText: text)
            return .json(["ok": true])

        case ("POST", "/appSwitcher"):
            defer { invalidateEmptyScan() }
            // Public XCUICoordinate gesture: a swipe up from the bottom edge to about the middle
            // of the screen, held there, which opens the App Switcher on a phone with the
            // gesture home indicator.
            let start = springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.995))
            let end = springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.55))
            start.press(forDuration: 0.05, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.8)
            return .json(["ok": true])

        case ("POST", "/tree"):
            return handleTree(body)

        case ("GET", "/orientation"):
            return .json(["value": orientationName(XCUIDevice.shared.orientation)])

        case ("POST", "/orientation"):
            guard let n = body["value"] as? String, let o = orientation(named: n) else { return .error(400, "value required") }
            XCUIDevice.shared.orientation = o
            return .json(["ok": true, "value": orientationName(XCUIDevice.shared.orientation)])

        case ("GET", "/screenshot"):
            let shot = XCUIScreen.main.screenshot()
            if req.query["format"] == "jpeg" {
                let q = Double(req.query["q"] ?? "0.6") ?? 0.6
                guard let d = shot.image.jpegData(compressionQuality: q) else { return .error(500, "jpeg failed") }
                return HTTPResponse(status: 200, contentType: "image/jpeg", body: d)
            }
            return HTTPResponse(status: 200, contentType: "image/png", body: shot.pngRepresentation)

        case ("POST", "/stop"):
            stopRequested = true
            return .json(["ok": true])

        // ---- measurement helpers (spike only) ----
        case ("POST", "/launch"):  // activate an app by bundle id (host app for measurements)
            guard let b = body["bundleId"] as? String else { return .error(400, "bundleId required") }
            guard let a = app(b) else { return .error(400, "bundleId refused") }
            a.activate()
            return .json(["ok": true])

        case ("GET", "/probe"):  // colour of one pixel in a fresh on-device screenshot (points)
            let x = Double(req.query["x"] ?? "0") ?? 0, y = Double(req.query["y"] ?? "0") ?? 0
            let shot = XCUIScreen.main.screenshot()
            guard let cg = shot.image.cgImage else { return .error(500, "no image") }
            let scale = Double(cg.width) / Double(shot.image.size.width)
            guard let px = cg.cropping(to: CGRect(x: x * scale, y: y * scale, width: 1, height: 1)) else { return .error(400, "out of range") }
            var rgba = [UInt8](repeating: 0, count: 4)
            let ctx = CGContext(data: &rgba, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            ctx?.draw(px, in: CGRect(x: 0, y: 0, width: 1, height: 1))
            return .json(["r": Int(rgba[0]), "g": Int(rgba[1]), "b": Int(rgba[2]),
                          "imageWidth": cg.width, "imageHeight": cg.height])

        case ("GET", "/foreground"):  // which of the given bundle ids is in the foreground (state 4)
            let ids = (req.query["ids"] ?? "").split(separator: ",").map(String.init)
            var front: [String] = []
            for id in ids where !isRefused(id) && id != springboardID && !overlayIDs.contains(id) {
                if let a = app(id), a.state == .runningForeground { front.append(id) }
            }
            return .json(["foreground": front])

        case ("GET", "/host"):  // read the host app's tap counter and text field
            guard let app = app(req.query["bundleId"] ?? "com.devicehubpro.agent.host") else { return .error(400, "bundleId refused") }
            let field = app.textFields["field"]
            let touchPoint = app.staticTexts["touchPoint"]
            let touchPointLabel = touchPoint.exists ? touchPoint.label : ""
            return .json(["tapCount": app.staticTexts["tapCount"].label,
                          "field": (field.value as? String) ?? "",
                          "fieldFrame": [field.frame.midX, field.frame.midY, field.frame.width, field.frame.height],
                          "touchTime": app.staticTexts["tapCount"].value as? String ?? "",
                          "touchPoint": touchPointLabel,
                          "state": app.state.rawValue])

        default:
            return .error(404, "not found")
        }
    }

    // MARK: - Public XCTest UI Tree (POST /tree)

    private static let maxTreeStringLength = 512
    private static let redactedPlaceholder = "[redacted]"
    private static let safeKeyboardButtonLabels: Set<String> = [
        "return", "done", "search", "go", "next", "send", "join", "route",
        "continue", "dismiss", "hide keyboard", "emoji", "dictation", "next keyboard",
        "shift", "delete", "more", "numbers", "letters",
    ]

    private struct BFSNode {
        let snapshot: any XCUIElementSnapshot
        let parentIndex: Int?
        let depth: Int
        let parentSecure: Bool
        let inKeyboard: Bool
    }

    /// Probes SpringBoard for an active system alert inside a nested `XCTExpectFailure`
    /// so benign XCTest issues never turn a valid foreground app snapshot into HTTP 500.
    private static func probeSpringboardAlertSnapshot() -> (any XCUIElementSnapshot)? {
        var found: (any XCUIElementSnapshot)?
        let options = XCTExpectedFailure.Options()
        options.isStrict = false
        options.issueMatcher = { _ in true }
        XCTExpectFailure("optional springboard alert probe", options: options) {
            let alert = springboard.alerts.firstMatch
            if alert.exists {
                found = try? alert.snapshot()
            }
        }
        return found
    }

    private static func handleTree(_ body: [String: Any]) -> HTTPResponse {
        let start = CACurrentMediaTime()
        let maxDepth = max(1, min(50, Int(number(body, "maxDepth") ?? 50)))
        let maxNodes = max(1, min(1500, Int(number(body, "maxNodes") ?? 1500)))
        let includeAlerts = (body["includeAlerts"] as? Bool) ?? true

        guard let ref = reference(body, emptyScanTTL: 0.5) else {
            return .error(400, "ref refused")
        }

        let primarySnapshot: any XCUIElementSnapshot
        do {
            primarySnapshot = try ref.app.snapshot()
        } catch {
            return .error(500, "snapshot failed: \(error.localizedDescription)")
        }

        var rootSnapshots: [any XCUIElementSnapshot] = [primarySnapshot]
        if includeAlerts && ref.id != springboardID {
            if let alertSnap = probeSpringboardAlertSnapshot() {
                rootSnapshots.append(alertSnap)
            }
        }

        // Pass 1: BFS collection capped by maxNodes & maxDepth so shallow visible
        // controls are always captured before deep scrollable subtrees exhaust budget.
        var items: [BFSNode] = []
        var rootIndices: [Int] = []
        var truncated = false
        var hasFocusedSecureField = false

        for rootSnap in rootSnapshots {
            guard items.count < maxNodes else {
                truncated = true
                break
            }
            let idx = items.count
            rootIndices.append(idx)
            let isKeyboard = rootSnap.elementType == .keyboard
            items.append(BFSNode(
                snapshot: rootSnap,
                parentIndex: nil,
                depth: 0,
                parentSecure: false,
                inKeyboard: isKeyboard
            ))
            if rootSnap.elementType == .secureTextField && rootSnap.hasFocus {
                hasFocusedSecureField = true
            }
        }

        var cursor = 0
        while cursor < items.count {
            let current = items[cursor]
            let children = current.snapshot.children
            if !children.isEmpty {
                if current.depth >= maxDepth {
                    truncated = true
                } else {
                    let childParentSecure = current.parentSecure || (current.snapshot.elementType == .secureTextField)
                    for child in children {
                        if items.count >= maxNodes {
                            truncated = true
                            break
                        }
                        let childInKeyboard = current.inKeyboard || (child.elementType == .keyboard)
                        if child.elementType == .secureTextField && child.hasFocus {
                            hasFocusedSecureField = true
                        }
                        items.append(BFSNode(
                            snapshot: child,
                            parentIndex: cursor,
                            depth: current.depth + 1,
                            parentSecure: childParentSecure,
                            inKeyboard: childInKeyboard
                        ))
                    }
                }
            }
            cursor += 1
        }

        // Pass 2: Build compact JSON dictionaries bottom-up while preserving child order.
        var orderedChildren: [Int: [Int]] = [:]
        for index in 0..<items.count {
            if let parentIndex = items[index].parentIndex {
                orderedChildren[parentIndex, default: []].append(index)
            }
        }
        var serialized = [[String: Any]](repeating: [:], count: items.count)
        for index in stride(from: items.count - 1, through: 0, by: -1) {
            let childDicts = (orderedChildren[index] ?? []).map { serialized[$0] }
            serialized[index] = serializeSnapshotNode(
                items[index],
                children: childDicts,
                hasFocusedSecureField: hasFocusedSecureField
            )
        }
        let roots = rootIndices.map { serialized[$0] }

        let rootFrame = finiteFrame(primarySnapshot.frame) ?? finiteFrame(springboard.frame) ?? [0, 0, 0, 0]
        let rawScale = Double(UIScreen.main.scale)
        let scale = (rawScale.isFinite && rawScale > 0) ? rawScale : 1.0
        let elapsedMs = max(0, Int(milliseconds(start, CACurrentMediaTime()).rounded()))

        return .json([
            "ok": true,
            "ref": ref.id,
            "orientation": orientationName(XCUIDevice.shared.orientation),
            "rootWidth": rootFrame[2],
            "rootHeight": rootFrame[3],
            "scale": scale,
            "totalVisited": items.count,
            "truncated": truncated,
            "elapsedMs": elapsedMs,
            "roots": roots,
        ])
    }

    private static func serializeSnapshotNode(
        _ item: BFSNode,
        children: [[String: Any]],
        hasFocusedSecureField: Bool
    ) -> [String: Any] {
        let snap = item.snapshot
        let type = snap.elementType
        let isSecureSelf = (type == .secureTextField)
        let isSecureDescendant = item.parentSecure
        let isSecure = isSecureSelf || isSecureDescendant

        var node: [String: Any] = [
            "type": elementTypeName(type),
        ]

        if let frame = finiteFrame(snap.frame) {
            node["frame"] = frame
        }
        if !snap.isEnabled {
            node["enabled"] = false
        }
        if snap.isSelected {
            node["selected"] = true
        }
        if snap.hasFocus {
            node["focused"] = true
        }
        if isSecure {
            node["secure"] = true
        }

        // Software keyboard AutoFill / QuickType protection:
        // Strip text from non-key prediction/AutoFill nodes inside `.keyboard`
        // (prevents live SMS 2FA OTPs and iCloud Keychain suggestions from leaking).
        let isKeyboardNonKey = item.inKeyboard && type != .keyboard && type != .key
        let isAllowedKeyboardButton: Bool = {
            guard isKeyboardNonKey else { return false }
            let candidate = (snap.identifier.isEmpty ? snap.label : snap.identifier)
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            return safeKeyboardButtonLabels.contains(candidate)
        }()

        let rawID = sanitizeString(snap.identifier)
        let rawLabel = sanitizeString(snap.label)
        let rawTitle = sanitizeString(snap.title)
        let rawValue = extractValue(snap.value)
        let rawPlaceholder = sanitizeString(snap.placeholderValue)

        if isSecureDescendant {
            if let rawID { node["id"] = rawID }
            if rawLabel != nil { node["label"] = redactedPlaceholder }
            if rawTitle != nil { node["title"] = redactedPlaceholder }
            if rawValue != nil { node["value"] = redactedPlaceholder }
        } else if isSecureSelf {
            if let rawID { node["id"] = rawID }
            if let rawLabel { node["label"] = rawLabel }
            if let rawTitle { node["title"] = rawTitle }
            if let rawPlaceholder { node["placeholder"] = rawPlaceholder }
            // Redact any non-empty secure field value (including bullet strings so length never leaks).
            if rawValue != nil { node["value"] = redactedPlaceholder }
        } else if isKeyboardNonKey && !isAllowedKeyboardButton {
            // Strip QuickType / SMS OTP / Keychain AutoFill text completely.
        } else if item.inKeyboard && type == .key && hasFocusedSecureField {
            // While a secure field has focus, suppress key value/popup state to prevent PIN/password snooping.
            if let rawID { node["id"] = rawID }
            if let rawLabel { node["label"] = rawLabel }
        } else {
            if let rawID { node["id"] = rawID }
            if let rawLabel { node["label"] = rawLabel }
            if let rawTitle { node["title"] = rawTitle }
            if let rawValue { node["value"] = rawValue }
            if let rawPlaceholder { node["placeholder"] = rawPlaceholder }
        }

        if !children.isEmpty {
            node["children"] = children
        }
        return node
    }

    private static func finiteFrame(_ rect: CGRect) -> [Double]? {
        guard !rect.isNull, !rect.isInfinite,
              rect.origin.x.isFinite, rect.origin.y.isFinite,
              rect.size.width.isFinite, rect.size.height.isFinite
        else { return nil }
        return [Double(rect.origin.x), Double(rect.origin.y), Double(rect.size.width), Double(rect.size.height)]
    }

    private static func sanitizeString(_ raw: String?) -> String? {
        guard let raw, !raw.isEmpty else { return nil }
        let cleaned = raw.replacingOccurrences(of: "\0", with: "")
        guard !cleaned.isEmpty else { return nil }
        if cleaned.count <= maxTreeStringLength { return cleaned }
        return String(cleaned.prefix(maxTreeStringLength)) + "…"
    }

    private static func extractValue(_ raw: Any?) -> String? {
        guard let raw else { return nil }
        if let text = raw as? String {
            return sanitizeString(text)
        }
        if let number = raw as? NSNumber {
            if CFGetTypeID(number) == CFBooleanGetTypeID() {
                return number.boolValue ? "1" : "0"
            }
            let doubleValue = number.doubleValue
            guard doubleValue.isFinite else { return nil }
            return sanitizeString(number.stringValue)
        }
        return nil
    }

    private static func elementTypeName(_ type: XCUIElement.ElementType) -> String {
        switch type {
        case .application: return "application"
        case .window: return "window"
        case .sheet: return "sheet"
        case .alert: return "alert"
        case .dialog: return "dialog"
        case .button: return "button"
        case .radioButton: return "radioButton"
        case .radioGroup: return "radioGroup"
        case .checkBox: return "checkBox"
        case .disclosureTriangle: return "disclosureTriangle"
        case .popUpButton: return "popUpButton"
        case .comboBox: return "comboBox"
        case .menuButton: return "menuButton"
        case .toolbarButton: return "toolbarButton"
        case .popover: return "popover"
        case .keyboard: return "keyboard"
        case .key: return "key"
        case .navigationBar: return "navigationBar"
        case .tabBar: return "tabBar"
        case .tabGroup: return "tabGroup"
        case .toolbar: return "toolbar"
        case .statusBar: return "statusBar"
        case .table: return "table"
        case .tableRow: return "tableRow"
        case .tableColumn: return "tableColumn"
        case .outline: return "outline"
        case .outlineRow: return "outlineRow"
        case .browser: return "browser"
        case .collectionView: return "collectionView"
        case .slider: return "slider"
        case .pageIndicator: return "pageIndicator"
        case .progressIndicator: return "progressIndicator"
        case .activityIndicator: return "activityIndicator"
        case .segmentedControl: return "segmentedControl"
        case .picker: return "picker"
        case .pickerWheel: return "pickerWheel"
        case .switch: return "switch"
        case .toggle: return "toggle"
        case .link: return "link"
        case .image: return "image"
        case .icon: return "icon"
        case .searchField: return "searchField"
        case .scrollView: return "scrollView"
        case .scrollBar: return "scrollBar"
        case .staticText: return "staticText"
        case .textField: return "textField"
        case .secureTextField: return "secureTextField"
        case .datePicker: return "datePicker"
        case .textView: return "textView"
        case .menu: return "menu"
        case .menuItem: return "menuItem"
        case .menuBar: return "menuBar"
        case .menuBarItem: return "menuBarItem"
        case .map: return "map"
        case .webView: return "webView"
        case .cell: return "cell"
        case .layoutArea: return "layoutArea"
        case .layoutItem: return "layoutItem"
        case .handle: return "handle"
        case .stepper: return "stepper"
        case .tab: return "tab"
        case .group: return "group"
        case .other: return "other"
        default: return "other"
        }
    }
}
