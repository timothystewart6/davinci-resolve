import AppKit
import ApplicationServices
import CoreGraphics
import ImageIO
import ScreenCaptureKit
import SwiftUI
import UniformTypeIdentifiers
import Vision

private let resolveID = "com.blackmagic-design.DaVinciResolve"

func engineRoot() throws -> String {
    guard let directory = Bundle.main.resourceURL?.appendingPathComponent("Engine"),
          FileManager.default.fileExists(atPath: directory.path) else {
        throw LabError("The Resolve integration files are unavailable.")
    }
    return directory.path
}

@main
struct FaceRefinementApp: App {
    var body: some Scene {
        WindowGroup("Batch Face Refinement") {
            BatchView()
                .frame(minWidth: 530, minHeight: 510)
        }
        .defaultSize(width: 690, height: 680)
    }
}

func permissionSummary() -> String {
    let accessibility = AXIsProcessTrusted() ? "granted" : "required"
    let recording = CGPreflightScreenCaptureAccess() ? "granted" : "required"
    return "Accessibility \(accessibility) · Screen Recording \(recording)"
}

private func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else {
        return nil
    }
    return value
}

func inspectResolve() async throws -> String {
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

struct LabError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

private struct ResolveFocusLost: Error {}
private struct ResolveWindowUnfocused: LocalizedError {
    let errorDescription: String? = "Resolve has no focused project window"
}

func verifyResolveWindow(project: String) throws {
    guard AXIsProcessTrusted(),
          let app = NSRunningApplication.runningApplications(withBundleIdentifier: resolveID).first else {
        throw LabError("Open Resolve and grant Accessibility before repairing a track")
    }
    let root = AXUIElementCreateApplication(app.processIdentifier)
    AXUIElementSetMessagingTimeout(root, 0.5)
    try verifyResolveWindow(root: root, project: project)
}

private func verifyResolveWindow(root: AXUIElement, project: String) throws {
    guard let focused = attribute(root, kAXFocusedWindowAttribute),
          CFGetTypeID(focused) == AXUIElementGetTypeID() else {
        throw ResolveWindowUnfocused()
    }
    let window = unsafeBitCast(focused, to: AXUIElement.self)
    guard attribute(window, kAXTitleAttribute) as? String == project,
          attribute(window, kAXSubroleAttribute) as? String != kAXDialogSubrole else {
        throw LabError("Resolve changed windows or opened a dialog")
    }
}

@MainActor
func runBatch(snapshot: BatchSnapshot, backtrackGap: FrameGap? = nil, checkpoint: (Bool) async -> Bool,
              show: (String) -> Void, update: (String, ClipState, String, [FrameGap]?) -> Void) async throws {
    guard AXIsProcessTrusted(), CGPreflightScreenCaptureAccess() else {
        throw LabError(permissionSummary())
    }
    let root = try engineRoot()
    guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: resolveID).first else {
        throw LabError("Open the timeline you scanned in Resolve")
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
            guard ContinuousClock.now < deadline else { throw LabError("Could not bring Resolve to the foreground") }
            try await Task.sleep(for: .milliseconds(50))
        }
    }
    let scratch = FileManager.default.temporaryDirectory
        .appendingPathComponent("face-refinement-batch-" + UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false,
                                            attributes: [.posixPermissions: 0o700])
    let process = Process()
    let input = Pipe()
    let output = Pipe()
    process.executableURL = URL(fileURLWithPath:
        "/Applications/DaVinci Resolve/DaVinci Resolve.app/Contents/Applications/ResolvePython")
    let plan = scratch.appendingPathComponent("queue.json")
    try JSONEncoder().encode(snapshot).write(to: plan)
    process.arguments = [root + "/macos/run-batch.py", backtrackGap == nil ? "run" : "backtrack", plan.path, scratch.path]
    if let gap = backtrackGap {
        process.arguments?.append(contentsOf: [String(gap.first), String(gap.last)])
    }
    var env = ProcessInfo.processInfo.environment
    env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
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
    func resolveIsFrontmost() -> Bool {
        NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier
    }
    var screenFrame: CGRect?
    var capturedWindow: CGWindowID?
    var pixelSize: CGSize?
    var captures = 0
    var faceReferences: [VNFeaturePrintObservation] = []
    for try await line in output.fileHandleForReading.bytes.lines {
        var response: [String: Any] = [:]
        do {
            guard let request = try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  let operation = request["operation"] as? String else {
                throw LabError("Invalid request from the batch worker")
            }
            if operation == "log", let message = request["message"] as? String {
                show(message)
            } else if operation == "clip", let id = request["id"] as? String,
                      let raw = request["state"] as? String, let state = ClipState(rawValue: raw),
                      let message = request["message"] as? String {
                let gaps = (request["gaps"] as? [[String: Int]])?.compactMap { range -> FrameGap? in
                    guard let first = range["first"], let last = range["last"], first <= last else { return nil }
                    return FrameGap(first: first, last: last)
                }
                update(id, state, message, gaps)
            } else if operation == "checkpoint" {
                response["stop"] = await checkpoint(request["betweenClips"] as? Bool == true)
            } else if operation == "wait-for-focus" {
                var deadline = ContinuousClock.now + .seconds(10)
                var waitingForForeground = false
                var waitingForWindow = false
                while true {
                    guard !app.isTerminated else { throw LabError("Resolve closed while the batch was paused") }
                    if await checkpoint(false) {
                        response["stop"] = true
                        break
                    }
                    if resolveIsFrontmost() {
                        do {
                            try verifyResolveWindow(root: ax, project: snapshot.project)
                            break
                        } catch is ResolveWindowUnfocused {
                            guard ContinuousClock.now < deadline else { throw ResolveWindowUnfocused() }
                            if !waitingForWindow {
                                show("Waiting for the Resolve project window")
                                waitingForWindow = true
                            }
                        }
                    } else {
                        deadline = ContinuousClock.now + .seconds(10)
                        if !waitingForForeground {
                            show("Paused · Bring Resolve to the foreground to continue")
                            waitingForForeground = true
                        }
                    }
                    try await Task.sleep(for: .milliseconds(250))
                }
            } else {
                let preparingInput = backtrackGap == nil && (operation == "capture" || operation == "click")
                if preparingInput, !resolveIsFrontmost() {
                    throw ResolveFocusLost()
                }
                do {
                    try verifyResolveWindow(root: ax, project: snapshot.project)
                } catch is ResolveWindowUnfocused where preparingInput {
                    throw ResolveFocusLost()
                }
                switch operation {
                case "check":
                    break
                case "verify-face-box":
                    guard let path = request["path"] as? String, let still = request["still"] as? String,
                          let left = request["left"] as? Int, let top = request["top"] as? Int,
                          let right = request["right"] as? Int, let bottom = request["bottom"] as? Int,
                          right > left, bottom > top else {
                        throw LabError("Invalid face box")
                    }
                    let url = URL(fileURLWithPath: path).standardizedFileURL
                    let stillURL = URL(fileURLWithPath: still).standardizedFileURL
                    guard url.deletingLastPathComponent().path == scratch.standardizedFileURL.path,
                          url.lastPathComponent.hasPrefix("capture-"), url.pathExtension == "jpg",
                          stillURL.deletingLastPathComponent().path == scratch.standardizedFileURL.path,
                          stillURL.lastPathComponent.hasPrefix("batch_"), stillURL.pathExtension == "png" else {
                        throw LabError("Invalid images for face confirmation")
                    }
                    let box = CGRect(x: left, y: top, width: right - left, height: bottom - top)
                    let sample = try faceSample(stillURL)
                    if sample.count == 1, sample.feature != nil {
                        response["verified"] = try capturedFaceMatches(url, box: box)
                    } else {
                        response["verified"] = false
                    }
                case "sample-face":
                    guard backtrackGap != nil, let path = request["path"] as? String else {
                        throw LabError("Face lookup is available only during gap recovery")
                    }
                    let url = URL(fileURLWithPath: path).standardizedFileURL
                    guard url.deletingLastPathComponent().path == scratch.standardizedFileURL.path,
                          url.pathExtension == "png" else {
                        throw LabError("Invalid private face sample")
                    }
                    let sample = try faceSample(url)
                    response["faces"] = sample.count
                    if let feature = sample.feature {
                        var distances: [Float] = []
                        for reference in faceReferences {
                            var distance: Float = 0
                            try feature.computeDistance(&distance, to: reference)
                            distances.append(distance)
                        }
                        let similar = distances.allSatisfy { $0 <= 0.16 }
                        if request["reference"] as? Bool == true, similar {
                            faceReferences.append(feature)
                            response["usable"] = true
                        }
                        response["match"] = distances.count == 2 && similar
                    }
                case "capture":
                    let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
                    let windows = content.windows.filter {
                        $0.owningApplication?.processID == app.processIdentifier
                            && $0.title == snapshot.project && $0.isOnScreen
                    }
                    guard windows.count == 1, let window = windows.first else {
                        throw LabError("Could not identify the selected Resolve project window")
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
                    capturedWindow = window.windowID
                    pixelSize = CGSize(width: image.width, height: image.height)
                    response["path"] = path.path
                case "click":
                    guard let frame = screenFrame, let size = pixelSize, let windowID = capturedWindow,
                          let current = (CGWindowListCopyWindowInfo(.optionIncludingWindow, windowID) as? [[String: Any]])?.first,
                          let bounds = current[kCGWindowBounds as String] as? [String: Any],
                          CGRect(dictionaryRepresentation: bounds as CFDictionary) == frame,
                          let x = request["x"] as? Double, let y = request["y"] as? Double,
                          x > 0, y > 0, x < size.width, y < size.height else {
                        throw LabError("Resolve's window geometry changed before input")
                    }
                    let point = CGPoint(x: frame.minX + x * frame.width / size.width,
                                        y: frame.minY + y * frame.height / size.height)
                    var element: AXUIElement?
                    let hit = AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(point.x),
                                                               Float(point.y), &element)
                    guard resolveIsFrontmost() else { throw ResolveFocusLost() }
                    guard hit == .success,
                          let element else { throw LabError("Cannot confirm which app owns the input target") }
                    var pid: pid_t = 0
                    guard AXUIElementGetPid(element, &pid) == .success, pid == app.processIdentifier else {
                        throw LabError("Resolve's input target is obstructed by another window")
                    }
                    guard resolveIsFrontmost() else { throw ResolveFocusLost() }
                    for type: CGEventType in [.leftMouseDown, .leftMouseUp] {
                        guard let event = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: point,
                                                  mouseButton: .left) else { throw LabError("Cannot create input event") }
                        event.post(tap: .cghidEventTap)
                    }
                default:
                    throw LabError("Unknown batch request")
                }
            }
        } catch is ResolveFocusLost {
            if backtrackGap == nil {
                response["focusLost"] = true
            } else {
                response["error"] = "Resolve lost focus before the next tracking input"
            }
        } catch {
            response["error"] = error.localizedDescription
        }
        var encoded = try JSONSerialization.data(withJSONObject: response)
        encoded.append(10)
        try input.fileHandleForWriting.write(contentsOf: encoded)
    }
}

