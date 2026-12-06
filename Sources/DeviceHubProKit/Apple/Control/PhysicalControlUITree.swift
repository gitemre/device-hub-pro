import CoreGraphics
import Foundation

/// Wire node returned by `ios/agent` `POST /tree` (public `XCUIElementSnapshot`).
public struct PhysicalControlUITreeNode: Sendable, Equatable, Decodable {
    public let type: String
    public let id: String?
    public let label: String?
    public let title: String?
    public let value: String?
    public let placeholder: String?
    public let frame: [Double]?
    public let enabled: Bool?
    public let selected: Bool?
    public let focused: Bool?
    public let secure: Bool?
    public let children: [PhysicalControlUITreeNode]?

    public init(
        type: String,
        id: String? = nil,
        label: String? = nil,
        title: String? = nil,
        value: String? = nil,
        placeholder: String? = nil,
        frame: [Double]? = nil,
        enabled: Bool? = nil,
        selected: Bool? = nil,
        focused: Bool? = nil,
        secure: Bool? = nil,
        children: [PhysicalControlUITreeNode]? = nil
    ) {
        self.type = type
        self.id = id
        self.label = label
        self.title = title
        self.value = value
        self.placeholder = placeholder
        self.frame = frame
        self.enabled = enabled
        self.selected = selected
        self.focused = focused
        self.secure = secure
        self.children = children
    }
}

/// Wire payload returned by `ios/agent` `POST /tree`.
public struct PhysicalControlUITreeResponse: Sendable, Equatable, Decodable {
    public let ref: String?
    public let orientation: String?
    public let rootWidth: Double
    public let rootHeight: Double
    public let scale: Double
    public let totalVisited: Int
    public let truncated: Bool
    public let elapsedMs: Int
    public let roots: [PhysicalControlUITreeNode]

    public init(
        ref: String? = nil,
        orientation: String? = nil,
        rootWidth: Double,
        rootHeight: Double,
        scale: Double,
        totalVisited: Int,
        truncated: Bool,
        elapsedMs: Int,
        roots: [PhysicalControlUITreeNode]
    ) {
        self.ref = ref
        self.orientation = orientation
        self.rootWidth = rootWidth
        self.rootHeight = rootHeight
        self.scale = scale
        self.totalVisited = totalVisited
        self.truncated = truncated
        self.elapsedMs = elapsedMs
        self.roots = roots
    }

    public var rootPointsSize: CGSize {
        CGSize(width: rootWidth, height: rootHeight)
    }
}

/// Parses `POST /tree` responses from the public XCTest runner into the unified
/// cross-platform `UIElementTreeSnapshot`, applying defense-in-depth password
/// and keyboard QuickType/AutoFill redaction and projecting frames into upright
/// display pixels matching `screenshot`.
public enum PhysicalControlUITreeParser {
    public static let maxResponseBytes = 4 * 1024 * 1024

    private static let safeKeyboardButtonLabels: Set<String> = [
        "return", "done", "search", "go", "next", "send", "join", "route",
        "continue", "dismiss", "hide keyboard", "emoji", "dictation", "next keyboard",
        "shift", "delete", "more", "numbers", "letters",
    ]

    public static func decode(data: Data) throws -> PhysicalControlUITreeResponse {
        guard data.count <= maxResponseBytes else {
            throw PhysicalControlError.badResponse("UI tree response exceeded the 4 MiB safety limit")
        }
        do {
            return try JSONDecoder().decode(PhysicalControlUITreeResponse.self, from: data)
        } catch {
            throw PhysicalControlError.badResponse("invalid UI tree JSON")
        }
    }

