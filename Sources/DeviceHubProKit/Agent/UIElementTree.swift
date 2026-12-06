import Foundation

/// Integer pixel point in upright logical display space (matching `tap` / `swipe`).
public struct UIElementPoint: Sendable, Equatable, Codable {
    public let x: Int
    public let y: Int

    public init(x: Int, y: Int) {
        self.x = x
        self.y = y
    }
}

/// Bounding rectangle in upright logical display pixels (matching `tap` / `swipe`).
public struct UIElementBounds: Sendable, Equatable, Codable {
    public let x: Int
    public let y: Int
    public let width: Int
    public let height: Int

    public init(x: Int, y: Int, width: Int, height: Int) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    public var isEmpty: Bool {
        width <= 0 || height <= 0
    }

    public var center: UIElementPoint {
        UIElementPoint(x: x + width / 2, y: y + height / 2)
    }

    /// Visible intersection of this rect with `[0, displayWidth) × [0, displayHeight)`.
    /// Returns `nil` when the element is zero-sized or completely outside the visible screen.
    public func clipped(displayWidth: Int, displayHeight: Int) -> UIElementBounds? {
        guard !isEmpty, displayWidth > 0, displayHeight > 0 else { return nil }
        let left = max(0, x)
        let top = max(0, y)
        let right = min(displayWidth, x + width)
        let bottom = min(displayHeight, y + height)
        let visibleW = right - left
        let visibleH = bottom - top
        guard visibleW > 0, visibleH > 0 else { return nil }
        return UIElementBounds(x: left, y: top, width: visibleW, height: visibleH)
    }
}

/// Canonical cross-platform UI role shared across Android and iOS Simulators.
public enum UIElementRole: String, Sendable, CaseIterable, Codable {
    case application
    case button
    case textField = "text_field"
    case secureTextField = "secure_text_field"
    case searchField = "search_field"
    case toggleSwitch = "switch"
    case checkbox
    case radioButton = "radio_button"
    case staticText = "static_text"
    case image
    case link
    case slider
    case tab
    case tabBar = "tab_bar"
    case heading
    case scrollView = "scroll_view"
    case webView = "web_view"
    case list
    case alert
    case sheet
    case group
    case generic
    case other

    /// True when the role itself represents a user-actionable control.
    public var isInteractiveByRole: Bool {
        switch self {
        case .button, .textField, .secureTextField, .searchField,
             .toggleSwitch, .checkbox, .radioButton, .link, .slider, .tab:
            return true
        case .application, .staticText, .image, .tabBar, .heading,
             .scrollView, .webView, .list, .alert, .sheet, .group, .generic, .other:
            return false
        }
    }

    /// Normalizes common Android, iOS, and natural-language role aliases to a
    /// canonical `UIElementRole`.
    public static func normalize(alias raw: String) -> UIElementRole? {
        let key = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "-", with: "_")
            .replacingOccurrences(of: " ", with: "_")
        if let direct = UIElementRole(rawValue: key) {
            return direct
        }
        let stripped = key.hasPrefix("ax") ? String(key.dropFirst(2)) : key
        switch stripped {
        case "application", "app":
            return .application
        case "button", "imagebutton", "popupbutton", "pop_up_button", "floatingactionbutton":
            return .button
        case "textfield", "text_field", "textarea", "text_area", "edittext", "input", "autocompletetextview":
            return .textField
        case "securetextfield", "secure_text_field", "password", "passwordfield", "password_field":
            return .secureTextField
        case "searchfield", "search_field", "searchbar", "search_bar", "search":
            return .searchField
        case "switch", "toggle", "switchcompat", "materialswitch":
            return .toggleSwitch
        case "checkbox", "check_box":
            return .checkbox
        case "radiobutton", "radio_button", "radio":
            return .radioButton
        case "statictext", "static_text", "textview", "text", "label":
            return .staticText
        case "image", "imageview", "icon":
            return .image
        case "link", "hyperlink":
            return .link
        case "slider", "seekbar", "seek_bar":
            return .slider
        case "tab", "tabbutton", "tab_button":
            return .tab
        case "tabbar", "tab_bar", "tabgroup", "tab_group":
            return .tabBar
        case "heading", "header":
            return .heading
        case "scrollview", "scroll_view", "scrollarea", "scroll_area", "horizontalscrollview", "nestedscrollview":
            return .scrollView
        case "webview", "web_view", "webarea", "web_area":
            return .webView
        case "list", "listview", "recyclerview", "grid", "gridview", "table":
            return .list
        case "alert", "dialog":
            return .alert
        case "sheet", "bottomsheet":
            return .sheet
        case "group", "container", "viewgroup", "linearlayout", "framelayout", "relativelayout", "constraintlayout":
            return .group
        case "generic", "genericelement", "generic_element", "view":
            return .generic
        default:
            return nil
        }
    }
}

