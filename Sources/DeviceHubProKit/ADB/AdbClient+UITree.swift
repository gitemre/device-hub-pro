import Foundation

/// Errors thrown while dumping or parsing an Android UI hierarchy via `uiautomator`.
public enum AdbUITreeError: Error, Sendable, Equatable, CustomStringConvertible {
    case dumpFailed(String)
    case idleStateUnavailable(String)
    case nullRootNode(String)
    case payloadTooLarge(Int)
    case invalidXML(String)

    public var description: String {
        switch self {
        case .dumpFailed(let detail):
            return "Android UI hierarchy dump failed: \(detail)"
        case .idleStateUnavailable(let detail):
            return "Android uiautomator could not reach idle state (\(detail)). An active animation, video, or accessibility service may be preventing UI dumps; try again or use screenshot + tap."
        case .nullRootNode(let detail):
            return "Android uiautomator returned no root node (\(detail)). The screen may be locked, off, or protected by FLAG_SECURE."
        case .payloadTooLarge(let bytes):
            return "Android UI hierarchy XML (\(bytes) bytes) exceeds the 4 MiB safety limit."
        case .invalidXML(let detail):
            return "Could not parse Android UI hierarchy XML: \(detail)"
        }
    }
}

/// Parses Android `uiautomator dump` XML into the unified `UIElementTreeSnapshot`.
///
/// Security & resilience guarantees:
/// - Strips illegal XML 1.0 control bytes (`0x00...0x08`, `0x0B`, `0x0C`, `0x0E...0x1F`)
///   that Android's `AccessibilityNodeInfoDumper` emits from app text.
/// - Disables DTD / external entity resolution on `XMLParser`.
/// - Caps raw XML at 4 MiB and visited nodes at `maxTraversalNodes`.
/// - Redacts `text` on `password="true"` nodes and their descendants at parse time
///   before any selector or query can see it.
/// - Supports multiple top-level `<node>` roots under `<hierarchy>` (API 30+) and
///   signed bounds coordinates (off-screen RecyclerView items).
public enum AndroidUITreeParser {
    public static let maxRawXMLBytes = 4 * 1024 * 1024

    public static func parse(
        xmlData: Data,
        displayWidth: Int,
        displayHeight: Int,
        maxDepth: Int = 50,
        maxTraversalNodes: Int = 1500,
        elapsedMs: Int = 0
    ) throws -> UIElementTreeSnapshot {
        guard xmlData.count <= maxRawXMLBytes else {
            throw AdbUITreeError.payloadTooLarge(xmlData.count)
        }
        let sanitizedData = stripIllegalXML10ControlBytes(xmlData)
        guard !sanitizedData.isEmpty else {
            throw AdbUITreeError.invalidXML("empty XML output")
        }

        let delegate = ParserDelegate(
            maxDepth: max(1, min(64, maxDepth)),
            maxTraversalNodes: max(1, min(5000, maxTraversalNodes))
        )
        let parser = XMLParser(data: sanitizedData)
        parser.shouldProcessNamespaces = false
        parser.shouldReportNamespacePrefixes = false
        parser.shouldResolveExternalEntities = false
        parser.externalEntityResolvingPolicy = .never
        parser.delegate = delegate

        let parsedOK = parser.parse()
        if !parsedOK && !delegate.didAbortForCap {
            let reason = parser.parserError?.localizedDescription ?? "malformed XML"
            throw AdbUITreeError.invalidXML(reason)
        }
        if !delegate.sawHierarchy {
            throw AdbUITreeError.invalidXML("missing <hierarchy> root element")
        }

        let roots = delegate.rootBuilders.map { $0.freeze() }
        return UIElementTreeSnapshot(
            platform: "android",
            displayWidth: displayWidth,
            displayHeight: displayHeight,
            roots: roots,
            totalVisited: delegate.visitedCount,
            truncated: delegate.truncated,
            elapsedMs: elapsedMs
        )
    }