    public static func toSnapshot(
        _ response: PhysicalControlUITreeResponse,
        geometry: PhysicalAgentGeometry?
    ) -> UIElementTreeSnapshot {
        let safeScale = (response.scale.isFinite && response.scale > 0) ? response.scale : 1.0
        let rootSize = response.rootPointsSize
        let fallbackWidth = rootSize.width.isFinite && rootSize.width > 0
            ? Int((rootSize.width * safeScale).rounded())
            : 0
        let fallbackHeight = rootSize.height.isFinite && rootSize.height > 0
            ? Int((rootSize.height * safeScale).rounded())
            : 0

        let effectiveGeometry = geometry ?? PhysicalAgentGeometry(
            displayWidth: fallbackWidth,
            displayHeight: fallbackHeight,
            viewKind: .screenshots,
            stagePose: response.orientation.flatMap(PhysicalControlOrientation.init(rawValue:)),
            interfaceIsLandscape: rootSize.width > rootSize.height,
            portraitPoints: CGSize(
                width: min(rootSize.width, rootSize.height),
                height: max(rootSize.width, rootSize.height)
            )
        )

        let hasFocusedSecureField = containsFocusedSecureField(response.roots)
        let convertedRoots = response.roots.map {
            convert(
                node: $0,
                rootSize: rootSize,
                geometry: effectiveGeometry,
                parentEnabled: true,
                parentSecure: false,
                inKeyboard: false,
                hasFocusedSecureField: hasFocusedSecureField
            )
        }

        return UIElementTreeSnapshot(
            platform: "ios",
            displayWidth: effectiveGeometry.displayWidth,
            displayHeight: effectiveGeometry.displayHeight,
            roots: convertedRoots,
            totalVisited: response.totalVisited,
            truncated: response.truncated,
            elapsedMs: response.elapsedMs
        )
    }

    private static func containsFocusedSecureField(_ nodes: [PhysicalControlUITreeNode]) -> Bool {
        for node in nodes {
            if (node.type == "secureTextField" || node.secure == true) && node.focused == true {
                return true
            }
            if let children = node.children, containsFocusedSecureField(children) {
                return true
            }
        }
        return false
    }

    private static func convert(
        node: PhysicalControlUITreeNode,
        rootSize: CGSize,
        geometry: PhysicalAgentGeometry,
        parentEnabled: Bool,
        parentSecure: Bool,
        inKeyboard: Bool,
        hasFocusedSecureField: Bool
    ) -> UIElementNode {
        let isSecureSelf = (node.type == "secureTextField") || (node.secure == true && !parentSecure)
        let isSecureDescendant = parentSecure
        let effectiveSecure = isSecureSelf || isSecureDescendant
        let nodeEnabled = node.enabled ?? true
        let effectiveEnabled = parentEnabled && nodeEnabled
        let nodeInKeyboard = inKeyboard || (node.type == "keyboard")

        let (role, rawRole, clickable, scrollable) = mapRole(node.type)

        // Defense-in-depth keyboard AutoFill / QuickType protection (mirrors AgentActions.swift).
        let isKeyboardNonKey = nodeInKeyboard && node.type != "keyboard" && node.type != "key"
        let isAllowedKeyboardButton: Bool = {
            guard isKeyboardNonKey else { return false }
            let candidate = (node.id?.isEmpty == false ? node.id! : (node.label ?? ""))
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            return safeKeyboardButtonLabels.contains(candidate)
        }()

        var outText: String?
        var outLabel: String?
        var outValue: String?
        var outPlaceholder: String?
        let outID = UIElementTextSanitizer.sanitize(node.id)

        if isSecureDescendant {
            outLabel = UIElementTextSanitizer.redactIfSecure(node.label, secure: true)
            outText = UIElementTextSanitizer.redactIfSecure(node.title, secure: true)
            outValue = UIElementTextSanitizer.redactIfSecure(node.value, secure: true)
            outPlaceholder = nil
        } else if isSecureSelf {
            outLabel = UIElementTextSanitizer.sanitize(node.label)
            outText = UIElementTextSanitizer.sanitize(node.title)
            outPlaceholder = UIElementTextSanitizer.sanitize(node.placeholder)
            outValue = UIElementTextSanitizer.redactIfSecure(node.value, secure: true)
        } else if isKeyboardNonKey && !isAllowedKeyboardButton {
            outLabel = nil
            outText = nil
            outValue = nil
            outPlaceholder = nil
        } else if nodeInKeyboard && node.type == "key" && hasFocusedSecureField {
            outLabel = UIElementTextSanitizer.sanitize(node.label)
            outText = nil
            outValue = nil
            outPlaceholder = nil
        } else {
            outLabel = UIElementTextSanitizer.sanitize(node.label)
            outText = UIElementTextSanitizer.sanitize(node.title)
            outValue = UIElementTextSanitizer.sanitize(node.value)
            outPlaceholder = UIElementTextSanitizer.sanitize(node.placeholder)
        }

        // For staticText nodes where XCTest populates `label` instead of `title`, keep `text`
        // populated cleanly (matching SimulatorAccessibilityReader). Likewise, surface non-secure
        // textField/searchField `value` into `text` so `wait_for_element(text:)` works identically
        // across Android, iOS Simulator, and Physical iPhone.
        if role == .staticText && outText == nil && outLabel != nil {
            outText = outLabel
        } else if (role == .textField || role == .searchField) && !effectiveSecure && outText == nil && outValue != nil {
            outText = outValue
        }

        let checked: Bool? = {
            guard role == .toggleSwitch || role == .checkbox || role == .radioButton else { return nil }
            switch outValue?.lowercased() {
            case "1", "true", "on": return true
            case "0", "false", "off": return false
            default: return nil
            }
        }()

        let bounds: UIElementBounds? = {
            guard let frame = node.frame, frame.count == 4 else { return nil }
            let rect = CGRect(x: frame[0], y: frame[1], width: frame[2], height: frame[3])
            return geometry.runnerRectToStagePixels(rect, rootPointsSize: rootSize)
        }()

        let childNodes = (node.children ?? []).map {
            convert(
                node: $0,
                rootSize: rootSize,
                geometry: geometry,
                parentEnabled: effectiveEnabled,
                parentSecure: effectiveSecure,
                inKeyboard: nodeInKeyboard,
                hasFocusedSecureField: hasFocusedSecureField
            )
        }

        let interactive = role.isInteractiveByRole || clickable || node.type == "key"
        return UIElementNode(
            role: role,
            rawRole: rawRole,
            text: outText,
            label: outLabel,
            identifier: outID,
            value: outValue,
            placeholder: outPlaceholder,
            help: nil,
            enabled: nodeEnabled,
            effectiveEnabled: effectiveEnabled,
            interactive: interactive,
            clickable: clickable || node.type == "key",
            scrollable: scrollable,
            focused: node.focused ?? false,
            selected: node.selected ?? false,
            checked: checked,
            expanded: nil,
            secure: effectiveSecure,
            bounds: bounds,
            children: childNodes
        )
    }