/// Text sanitization and password redaction applied at parse/extraction time
/// BEFORE any `query` or selector matching can inspect node contents.
public enum UIElementTextSanitizer {
    public static let maxFieldLength = 512
    public static let redactedPlaceholder = "[redacted]"

    public static func sanitize(_ raw: String?) -> String? {
        guard let raw, !raw.isEmpty else { return nil }
        let cleaned = raw.replacingOccurrences(of: "\0", with: "")
        guard !cleaned.isEmpty else { return nil }
        if cleaned.count <= maxFieldLength {
            return cleaned
        }
        return String(cleaned.prefix(maxFieldLength)) + "…"
    }

    public static func redactIfSecure(_ raw: String?, secure: Bool) -> String? {
        guard let raw, !raw.isEmpty else { return nil }
        if secure {
            return redactedPlaceholder
        }
        return sanitize(raw)
    }
}

/// Unified UI / Accessibility element node for Android and iOS Simulator.
public struct UIElementNode: Sendable, Equatable {
    public let role: UIElementRole
    public let rawRole: String?
    public let text: String?
    public let label: String?
    public let identifier: String?
    public let value: String?
    public let placeholder: String?
    public let help: String?
    public let enabled: Bool
    /// Top-down effective enabled state (`parent.effectiveEnabled && enabled`).
    public let effectiveEnabled: Bool
    public let interactive: Bool
    public let clickable: Bool
    public let scrollable: Bool
    public let focused: Bool
    public let selected: Bool
    public let checked: Bool?
    public let expanded: Bool?
    public let secure: Bool
    public let bounds: UIElementBounds?
    public let children: [UIElementNode]

    public init(
        role: UIElementRole,
        rawRole: String? = nil,
        text: String? = nil,
        label: String? = nil,
        identifier: String? = nil,
        value: String? = nil,
        placeholder: String? = nil,
        help: String? = nil,
        enabled: Bool = true,
        effectiveEnabled: Bool? = nil,
        interactive: Bool? = nil,
        clickable: Bool = false,
        scrollable: Bool = false,
        focused: Bool = false,
        selected: Bool = false,
        checked: Bool? = nil,
        expanded: Bool? = nil,
        secure: Bool = false,
        bounds: UIElementBounds? = nil,
        children: [UIElementNode] = []
    ) {
        self.role = role
        self.rawRole = UIElementTextSanitizer.sanitize(rawRole)
        self.text = UIElementTextSanitizer.redactIfSecure(text, secure: secure)
        self.label = UIElementTextSanitizer.sanitize(label)
        self.identifier = UIElementTextSanitizer.sanitize(identifier)
        self.value = UIElementTextSanitizer.redactIfSecure(value, secure: secure)
        self.placeholder = UIElementTextSanitizer.sanitize(placeholder)
        self.help = UIElementTextSanitizer.sanitize(help)
        self.enabled = enabled
        self.effectiveEnabled = effectiveEnabled ?? enabled
        self.clickable = clickable
        self.scrollable = scrollable
        self.focused = focused
        self.selected = selected
        self.checked = checked
        self.expanded = expanded
        self.secure = secure
        self.bounds = bounds
        self.children = children
        self.interactive = interactive ?? (
            role.isInteractiveByRole || clickable || scrollable || checked != nil
        )
    }

