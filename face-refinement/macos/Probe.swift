import AppKit
import ApplicationServices
import CoreGraphics
import ImageIO
import ScreenCaptureKit
import SwiftUI
import UniformTypeIdentifiers

private let resolveID = "com.blackmagic-design.DaVinciResolve"

@main
struct FaceRefinementProbe: App {
    var body: some Scene {
        WindowGroup("Face Refinement Probe") {
            ProbeView()
                .frame(minWidth: 420, minHeight: 245)
        }
    }
}

private struct ProbeView: View {
    @State private var result = "Check permissions to inspect the Resolve Color window."
    @State private var checking = false
    @State private var running = false
    @State private var stopped = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Face Refinement Probe").font(.title2.bold())
            Text("Inspect the disposable Resolve project to test which Color controls macOS can see.")
                .foregroundStyle(.secondary)
            HStack {
                Button("Request Accessibility") {
                    let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
                    _ = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
                    refresh()
                }
                Button("Request Screen Recording") {
                    _ = CGRequestScreenCaptureAccess()
                    refresh()
                }
            }
            HStack {
                Button("Check permissions", action: refresh)
                Button("Inspect Resolve") {
                    checking = true
                    Task {
                        defer { checking = false }
                        do {
                            result = try await inspectResolve()
                        } catch {
                            result = error.localizedDescription
                        }
                    }
                }
                .disabled(checking)
                .keyboardShortcut(.defaultAction)
            }
            Text(result)
                .font(.callout.monospaced())
                .textSelection(.enabled)
                .accessibilityLabel(result)
            HStack {
                Button("Run disposable batch") {
                    running = true
                    stopped = false
                    Task {
                        defer { running = false }
                        do {
                            try await runLab(
                                validate: { if stopped { throw LabError("Stopped by operator") } },
                                show: { result = $0 }
                            )
                        } catch {
                            result = error.localizedDescription
                        }
                    }
                }
                .disabled(running || checking)
                Button("Stop") { stopped = true }
                    .disabled(!running || stopped)
            }
        }
        .padding(20)
    }

    private func refresh() {
        result = permissionSummary()
    }
}

private func permissionSummary() -> String {
    let accessibility = AXIsProcessTrusted() ? "granted" : "required"
    let recording = CGPreflightScreenCaptureAccess() ? "granted" : "required"
    return "Accessibility \(accessibility)\nScreen Recording \(recording)"
}

private func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else {
        return nil
    }
    return value
}

private func inspectResolve() async throws -> String {
    guard AXIsProcessTrusted(), CGPreflightScreenCaptureAccess() else { return permissionSummary() }
    guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: resolveID).first else {
        return "Open Resolve on the Color page of the disposable project."
    }

    let root = AXUIElementCreateApplication(app.processIdentifier)
    // Bound the read so a large timeline cannot hang this inspection.
    AXUIElementSetMessagingTimeout(root, 0.25)
    var pending = [root]
    var visited = Set<AXUIElement>()
    var detect = 0
    var track = 0
    while let element = pending.popLast(), visited.count < 2_000 {
        guard visited.insert(element).inserted else { continue }
        var names: CFArray?
        if AXUIElementCopyActionNames(element, &names) == .success,
           (names as? [String])?.contains(kAXPressAction) == true {
            let labels = [kAXTitleAttribute, kAXDescriptionAttribute, kAXHelpAttribute]
                .compactMap { attribute(element, $0) as? String }
                .map { $0.lowercased() }
            if labels.contains("detect faces in frame") { detect += 1 }
            if labels.contains("track forward then reverse") { track += 1 }
        }
        if let children = attribute(element, kAXChildrenAttribute) as? [AXUIElement] {
            pending.append(contentsOf: children)
        }
    }

    let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
    let windows = content.windows.filter { $0.owningApplication?.bundleIdentifier == resolveID }
    guard let window = windows.max(by: { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }) else {
        return "No visible Resolve window. Bring the disposable project to the foreground."
    }
    let configuration = SCStreamConfiguration()
    let filter = SCContentFilter(desktopIndependentWindow: window)
    configuration.width = Int(filter.contentRect.width * CGFloat(filter.pointPixelScale))
    configuration.height = Int(filter.contentRect.height * CGFloat(filter.pointPixelScale))
    configuration.showsCursor = false
    let frame = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration)
    return """
    Resolve Accessibility elements inspected: \(visited.count)
    Actionable Detect controls: \(detect)
    Actionable Track controls: \(track)
    Resolve window capture: \(frame.width) × \(frame.height)
    """
}

private struct LabError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