    /// Parses Android's `bounds="[x1,y1][x2,y2]"` format, including signed
    /// negative coordinates for off-screen RecyclerView / ViewPager children.
    public static func parseBounds(_ raw: String?) -> UIElementBounds? {
        guard let raw, !raw.isEmpty else { return nil }
        // Fast, allocation-light scan of "[int,int][int,int]".
        let bytes = Array(raw.utf8)
        var index = 0
        func skipSpaces() {
            while index < bytes.count && (bytes[index] == 0x20 || bytes[index] == 0x09) {
                index += 1
            }
        }
        func expect(_ char: UInt8) -> Bool {
            skipSpaces()
            guard index < bytes.count, bytes[index] == char else { return false }
            index += 1
            return true
        }
        func readInt() -> Int? {
            skipSpaces()
            guard index < bytes.count else { return nil }
            var sign = 1
            if bytes[index] == 0x2D { // '-'
                sign = -1
                index += 1
            } else if bytes[index] == 0x2B { // '+'
                index += 1
            }
            let start = index
            var value = 0
            while index < bytes.count, bytes[index] >= 0x30 && bytes[index] <= 0x39 {
                let digit = Int(bytes[index] - 0x30)
                let (mult, ov1) = value.multipliedReportingOverflow(by: 10)
                let (sum, ov2) = mult.addingReportingOverflow(digit)
                if ov1 || ov2 { return nil }
                value = sum
                index += 1
            }
            guard index > start else { return nil }
            return sign * value
        }

        guard expect(0x5B), // '['
              let x1 = readInt(),
              expect(0x2C), // ','
              let y1 = readInt(),
              expect(0x5D), // ']'
              expect(0x5B), // '['
              let x2 = readInt(),
              expect(0x2C), // ','
              let y2 = readInt(),
              expect(0x5D)  // ']'
        else { return nil }

        let width = max(0, x2 - x1)
        let height = max(0, y2 - y1)
        return UIElementBounds(x: x1, y: y1, width: width, height: height)
    }

    /// Maps an Android widget class name + flags to our canonical `UIElementRole`.
    public static func mapRole(
        className: String?,
        isPassword: Bool,
        isCheckable: Bool,
        isScrollable: Bool
    ) -> UIElementRole {
        if isPassword {
            return .secureTextField
        }
        guard let className, !className.isEmpty else {
            return isScrollable ? .scrollView : .generic
        }
        let simple = (className.split(separator: ".").last.map(String.init) ?? className).lowercased()
        switch simple {
        case "edittext", "autocompletetextview", "multiautocompletetextview", "textinputedittext", "appcompatedittext":
            return .textField
        case "searchview", "searchautocomplete":
            return .searchField
        case "switch", "switchcompat", "materialswitch", "togglebutton":
            return .toggleSwitch
        case "checkbox", "appcompatcheckbox", "materialcheckbox", "checkedtextview":
            return .checkbox
        case "radiobutton", "appcompatradiobutton", "materialradiobutton":
            return .radioButton
        case "button", "imagebutton", "appcompatbutton", "appcompatimagebutton",
             "materialbutton", "floatingactionbutton", "extendedfloatingactionbutton", "chip":
            return .button
        case "seekbar", "appcompatseekbar", "slider":
            return .slider
        case "textview", "appcompattextview", "materialtextview":
            return .staticText
        case "imageview", "appcompatimageview", "shapeableimageview":
            return .image
        case "webview":
            return .webView
        case "scrollview", "horizontalscrollview", "nestedscrollview":
            return .scrollView
        case "recyclerview", "listview", "gridview", "expandablelistview", "viewpager", "viewpager2":
            return .list
        case "tablayout", "bottomnavigationview", "navigationrailview":
            return .tabBar
        case "tabview", "bottomnavigationitemview":
            return .tab
        case "alertdialog", "dialog":
            return .alert
        default:
            if simple.contains("button") { return .button }
            if simple.contains("edittext") { return .textField }
            if simple.contains("switch") { return .toggleSwitch }
            if simple.contains("checkbox") { return .checkbox }
            if simple.contains("radiobutton") { return .radioButton }
            if simple.contains("seekbar") || simple.contains("slider") { return .slider }
            if simple.contains("webview") { return .webView }
            if simple.contains("scroll") { return .scrollView }
            if simple.contains("recycler") || simple.contains("listview") { return .list }
            if simple.contains("textview") { return .staticText }
            if simple.contains("image") { return .image }
            if isCheckable { return .checkbox }
            if isScrollable { return .scrollView }
            if simple.contains("layout") || simple.contains("group") || simple.contains("container") {
                return .group
            }
            return .generic
        }
    }