    /// Primary human-readable label for a clickable container whose text lives
    /// in a child `TextView` (common in Android XML / Jetpack Compose layouts).
    public var aggregatedText: String? {
        if let text, !text.isEmpty { return text }
        if let label, !label.isEmpty { return label }
        guard clickable || role.isInteractiveByRole else { return nil }
        return firstDescendantVisibleText(in: children, remainingDepth: 4)
    }

    private func firstDescendantVisibleText(in nodes: [UIElementNode], remainingDepth: Int) -> String? {
        guard remainingDepth > 0 else { return nil }
        for child in nodes {
            if let text = child.text, !text.isEmpty, text != UIElementTextSanitizer.redactedPlaceholder {
                return text
            }
            if let label = child.label, !label.isEmpty {
                return label
            }
            if let nested = firstDescendantVisibleText(in: child.children, remainingDepth: remainingDepth - 1) {
                return nested
            }
        }
        return nil
    }
}

/// One parsed UI hierarchy snapshot from an Android device or iOS simulator.
public struct UIElementTreeSnapshot: Sendable, Equatable {
    public let platform: String
    public let displayWidth: Int
    public let displayHeight: Int
    public let roots: [UIElementNode]
    public let totalVisited: Int
    public let truncated: Bool
    public let elapsedMs: Int

    public init(
        platform: String,
        displayWidth: Int,
        displayHeight: Int,
        roots: [UIElementNode],
        totalVisited: Int,
        truncated: Bool,
        elapsedMs: Int
    ) {
        self.platform = platform
        self.displayWidth = displayWidth
        self.displayHeight = displayHeight
        self.roots = roots
        self.totalVisited = totalVisited
        self.truncated = truncated
        self.elapsedMs = elapsedMs
    }
}

// MARK: - Selector & Matching

public enum UIElementSelectorError: Error, Sendable, Equatable, CustomStringConvertible {
    case emptySelector
    case invalidIndex(Int)

    public var description: String {
        switch self {
        case .emptySelector:
            return "At least one non-empty selector field ('text', 'label', 'id', or 'role') is required."
        case .invalidIndex(let value):
            return "Selector 'index' (\(value)) must be between 0 and 100."
        }
    }
}

/// Cross-platform element selector for `tap_element` and `wait_for_element`.
public struct UIElementSelector: Sendable, Equatable {
    public let text: String?
    public let label: String?
    public let id: String?
    public let role: String?
    public let exact: Bool
    public let index: Int

    public init(
        text: String? = nil,
        label: String? = nil,
        id: String? = nil,
        role: String? = nil,
        exact: Bool = false,
        index: Int = 0
    ) throws {
        let normText = Self.trimmedNonEmpty(text)
        let normLabel = Self.trimmedNonEmpty(label)
        let normID = Self.trimmedNonEmpty(id)
        let normRole = Self.trimmedNonEmpty(role)
        guard normText != nil || normLabel != nil || normID != nil || normRole != nil else {
            throw UIElementSelectorError.emptySelector
        }
        guard (0...100).contains(index) else {
            throw UIElementSelectorError.invalidIndex(index)
        }
        self.text = normText
        self.label = normLabel
        self.id = normID
        self.role = normRole
        self.exact = exact
        self.index = index
    }

    public var canonicalRole: UIElementRole? {
        role.flatMap(UIElementRole.normalize(alias:))
    }

    public var summaryDescription: String {
        var parts: [String] = []
        if let text { parts.append("text='\(text)'") }
        if let label { parts.append("label='\(label)'") }
        if let id { parts.append("id='\(id)'") }
        if let role { parts.append("role='\(role)'") }
        if exact { parts.append("exact=true") }
        if index > 0 { parts.append("index=\(index)") }
        return parts.joined(separator: ", ")
    }