private func capturedFaceMatches(_ url: URL, box: CGRect) throws -> Bool {
    guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
          let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
        throw LabError("Could not read the Resolve window capture")
    }
    let bounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
    guard bounds.contains(box), box.width >= 32, box.height >= 32 else { return false }
    let region = box.insetBy(dx: -box.width * 0.3, dy: -box.height * 0.3).integral.intersection(bounds)
    guard let crop = image.cropping(to: region) else { return false }
    let detection = VNDetectFaceRectanglesRequest()
    try VNImageRequestHandler(cgImage: crop).perform([detection])
    guard let results = detection.results, results.count == 1, let face = results.first,
          face.confidence >= 0.65 else { return false }
    let normalized = face.boundingBox
    let observed = CGRect(x: region.minX + normalized.minX * region.width,
                          y: region.minY + (1 - normalized.maxY) * region.height,
                          width: normalized.width * region.width, height: normalized.height * region.height)
    let overlap = box.intersection(observed)
    return box.contains(CGPoint(x: observed.midX, y: observed.midY))
        && overlap.width * overlap.height >= 0.55 * min(box.width * box.height, observed.width * observed.height)
}

private func faceSample(_ url: URL) throws -> (count: Int, feature: VNFeaturePrintObservation?) {
    guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
          let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
        throw LabError("Could not read the rendered Color frame")
    }
    let request = VNDetectFaceRectanglesRequest()
    try VNImageRequestHandler(cgImage: image).perform([request])
    let faces = request.results ?? []
    guard faces.count == 1, let face = faces.first, face.confidence >= 0.65 else {
        return (faces.count, nil)
    }
    let box = face.boundingBox
    let width = CGFloat(image.width)
    let height = CGFloat(image.height)
    let crop = CGRect(x: box.minX * width, y: (1 - box.maxY) * height,
                      width: box.width * width, height: box.height * height).integral
    guard crop.width >= 64, crop.height >= 64,
          CGRect(x: 0, y: 0, width: width, height: height).contains(crop),
          let faceImage = image.cropping(to: crop) else { return (faces.count, nil) }
    let fingerprint = VNGenerateImageFeaturePrintRequest()
    fingerprint.revision = VNGenerateImageFeaturePrintRequestRevision2
    try VNImageRequestHandler(cgImage: faceImage).perform([fingerprint])
    return (faces.count, fingerprint.results?.first)
}