    /// Removes bytes `< 0x20` other than `\t` (`0x09`), `\n` (`0x0A`), and `\r` (`0x0D`).
    public static func stripIllegalXML10ControlBytes(_ data: Data) -> Data {
        var needsCopy = false
        for byte in data {
            if byte < 0x20 && byte != 0x09 && byte != 0x0A && byte != 0x0D {
                needsCopy = true
                break
            }
        }
        guard needsCopy else { return data }
        var output = Data()
        output.reserveCapacity(data.count)
        for byte in data {
            if byte >= 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D {
                output.append(byte)
            }
        }
        return output
    }

    private final class MutableNode {
        let role: UIElementRole
        let rawRole: String?
        let text: String?
        let label: String?
        let identifier: String?
        let placeholder: String?
        let enabled: Bool
        let effectiveEnabled: Bool
        let clickable: Bool
        let scrollable: Bool
        let focused: Bool
        let selected: Bool
        let checked: Bool?
        let secure: Bool
        let bounds: UIElementBounds?
        var children: [MutableNode] = []

        init(
            role: UIElementRole,
            rawRole: String?,
            text: String?,
            label: String?,
            identifier: String?,
            placeholder: String?,
            enabled: Bool,
            effectiveEnabled: Bool,
            clickable: Bool,
            scrollable: Bool,
            focused: Bool,
            selected: Bool,
            checked: Bool?,
            secure: Bool,
            bounds: UIElementBounds?
        ) {
            self.role = role
            self.rawRole = rawRole
            self.text = text
            self.label = label
            self.identifier = identifier
            self.placeholder = placeholder
            self.enabled = enabled
            self.effectiveEnabled = effectiveEnabled
            self.clickable = clickable
            self.scrollable = scrollable
            self.focused = focused
            self.selected = selected
            self.checked = checked
            self.secure = secure
            self.bounds = bounds
        }

        func freeze() -> UIElementNode {
            UIElementNode(
                role: role,
                rawRole: rawRole,
                text: text,
                label: label,
                identifier: identifier,
                value: nil,
                placeholder: placeholder,
                help: nil,
                enabled: enabled,
                effectiveEnabled: effectiveEnabled,
                clickable: clickable,
                scrollable: scrollable,
                focused: focused,
                selected: selected,
                checked: checked,
                expanded: nil,
                secure: secure,
                bounds: bounds,
                children: children.map { $0.freeze() }
            )
        }
    }

    private final class ParserDelegate: NSObject, XMLParserDelegate {
        let maxDepth: Int
        let maxTraversalNodes: Int
        var sawHierarchy = false
        var visitedCount = 0
        var truncated = false
        var didAbortForCap = false
        var rootBuilders: [MutableNode] = []

        private struct StackEntry {
            let node: MutableNode?
            let effectiveEnabled: Bool
            let secure: Bool
        }
        private var stack: [StackEntry] = []

        init(maxDepth: Int, maxTraversalNodes: Int) {
            self.maxDepth = maxDepth
            self.maxTraversalNodes = maxTraversalNodes
        }