    private static func trimmedNonEmpty(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

/// One element matching a `UIElementSelector`, with its tree path for
/// ancestor-descendant deduplication.
public struct UIElementMatch: Sendable, Equatable {
    public let node: UIElementNode
    public let depth: Int
    public let path: [Int]

    public init(node: UIElementNode, depth: Int, path: [Int]) {
        self.node = node
        self.depth = depth
        self.path = path
    }
}

public enum UIElementMatcher {
    /// Finds every node in `snapshot` matching `selector` (always post-redaction).
    ///
    /// When `deduplicateAncestors` is `true` (used by `tap_element`), if both a
    /// container and one of its descendants match the same selector (for example
    /// an Android clickable container whose aggregated text equals its child
    /// `TextView`), only the best single tap target is kept so `fail_if_ambiguous`
    /// does not false-positive.
    public static func findMatches(
        in snapshot: UIElementTreeSnapshot,
        selector: UIElementSelector,
        deduplicateAncestors: Bool = false
    ) -> [UIElementMatch] {
        var matches: [UIElementMatch] = []
        func visit(_ nodes: [UIElementNode], depth: Int, prefix: [Int]) {
            for (idx, node) in nodes.enumerated() {
                let path = prefix + [idx]
                if matchesNode(node, selector: selector) {
                    matches.append(UIElementMatch(node: node, depth: depth, path: path))
                }
                if !node.children.isEmpty {
                    visit(node.children, depth: depth + 1, prefix: path)
                }
            }
        }
        visit(snapshot.roots, depth: 0, prefix: [])
        guard deduplicateAncestors, matches.count > 1 else {
            return matches
        }
        return deduplicateAncestorDescendantMatches(
            matches,
            displayWidth: snapshot.displayWidth,
            displayHeight: snapshot.displayHeight
        )
    }

    /// Evaluates whether a single already-redacted node matches `selector`.
    public static func matchesNode(_ node: UIElementNode, selector: UIElementSelector) -> Bool {
        if let wantedRole = selector.role {
            let roleMatches: Bool
            if let canonical = selector.canonicalRole {
                roleMatches = (node.role == canonical)
            } else {
                roleMatches = node.role.rawValue.caseInsensitiveCompare(wantedRole) == .orderedSame
                    || (node.rawRole?.caseInsensitiveCompare(wantedRole) == .orderedSame)
            }
            guard roleMatches else { return false }
        }

        if let wantedLabel = selector.label {
            guard matchesString(node.label, target: wantedLabel, exact: selector.exact) else {
                return false
            }
        }

        if let wantedID = selector.id {
            guard matchesIdentifier(node.identifier, target: wantedID, exact: selector.exact) else {
                return false
            }
        }

        if let wantedText = selector.text {
            // Cross-platform ergonomics: iOS buttons put visible title in `label`,
            // iOS text/search fields put visible typed text in `value` (when not
            // secure), while Android puts both in `text`. Clickable containers
            // without own text also expose their aggregated child text.
            let matchesFieldValue = !node.secure
                && (node.role == .textField || node.role == .searchField)
                && matchesString(node.value, target: wantedText, exact: selector.exact)
            let textMatches = matchesString(node.text, target: wantedText, exact: selector.exact)
                || matchesString(node.label, target: wantedText, exact: selector.exact)
                || matchesFieldValue
                || (node.clickable && node.text == nil && node.label == nil
                    && matchesString(node.aggregatedText, target: wantedText, exact: selector.exact))
            guard textMatches else { return false }
        }

        return true
    }

    /// Matches a free-form `query` substring filter over redacted node fields.
    public static func matchesQuery(_ node: UIElementNode, query: String) -> Bool {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return true }
        let fields: [String?] = [
            node.text,
            node.label,
            node.identifier,
            node.value,
            node.placeholder,
            node.role.rawValue,
            node.rawRole,
            node.clickable ? node.aggregatedText : nil,
        ]
        return fields.contains { field in
            guard let field, !field.isEmpty else { return false }
            return field.localizedCaseInsensitiveContains(trimmed)
        }
    }

    private static func matchesString(_ candidate: String?, target: String, exact: Bool) -> Bool {
        guard let candidate, !candidate.isEmpty else { return false }
        if exact {
            return candidate == target
        }
        return candidate.localizedCaseInsensitiveContains(target)
    }

    private static func matchesIdentifier(_ candidate: String?, target: String, exact: Bool) -> Bool {
        guard let candidate, !candidate.isEmpty else { return false }
        if matchesString(candidate, target: target, exact: exact) {
            return true
        }
        // On Android, resource-id has the form "com.example.app:id/login_button".
        // Allow callers to match just "login_button" when they omit ":id/".
        if !target.contains(":id/"), let range = candidate.range(of: ":id/") {
            let shortID = String(candidate[range.upperBound...])
            return matchesString(shortID, target: target, exact: exact)
        }
        return false
    }

    private static func deduplicateAncestorDescendantMatches(
        _ matches: [UIElementMatch],
        displayWidth: Int,
        displayHeight: Int
    ) -> [UIElementMatch] {
        var dropped = Set<Int>()
        for i in 0..<matches.count {
            if dropped.contains(i) { continue }
            for j in (i + 1)..<matches.count {
                if dropped.contains(j) { continue }
                let ancestorIdx: Int
                let descendantIdx: Int
                if isStrictPrefix(matches[i].path, of: matches[j].path) {
                    ancestorIdx = i
                    descendantIdx = j
                } else if isStrictPrefix(matches[j].path, of: matches[i].path) {
                    ancestorIdx = j
                    descendantIdx = i
                } else {
                    continue
                }
                let ancestor = matches[ancestorIdx].node
                let descendant = matches[descendantIdx].node
                let ancestorVisible = ancestor.bounds?.clipped(displayWidth: displayWidth, displayHeight: displayHeight) != nil
                let descendantVisible = descendant.bounds?.clipped(displayWidth: displayWidth, displayHeight: displayHeight) != nil

                if ancestor.clickable && !descendant.clickable && ancestorVisible {
                    dropped.insert(descendantIdx)
                } else if descendant.clickable && !ancestor.clickable && descendantVisible {
                    dropped.insert(ancestorIdx)
                } else if descendantVisible {
                    dropped.insert(ancestorIdx)
                } else if ancestorVisible {
                    dropped.insert(descendantIdx)
                } else {
                    dropped.insert(descendantIdx)
                }
            }
        }
        return matches.enumerated().compactMap { dropped.contains($0.offset) ? nil : $0.element }
    }

    private static func isStrictPrefix(_ prefix: [Int], of path: [Int]) -> Bool {
        guard prefix.count < path.count else { return false }
        for i in 0..<prefix.count where prefix[i] != path[i] {
            return false
        }
        return true
    }
}

// MARK: - Compact Output DTOs & Filtering

/// Output wire format for `get_ui_tree`.
public enum UIElementTreeOutputFormat: String, Sendable {
    case flat
    case tree
}

/// Compact, token-lean JSON representation of one UI element.
public struct UIElementNodeDTO: Sendable, Equatable, Encodable {
    public let role: String
    public let raw_role: String?
    public let text: String?
    public let label: String?
    public let identifier: String?
    public let value: String?
    public let placeholder: String?
    public let enabled: Bool
    public let interactive: Bool
    public let clickable: Bool?
    public let scrollable: Bool?
    public let focused: Bool?
    public let selected: Bool?
    public let checked: Bool?
    public let expanded: Bool?
    public let secure: Bool?
    public let depth: Int?
    public let bounds: UIElementBounds?
    public let center: UIElementPoint?
    public let children: [UIElementNodeDTO]?