@MainActor
private func runLab(validate: () throws -> Void, show: (String) -> Void) async throws {
    guard AXIsProcessTrusted(), CGPreflightScreenCaptureAccess() else {
        throw LabError(permissionSummary())
    }
    guard let root = Bundle.main.object(forInfoDictionaryKey: "FaceRefinementSourceRoot") as? String else {
        throw LabError("Development source directory is unavailable")
    }
    guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: resolveID).first else {
        throw LabError("Open Resolve with the three-clip disposable timeline")
    }
    if NSWorkspace.shared.frontmostApplication?.processIdentifier != app.processIdentifier {
        NSApp.yieldActivation(to: app)
        _ = app.activate(from: .current, options: [])
        if NSWorkspace.shared.frontmostApplication?.processIdentifier != app.processIdentifier,
           let url = app.bundleURL {
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = true
            configuration.createsNewApplicationInstance = false
            _ = try await NSWorkspace.shared.openApplication(at: url, configuration: configuration)
        }
        let deadline = ContinuousClock.now + .seconds(3)
        while NSWorkspace.shared.frontmostApplication?.processIdentifier != app.processIdentifier {
            try validate()
            guard ContinuousClock.now < deadline else { throw LabError("Could not bring Resolve to the foreground") }
            try await Task.sleep(for: .milliseconds(50))
        }
    }
    let scratch = FileManager.default.temporaryDirectory
        .appendingPathComponent("face-refinement-lab-" + UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false,
                                            attributes: [.posixPermissions: 0o700])
    let process = Process()
    let input = Pipe()
    let output = Pipe()
    process.executableURL = URL(fileURLWithPath:
        "/Applications/DaVinci Resolve/DaVinci Resolve.app/Contents/Applications/ResolvePython")
    process.arguments = [root + "/macos/run-lab.py", scratch.path]
    var env = ProcessInfo.processInfo.environment
    env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
    if let glyph = Bundle.main.url(forResource: "TrackGlyph", withExtension: "json") {
        env["FACE_REFINEMENT_LAB_GLYPH"] = glyph.path
    }
    process.environment = env
    process.standardInput = input
    process.standardOutput = output
    try process.run()
    defer {
        if process.isRunning { process.terminate() }
        try? input.fileHandleForWriting.close()
        try? FileManager.default.removeItem(at: scratch)
    }

    let ax = AXUIElementCreateApplication(app.processIdentifier)
    AXUIElementSetMessagingTimeout(ax, 0.5)
    var screenFrame: CGRect?
    var pixelSize: CGSize?
    var captures = 0
    for try await line in output.fileHandleForReading.bytes.lines {
        var response: [String: Any] = [:]
        do {
            guard let request = try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  let operation = request["operation"] as? String else {
                throw LabError("Invalid request from the lab worker")
            }
            if operation == "log", let message = request["message"] as? String {
                show(message)
            } else {
                try validate()
                guard let focused = attribute(ax, kAXFocusedWindowAttribute),
                      CFGetTypeID(focused) == AXUIElementGetTypeID() else {
                    throw LabError("Resolve has no focused project window")
                }
                let windowElement = unsafeBitCast(focused, to: AXUIElement.self)
                let title = attribute(windowElement, kAXTitleAttribute) as? String
                guard title?.hasPrefix("Face Refinement API Lab ") == true,
                      attribute(windowElement, kAXSubroleAttribute) as? String != kAXDialogSubrole else {
                    throw LabError("Resolve left the disposable project or opened a dialog")
                }
                switch operation {
                case "check":
                    break
                case "capture":
                    let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
                    let windows = content.windows.filter {
                        $0.owningApplication?.processID == app.processIdentifier
                            && $0.title?.hasPrefix("Face Refinement API Lab ") == true && $0.isOnScreen
                    }
                    guard windows.count == 1, let window = windows.first else {
                        throw LabError("Could not identify one visible disposable Resolve window")
                    }
                    let filter = SCContentFilter(desktopIndependentWindow: window)
                    let config = SCStreamConfiguration()
                    config.width = Int(filter.contentRect.width * CGFloat(filter.pointPixelScale))
                    config.height = Int(filter.contentRect.height * CGFloat(filter.pointPixelScale))
                    config.showsCursor = false
                    config.ignoreShadowsSingleWindow = true
                    let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
                    captures += 1
                    let path = scratch.appendingPathComponent("capture-\(captures).jpg")
                    guard let destination = CGImageDestinationCreateWithURL(path as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else {
                        throw LabError("Could not save the Resolve window to private scratch space")
                    }
                    CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.95] as CFDictionary)
                    guard CGImageDestinationFinalize(destination) else { throw LabError("Resolve window image write failed") }
                    screenFrame = window.frame
                    pixelSize = CGSize(width: image.width, height: image.height)
                    response["path"] = path.path
                case "click", "hover":
                    guard let frame = screenFrame, let size = pixelSize,
                          let x = request["x"] as? Double, let y = request["y"] as? Double,
                          x > 0, y > 0, x < size.width, y < size.height,
                          NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier else {
                        throw LabError("Bring the disposable Resolve window to the foreground before starting")
                    }
                    let point = CGPoint(x: frame.minX + x * frame.width / size.width,
                                        y: frame.minY + y * frame.height / size.height)
                    var element: AXUIElement?
                    guard AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(point.x),
                                                            Float(point.y), &element) == .success,
                          let element else { throw LabError("Cannot confirm which app owns the input target") }
                    var pid: pid_t = 0
                    guard AXUIElementGetPid(element, &pid) == .success, pid == app.processIdentifier else {
                        throw LabError("Resolve's input target is obstructed by another window")
                    }
                    let types: [CGEventType] = operation == "hover" ? [.mouseMoved] : [.leftMouseDown, .leftMouseUp]
                    for type in types {
                        guard let event = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: point,
                                                  mouseButton: .left) else { throw LabError("Cannot create input event") }
                        event.post(tap: .cghidEventTap)
                    }
                default:
                    throw LabError("Unknown lab request")
                }
            }
        } catch {
            response["error"] = error.localizedDescription
        }
        var encoded = try JSONSerialization.data(withJSONObject: response)
        encoded.append(10)
        try input.fileHandleForWriting.write(contentsOf: encoded)
    }
}