    private static func mapRole(_ type: String) -> (role: UIElementRole, rawRole: String, clickable: Bool, scrollable: Bool) {
        let rawRole: String = {
            guard let first = type.first else { return "XCUIElementTypeOther" }
            return "XCUIElementType" + first.uppercased() + type.dropFirst()
        }()

        switch type {
        case "application":
            return (.application, rawRole, false, false)
        case "button", "popUpButton", "menuButton", "toolbarButton", "disclosureTriangle", "menuItem", "key":
            return (.button, rawRole, true, false)
        case "textField", "textView", "comboBox":
            return (.textField, rawRole, true, false)
        case "secureTextField":
            return (.secureTextField, rawRole, true, false)
        case "searchField":
            return (.searchField, rawRole, true, false)
        case "switch", "toggle":
            return (.toggleSwitch, rawRole, true, false)
        case "checkBox":
            return (.checkbox, rawRole, true, false)
        case "radioButton":
            return (.radioButton, rawRole, true, false)
        case "staticText":
            return (.staticText, rawRole, false, false)
        case "icon":
            // SpringBoard Home Screen / Dock app icons (`XCUIElementTypeIcon`) are tappable buttons.
            return (.button, rawRole, true, false)
        case "image":
            return (.image, rawRole, false, false)
        case "link":
            return (.link, rawRole, true, false)
        case "slider", "stepper":
            return (.slider, rawRole, true, false)
        case "tab":
            return (.tab, rawRole, true, false)
        case "tabBar", "tabGroup", "segmentedControl":
            return (.tabBar, rawRole, false, false)
        case "navigationBar":
            return (.heading, rawRole, false, false)
        case "scrollView":
            return (.scrollView, rawRole, false, true)
        case "webView":
            return (.webView, rawRole, false, true)
        case "table", "collectionView", "outline", "picker", "pickerWheel":
            return (.list, rawRole, false, true)
        case "alert", "dialog":
            return (.alert, rawRole, false, false)
        case "sheet", "popover":
            return (.sheet, rawRole, false, false)
        case "cell", "tableRow", "outlineRow":
            return (.group, rawRole, true, false)
        case "window", "group", "toolbar", "statusBar", "keyboard", "radioGroup", "datePicker", "map", "menu", "menuBar":
            return (.group, rawRole, false, false)
        default:
            return (.other, rawRole, false, false)
        }
    }
}