    public init(
        node: UIElementNode,
        depth: Int? = nil,
        includeBounds: Bool = true,
        useAggregatedTextFallback: Bool = false,
        children: [UIElementNodeDTO]? = nil
    ) {
        self.role = node.role.rawValue
        self.raw_role = node.rawRole
        if let ownText = node.text {
            self.text = ownText
        } else if useAggregatedTextFallback, node.label == nil {
            self.text = node.aggregatedText
        } else {
            self.text = nil
        }
        self.label = node.label
        self.identifier = node.identifier
        self.value = node.value
        self.placeholder = node.placeholder
        self.enabled = node.effectiveEnabled
        self.interactive = node.interactive
        self.clickable = node.clickable ? true : nil
        self.scrollable = node.scrollable ? true : nil
        self.focused = node.focused ? true : nil
        self.selected = node.selected ? true : nil
        self.checked = node.checked
        self.expanded = node.expanded
        self.secure = node.secure ? true : nil
        self.depth = depth
        if includeBounds, let bounds = node.bounds, !bounds.isEmpty {
            self.bounds = bounds
            self.center = bounds.center
        } else {
            self.bounds = nil
            self.center = nil
        }
        self.children = children
    }
}

public struct UIElementFormattedResult: Sendable, Equatable {
    public let nodes: [UIElementNodeDTO]
    public let returnedCount: Int
    public let truncated: Bool