        func parser(
            _ parser: XMLParser,
            didStartElement elementName: String,
            namespaceURI: String?,
            qualifiedName qName: String?,
            attributes attributeDict: [String: String] = [:]
        ) {
            if elementName == "hierarchy" {
                sawHierarchy = true
                return
            }
            guard elementName == "node" else { return }

            let depth = stack.count
            let parentEnabled = stack.last?.effectiveEnabled ?? true
            let parentSecure = stack.last?.secure ?? false

            if visitedCount >= maxTraversalNodes {
                truncated = true
                didAbortForCap = true
                parser.abortParsing()
                return
            }

            if depth > maxDepth {
                truncated = true
                stack.append(StackEntry(node: nil, effectiveEnabled: parentEnabled, secure: parentSecure))
                return
            }

            let isPassword = (attributeDict["password"] == "true")
            let isSecure = parentSecure || isPassword
            let isEnabled = (attributeDict["enabled"] != "false")
            let effectiveEnabled = parentEnabled && isEnabled
            let isCheckable = (attributeDict["checkable"] == "true")
            let isChecked: Bool? = isCheckable ? (attributeDict["checked"] == "true") : nil
            let isClickable = (attributeDict["clickable"] == "true") || (attributeDict["long-clickable"] == "true")
            let isScrollable = (attributeDict["scrollable"] == "true")
            let isFocused = (attributeDict["focused"] == "true")
            let isSelected = (attributeDict["selected"] == "true")
            let rawClass = attributeDict["class"]

            let role = AndroidUITreeParser.mapRole(
                className: rawClass,
                isPassword: isSecure,
                isCheckable: isCheckable,
                isScrollable: isScrollable
            )
            let bounds = AndroidUITreeParser.parseBounds(attributeDict["bounds"])

            let rawText = attributeDict["text"]
            let rawLabel = attributeDict["content-desc"]
            let rawID = attributeDict["resource-id"]
            let rawHint = attributeDict["hint"]

            let builder = MutableNode(
                role: role,
                rawRole: rawClass,
                text: UIElementTextSanitizer.redactIfSecure(rawText, secure: isSecure),
                label: UIElementTextSanitizer.sanitize(rawLabel),
                identifier: UIElementTextSanitizer.sanitize(rawID),
                placeholder: UIElementTextSanitizer.sanitize(rawHint),
                enabled: isEnabled,
                effectiveEnabled: effectiveEnabled,
                clickable: isClickable,
                scrollable: isScrollable,
                focused: isFocused,
                selected: isSelected,
                checked: isChecked,
                secure: isSecure,
                bounds: bounds
            )

            visitedCount += 1
            if let parent = stack.last?.node {
                parent.children.append(builder)
            } else if stack.isEmpty {
                rootBuilders.append(builder)
            }
            stack.append(StackEntry(node: builder, effectiveEnabled: effectiveEnabled, secure: isSecure))
        }

        func parser(
            _ parser: XMLParser,
            didEndElement elementName: String,
            namespaceURI: String?,
            qualifiedName qName: String?
        ) {
            if elementName == "node", !stack.isEmpty {
                stack.removeLast()
            }
        }
    }
}