    public init(nodes: [UIElementNodeDTO], returnedCount: Int, truncated: Bool) {
        self.nodes = nodes
        self.returnedCount = returnedCount
        self.truncated = truncated
    }
}

public enum UIElementTreeFormatter {
    public static func format(
        snapshot: UIElementTreeSnapshot,
        format: UIElementTreeOutputFormat,
        interactiveOnly: Bool,
        query: String?,
        maxDepth: Int,
        maxNodes: Int,
        includeBounds: Bool
    ) -> UIElementFormattedResult {
        let trimmedQuery = query?.trimmingCharacters(in: .whitespacesAndNewlines)
        let activeQuery = (trimmedQuery?.isEmpty == false) ? trimmedQuery : nil
        let isFiltered = interactiveOnly || activeQuery != nil

        func keeps(_ node: UIElementNode) -> Bool {
            if interactiveOnly && !node.interactive {
                return false
            }
            if let activeQuery, !UIElementMatcher.matchesQuery(node, query: activeQuery) {
                return false
            }
            return true
        }

        func containsKept(_ nodes: [UIElementNode]) -> Bool {
            for node in nodes {
                if keeps(node) { return true }
                if !node.children.isEmpty && containsKept(node.children) { return true }
            }
            return false
        }

        switch format {
        case .flat:
            var output: [UIElementNodeDTO] = []
            var truncated = snapshot.truncated
            func walk(_ nodes: [UIElementNode], depth: Int) {
                guard depth <= maxDepth else {
                    if isFiltered ? containsKept(nodes) : !nodes.isEmpty {
                        truncated = true
                    }
                    return
                }
                for node in nodes {
                    if keeps(node) {
                        if output.count >= maxNodes {
                            truncated = true
                            return
                        }
                        output.append(UIElementNodeDTO(
                            node: node,
                            depth: depth,
                            includeBounds: includeBounds,
                            useAggregatedTextFallback: interactiveOnly,
                            children: nil
                        ))
                    }
                    if !node.children.isEmpty {
                        walk(node.children, depth: depth + 1)
                        if output.count >= maxNodes && truncated {
                            return
                        }
                    }
                }
            }
            walk(snapshot.roots, depth: 0)
            return UIElementFormattedResult(nodes: output, returnedCount: output.count, truncated: truncated)

        case .tree:
            var emitted = 0
            var truncated = snapshot.truncated

            // When filtered (`interactive_only` or `query`), hoist matching
            // descendants to their nearest surviving ancestor rather than
            // dropping entire subtrees under non-matching wrapper containers.
            func build(_ nodes: [UIElementNode], depth: Int) -> [UIElementNodeDTO] {
                guard depth <= maxDepth else {
                    if isFiltered ? containsKept(nodes) : !nodes.isEmpty {
                        truncated = true
                    }
                    return []
                }
                var result: [UIElementNodeDTO] = []
                for node in nodes {
                    if emitted >= maxNodes {
                        truncated = true
                        break
                    }
                    let keep = keeps(node)
                    if keep {
                        emitted += 1
                        let childDTOs = node.children.isEmpty ? [] : build(node.children, depth: depth + 1)
                        result.append(UIElementNodeDTO(
                            node: node,
                            depth: nil,
                            includeBounds: includeBounds,
                            useAggregatedTextFallback: interactiveOnly,
                            children: childDTOs.isEmpty ? nil : childDTOs
                        ))
                    } else if isFiltered && !node.children.isEmpty {
                        let hoisted = build(node.children, depth: depth + 1)
                        result.append(contentsOf: hoisted)
                    }
                }
                return result
            }
            let roots = build(snapshot.roots, depth: 0)
            return UIElementFormattedResult(nodes: roots, returnedCount: emitted, truncated: truncated)
        }
    }
}