extension AdbClient {
    /// Captures and parses the foreground UI hierarchy of an online Android device
    /// using public `uiautomator dump` + `exec-out cat` and guaranteed cleanup of
    /// the temporary file under `/data/local/tmp/`.
    public func dumpUITree(
        serial: String,
        displayWidth: Int,
        displayHeight: Int,
        maxDepth: Int = 50,
        maxTraversalNodes: Int = 1500,
        timeout: Duration = .seconds(12),
        retryOnIdleError: Bool = true
    ) async throws -> UIElementTreeSnapshot {
        let start = ContinuousClock.now
        let maxAttempts = retryOnIdleError ? 2 : 1
        var lastError: any Error = AdbUITreeError.dumpFailed("unknown error")

        for attempt in 0..<maxAttempts {
            try Task.checkCancellation()
            let elapsed = ContinuousClock.now - start
            let remaining = timeout - elapsed
            if remaining <= .milliseconds(200) {
                throw AdbUITreeError.dumpFailed("timed out before completing UI hierarchy dump")
            }

            do {
                let xmlData = try await captureUITreeXMLOnce(
                    serial: serial,
                    budget: remaining
                )
                let totalElapsed = ContinuousClock.now - start
                let elapsedMs = Int(totalElapsed.components.seconds * 1000)
                    + Int(totalElapsed.components.attoseconds / 1_000_000_000_000_000)
                return try AndroidUITreeParser.parse(
                    xmlData: xmlData,
                    displayWidth: displayWidth,
                    displayHeight: displayHeight,
                    maxDepth: maxDepth,
                    maxTraversalNodes: maxTraversalNodes,
                    elapsedMs: max(0, elapsedMs)
                )
            } catch let error as AdbUITreeError {
                lastError = error
                if case .idleStateUnavailable = error, attempt + 1 < maxAttempts {
                    try await Task.sleep(for: .milliseconds(250))
                    continue
                }
                throw error
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                lastError = error
                throw error
            }
        }
        throw lastError
    }

    private func captureUITreeXMLOnce(
        serial: String,
        budget: Duration
    ) async throws -> Data {
        let remotePath = "/data/local/tmp/dhp-ui-\(UUID().uuidString).xml"
        let dumpTimeout = min(budget, Duration.seconds(12))
        let catTimeout = min(budget, Duration.seconds(8))

        let cleanup: @Sendable () async -> Void = { [self] in
            _ = try? await self.execute(["-s", serial, "shell", "rm", "-f", remotePath], timeout: .seconds(5))
        }
        var cleanedUp = false

        do {
            let dumpResult = try await execute(
                ["-s", serial, "shell", "uiautomator", "dump", remotePath],
                timeout: dumpTimeout
            )
            let combined = (dumpResult.standardOutputText + "\n" + dumpResult.standardErrorText)
                .trimmingCharacters(in: .whitespacesAndNewlines)

            if combined.localizedCaseInsensitiveContains("could not get idle state") {
                throw AdbUITreeError.idleStateUnavailable(combined)
            }
            if combined.localizedCaseInsensitiveContains("null root node") {
                throw AdbUITreeError.nullRootNode(combined)
            }
            if dumpResult.exitCode != 0 || combined.localizedCaseInsensitiveContains("ERROR:") {
                throw AdbUITreeError.dumpFailed(combined.isEmpty ? "exit code \(dumpResult.exitCode)" : combined)
            }

            let catResult = try await execute(
                ["-s", serial, "exec-out", "cat", remotePath],
                timeout: catTimeout
            )
            await cleanup()
            cleanedUp = true

            guard catResult.exitCode == 0 else {
                let errText = catResult.standardErrorText.trimmingCharacters(in: .whitespacesAndNewlines)
                throw AdbUITreeError.dumpFailed(errText.isEmpty ? "could not read dumped hierarchy file" : errText)
            }
            guard !catResult.standardOutput.isEmpty else {
                throw AdbUITreeError.invalidXML("uiautomator produced an empty XML file")
            }
            return catResult.standardOutput
        } catch is CancellationError {
            // Structured detached cleanup guarantees temp files containing screen
            // text are removed even when the calling MCP/CLI task is cancelled.
            if !cleanedUp {
                await Task.detached(priority: .utility) {
                    await cleanup()
                }.value
            }
            throw CancellationError()
        } catch {
            if !cleanedUp {
                if Task.isCancelled {
                    await Task.detached(priority: .utility) {
                        await cleanup()
                    }.value
                } else {
                    await cleanup()
                }
            }
            throw error
        }
    }
}
