import AppKit
import ApplicationServices
import CoreGraphics
import SwiftUI

enum ClipState: String, Codable {
    case ready, processing, previouslyTracked, tracked, trackedWithGaps, needsRepair, skipped, failed

    var name: String {
        switch self {
        case .ready: "Ready"
        case .processing: "Processing"
        case .previouslyTracked: "Previously tracked"
        case .tracked: "Tracked"
        case .trackedWithGaps: "Tracked with accepted gaps"
        case .needsRepair: "Needs repair"
        case .skipped: "Skipped"
        case .failed: "Failed"
        }
    }

    var symbol: String {
        switch self {
        case .ready: "circle"
        case .processing: "arrow.trianglehead.clockwise"
        case .previouslyTracked, .tracked, .trackedWithGaps: "checkmark.circle"
        case .skipped: "minus.circle"
        case .needsRepair, .failed: "exclamationmark.circle"
        }
    }

    var color: Color {
        switch self {
        case .tracked, .previouslyTracked, .trackedWithGaps: .green
        case .processing: .accentColor
        case .needsRepair, .failed: .orange
        default: .secondary
        }
    }
}

struct BatchTrack: Codable, Identifiable {
    let id: Int
    let label: String

    var name: String { label.isEmpty ? "V\(id)" : "V\(id) · \(label)" }
}

struct FrameGap: Codable, Equatable, Sendable {
    let first: Int
    let last: Int
}

struct BatchClip: Codable, Identifiable {
    let id: String
    let name: String
    let timecode: String
    let label: String
    let start: Double
    let end: Double
    let node: Int?
    let sourceFirst: Int?
    let sourceLast: Int?
    var state: ClipState
    var detail: String
    var gaps: [FrameGap]?
}

struct BatchSnapshot: Codable {
    let projectID: String
    let timelineID: String
    let project: String
    let timeline: String
    let track: Int?
    let tracks: [BatchTrack]
    var clips: [BatchClip]
}

private struct RepairResult: Decodable, Sendable {
    let gaps: [FrameGap]?
    let accepted: [FrameGap]?
    let detail: String?
    let sourceFrame: Int?
    let timecode: String?
}

enum RepairAction {
    case open, seek(Int), step(Int), verify, accept(FrameGap)

    var arguments: [String] {
        switch self {
        case .open: ["open"]
        case .seek(let source): ["seek", String(source)]
        case .step(let offset): ["step", String(offset)]
        case .verify: ["verify"]
        case .accept(let gap): ["accept", String(gap.first), String(gap.last)]
        }
    }
}

private func runWorker(arguments: [String]) throws -> Data {
    let root = try engineRoot()
    let process = Process()
    let output = Pipe()
    let errors = Pipe()
    process.executableURL = URL(fileURLWithPath:
        "/Applications/DaVinci Resolve/DaVinci Resolve.app/Contents/Applications/ResolvePython")
    process.arguments = [root + "/macos/run-batch.py"] + arguments
    process.standardOutput = output
    process.standardError = errors
    try process.run()
    let data = output.fileHandleForReading.readDataToEndOfFile()
    let diagnostics = errors.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else {
        throw LabError(String(decoding: diagnostics, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
    }
    return data
}

private func scanBatch(track: Int?) async throws -> BatchSnapshot {
    try await Task.detached {
        let data = try runWorker(arguments: ["scan"] + (track.map { [String($0)] } ?? []))
        return try JSONDecoder().decode(BatchSnapshot.self, from: data)
    }.value
}

private func runRepair(snapshot: BatchSnapshot, action: RepairAction) async throws -> RepairResult {
    try await Task.detached {
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("face-refinement-repair-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: scratch) }
        let plan = scratch.appendingPathComponent("clip.json")
        try JSONEncoder().encode(snapshot).write(to: plan)
        let data = try runWorker(arguments: ["repair", plan.path, scratch.path] + action.arguments)
        return try JSONDecoder().decode(RepairResult.self, from: data)
    }.value
}

struct BatchView: View {
    @AppStorage("preferredTrack") private var preferredTrack = 1
    @State private var selectedTrack = 0
    @State private var snapshot: BatchSnapshot?
    @State private var scanning = false
    @State private var message = "Open a timeline in DaVinci Resolve."
    @State private var running = false
    @State private var paused = false
    @State private var stopRequested = false
    @State private var advanced = false
    @State private var permissions = permissionSummary()
    @State private var history: [String] = []
    @State private var start: Date?
    @State private var total = 0
    @State private var processed = 0
    @State private var trackStarted: Date?
    @State private var timedTracks = 0
    @State private var trackSeconds: TimeInterval = 0
    @State private var scanToken = UUID()
    @State private var gapIndex = 0
    @State private var repairing = false
    @State private var repairID: String?
    @State private var showBatchReport = false

    private var clips: [BatchClip] { snapshot?.clips ?? [] }
    private var ready: Int { clips.filter { $0.state == .ready }.count }
    private var tracked: Int {
        clips.filter { $0.state == .tracked || $0.state == .previouslyTracked || $0.state == .trackedWithGaps }.count
    }
    private var failed: Int { clips.filter { $0.state == .failed }.count }
    private var canRetry: Bool { clips.contains { $0.state == .failed && $0.node != nil } }
    private var reviewClips: [BatchClip] {
        clips.filter { $0.state == .needsRepair || $0.state == .failed || $0.state == .skipped }
    }
    private var repairClip: BatchClip? {
        let repairs = reviewClips.filter { $0.state == .needsRepair }
        return repairs.first { $0.id == repairID } ?? repairs.first
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            header
            controls
            HStack(spacing: 8) {
                metric("Clips", clips.count)
                metric("Ready", ready)
                metric("Tracked", tracked, color: .green)
                metric("Skipped", clips.filter { $0.state == .skipped }.count)
                metric("Failed", failed, color: failed > 0 ? .orange : .primary)
            }
            worklist
            if !running, let clip = repairClip { repairPanel(clip) }
            advancedOptions
            progress
            actions
        }
        .padding(20)
        .task {
            if snapshot == nil { await loadTracks() }
        }
        .onChange(of: selectedTrack) { _, value in
            if value > 0 {
                preferredTrack = value
                Task { await scan(value) }
            }
        }
        .onChange(of: repairClip?.id) { _, _ in gapIndex = 0 }
        .sheet(isPresented: $showBatchReport) { batchReport }
    }

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: "faceid").font(.system(size: 25, weight: .medium)).foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text("Batch Face Refinement").font(.title2.bold())
                Text(snapshot?.timeline ?? "DaVinci Resolve Studio").foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer()
        }
        .padding(.bottom, 3)
    }

    private var controls: some View {
        HStack(alignment: .top, spacing: 16) {
            VStack(alignment: .leading, spacing: 5) {
                Text("Video track").font(.subheadline).foregroundStyle(.secondary)
                Picker("Video track", selection: $selectedTrack) {
                    Text("Select a track").tag(0)
                    ForEach(snapshot?.tracks ?? []) { track in
                        Text(track.name).tag(track.id)
                    }
                }
                .labelsHidden()
                .frame(maxWidth: .infinity, alignment: .leading)
                .disabled(running || repairing || (snapshot?.tracks.isEmpty ?? true))
            }
            VStack(alignment: .leading, spacing: 5) {
                Text("Tracking mode").font(.subheadline).foregroundStyle(.secondary)
                Text("Forward and reverse")
                    .padding(.vertical, 4)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private func metric(_ label: String, _ count: Int, color: Color = .primary) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(count.formatted()).font(.title3.weight(.semibold).monospacedDigit()).foregroundStyle(color)
            Text(label).font(.caption).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(9)
        .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 8))
        .accessibilityElement(children: .combine)
    }

    private var worklist: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Worklist").font(.headline)
            ScrollView {
                LazyVStack(spacing: 0) {
                    if clips.isEmpty {
                        Text(scanning ? "Scanning video tracks…" : "No clips to show")
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, minHeight: 88)
                    }
                    ForEach(clips) { clip in
                        HStack(spacing: 10) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(clip.name).lineLimit(1)
                                HStack(spacing: 7) {
                                    Text(clip.timecode).monospacedDigit()
                                    if !clip.label.isEmpty { Text(clip.label).lineLimit(1) }
                                }
                                .font(.caption).foregroundStyle(.secondary)
                                if !clip.detail.isEmpty {
                                    Text(clip.detail).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                                }
                            }
                            Spacer()
                            Label(clip.state.name, systemImage: clip.state.symbol)
                                .font(.caption).foregroundStyle(clip.state.color)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 8)
                        .background(clip.state == .processing ? Color.accentColor.opacity(0.09) : .clear)
                        .accessibilityElement(children: .combine)
                        Divider()
                    }
                }
            }
            .frame(minHeight: 98, maxHeight: .infinity)
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.quaternary))
        }
    }

    private var advancedOptions: some View {
        DisclosureGroup("Advanced options", isExpanded: $advanced) {
            VStack(alignment: .leading, spacing: 7) {
                Text(permissions).foregroundStyle(.secondary)
                HStack {
                    Button("Request Accessibility") {
                        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
                        _ = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
                        permissions = permissionSummary()
                    }
                    Button("Request Screen Recording") {
                        _ = CGRequestScreenCaptureAccess()
                        permissions = permissionSummary()
                    }
                    Button("Check permissions") { permissions = permissionSummary() }
                }
                .disabled(running)
                Button("Inspect Resolve Controls") {
                    Task {
                        do { append(try await inspectResolve()) }
                        catch { append(error.localizedDescription) }
                    }
                }
                .disabled(running)
                if !history.isEmpty {
                    ScrollView {
                        Text(history.joined(separator: "\n"))
                            .font(.caption.monospaced())
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                    }
                    .frame(maxHeight: 82)
                }
            }
            .padding(.top, 6)
        }
        .font(.subheadline)
    }

    private func repairPanel(_ clip: BatchClip) -> some View {
        let gaps = clip.gaps ?? []
        let gap = gaps.indices.contains(gapIndex) ? gaps[gapIndex] : gaps.first
        return VStack(alignment: .leading, spacing: 7) {
            Label("Repair · \(clip.name)", systemImage: "exclamationmark.circle")
                .font(.headline).foregroundStyle(.orange)
            if let node = clip.node {
                Text("Wait for Resolve to stop tracking. Select Color node \(node)\(clip.label.isEmpty ? "" : " · \(clip.label)"), then correct the face and track the missing frames.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let gap {
                HStack {
                    Picker("Missing source frames", selection: $gapIndex) {
                        ForEach(gaps.indices, id: \.self) { i in
                            Text("\(gaps[i].first)–\(gaps[i].last)").tag(i)
                        }
                    }
                    Button("Before Gap") { repair(.seek(gap.first - 1), clip: clip) }
                        .disabled(gap.first <= (clip.sourceFirst ?? gap.first))
                    Button("Go to Gap") { repair(.seek(gap.first), clip: clip) }
                    Button("After Gap") { repair(.seek(gap.last + 1), clip: clip) }
                        .disabled(gap.last >= (clip.sourceLast ?? gap.last))
                }
                HStack {
                    Button("Find Face and Track Backward") { backtrack(gap, clip: clip) }
                        .disabled(gap.first - 9 < (clip.sourceFirst ?? gap.first) || gap.last - gap.first < 3)
                        .help("Find one matching face in this gap and track backward in Resolve. Review the result before resuming.")
                    Button("Mark \(gap.first)–\(gap.last) Intentionally Untracked") { repair(.accept(gap), clip: clip) }
                        .disabled(gap.first == clip.sourceFirst && gap.last == clip.sourceLast)
                        .help("Save this missing range as a timeline marker. Existing landmarks stay in place.")
                }
            } else {
                Text("Coverage is unverified. Check the track on the intended clip in Color.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                Button("Open Clip") { repair(.open, clip: clip) }
                Button("Step Back") { repair(.step(-1), clip: clip) }
                Button("Step Forward") { repair(.step(1), clip: clip) }
                Spacer()
                Button("Skip Clip") {
                    updateRepair(clip.id, state: .skipped, detail: "Skipped by operator; existing data kept")
                    append("Clip skipped. Resume when ready.")
                }
                Button("Verify Repair") { repair(.verify, clip: clip) }
                    .buttonStyle(.borderedProminent)
            }
        }
        .disabled(repairing)
        .padding(10)
        .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 8))
    }

    private func updateRepair(_ id: String, state: ClipState, detail: String, gaps: [FrameGap]? = nil) {
        guard let index = snapshot?.clips.firstIndex(where: { $0.id == id }) else { return }
        snapshot?.clips[index].state = state
        snapshot?.clips[index].detail = detail
        snapshot?.clips[index].gaps = gaps
    }

    private func backtrack(_ gap: FrameGap, clip: BatchClip) {
        guard !running, !repairing, var plan = snapshot else { return }
        plan.clips = [clip]
        repairing = true
        append("Checking tracked reference frames")
        Task {
            defer { repairing = false }
            do {
                try await runBatch(snapshot: plan, backtrackGap: gap, checkpoint: { _ in false },
                                   show: append, update: { id, state, detail, gaps in
                    gapIndex = 0
                    updateRepair(id, state: state, detail: detail, gaps: gaps)
                })
            } catch {
                append(error.localizedDescription)
            }
        }
    }

    private func repair(_ action: RepairAction, clip: BatchClip) {
        guard !running, !repairing, var plan = snapshot else { return }
        plan.clips = [clip]
        repairing = true
        Task {
            defer { repairing = false }
            do {
                try verifyResolveWindow(project: plan.project)
                let result = try await runRepair(snapshot: plan, action: action)
                if let gaps = result.gaps {
                    gapIndex = 0
                    if gaps.isEmpty {
                        let state: ClipState = result.accepted?.isEmpty == false ? .trackedWithGaps : .tracked
                        updateRepair(clip.id, state: state, detail: result.detail ?? "Verified repaired track on all visible frames")
                        append("Repair verified. Resume when ready.")
                    } else {
                        updateRepair(clip.id, state: .needsRepair, detail: result.detail ?? "Tracking still has gaps", gaps: gaps)
                        append("Tracking still has gaps. Review the missing source frames.")
                    }
                } else if let sourceFrame = result.sourceFrame, let timecode = result.timecode {
                    append("Source frame \(sourceFrame) · \(timecode)")
                }
            } catch {
                append(error.localizedDescription)
            }
        }
    }

    private var progress: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text("Overall progress")
                Spacer()
                Text("\(processed) / \(total)").monospacedDigit()
            }
            .font(.caption).foregroundStyle(.secondary)
            ProgressView(value: Double(processed), total: Double(max(total, 1)))
                .accessibilityLabel("Overall progress")
            HStack {
                Text(message).lineLimit(2)
                Spacer()
                if let start, running {
                    TimelineView(.periodic(from: start, by: 1)) { context in
                        let elapsed = max(0, Int(context.date.timeIntervalSince(start)))
                        let eta = timedTracks >= 2
                            ? Int(trackSeconds * Double(total - processed) / Double(timedTracks)) : nil
                        Text(eta.map { "\(elapsed)s elapsed · ~\($0)s left" } ?? "\(elapsed)s elapsed")
                            .monospacedDigit().fixedSize()
                    }
                }
            }
            .font(.caption).foregroundStyle(.secondary)
        }
    }

    private var actions: some View {
        HStack {
            Button("Rescan") { Task { await loadTracks() } }
                .disabled(running || scanning || repairing)
            if running {
                if message == resolveForegroundPause {
                    Button("Continue in Resolve") {
                        Task {
                            do { try await bringResolveForward() }
                            catch { append(error.localizedDescription) }
                        }
                    }
                    .disabled(stopRequested)
                }
                Button(paused ? "Resume" : "Pause After Clip") {
                    paused.toggle()
                    message = paused ? "Pausing at the next safe point…" : "Resuming batch…"
                }
                .disabled(stopRequested)
                Button(stopRequested ? "Stopping…" : "Stop After Clip") {
                    stopRequested = true
                    paused = false
                    message = "Stopping at the next safe point…"
                }
                .disabled(stopRequested)
                .keyboardShortcut(.cancelAction)
            } else {
                if !reviewClips.isEmpty {
                    Button("Report (\(reviewClips.count))") { showBatchReport = true }
                }
                if canRetry {
                    Button("Retry Failed") { begin(retry: true) }
                        .disabled(scanning || repairing)
                }
                Spacer()
                Button(total > 0 && ready > 0 ? "Resume Batch" : "Start Batch Tracking",
                       systemImage: "play.circle") { begin(retry: false) }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(scanning || repairing || ready == 0)
            }
        }
    }

    private var batchReport: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Clips to review").font(.headline)
            List(reviewClips) { clip in
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("\(clip.timecode) · \(clip.name)").font(.subheadline.bold())
                        Text("\(clip.state.name) · \(clip.detail)")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if clip.state == .needsRepair {
                        Button("Repair") {
                            repairID = clip.id
                            showBatchReport = false
                        }
                    }
                }
            }
            HStack {
                Button("Copy Report") {
                    let report = reviewClips.map { "\($0.timecode) \($0.name) · \($0.state.name) · \($0.detail)" }
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(report.joined(separator: "\n"), forType: .string)
                }
                Spacer()
                Button("Done") { showBatchReport = false }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(18)
        .frame(minWidth: 550, minHeight: 320)
    }

    private func append(_ value: String) {
        message = value
        history.append(value)
        if history.count > 100 { history.removeFirst(history.count - 100) }
    }

    private func loadTracks() async {
        guard !running else { return }
        scanning = true
        defer { scanning = false }
        do {
            let list = try await scanBatch(track: nil)
            snapshot = list
            let target = list.tracks.contains { $0.id == preferredTrack } ? preferredTrack : list.tracks.first?.id ?? 0
            if selectedTrack == target, target > 0 {
                await scan(target)
            } else {
                selectedTrack = target
            }
            if target == 0 { message = "This timeline has no video tracks." }
        } catch {
            snapshot = nil
            selectedTrack = 0
            append(error.localizedDescription)
        }
    }

    private func scan(_ track: Int) async {
        guard !running else { return }
        let token = UUID()
        scanToken = token
        scanning = true
        defer { if scanToken == token { scanning = false } }
        do {
            let found = try await scanBatch(track: track)
            guard scanToken == token else { return }
            snapshot = found
            message = ready == 0 ? "No eligible clips on V\(track)." : "\(ready) eligible on V\(track) · existing tracks checked before Detect"
            total = 0
            processed = 0
        } catch {
            guard scanToken == token else { return }
            snapshot?.clips = []
            append(error.localizedDescription)
        }
    }

    private func begin(retry: Bool) {
        guard !running, !repairing, var plan = snapshot, plan.track == selectedTrack else { return }
        let retryIDs = Set(plan.clips.filter { $0.state == .failed && $0.node != nil }.map(\.id))
        if retry {
            for index in plan.clips.indices where plan.clips[index].state == .failed && plan.clips[index].node != nil {
                plan.clips[index].state = .ready
            }
            snapshot = plan
        }
        plan.clips = plan.clips.filter { $0.state == .ready && (!retry || retryIDs.contains($0.id)) }
        guard !plan.clips.isEmpty else { return }
        start = Date()
        total = plan.clips.count
        processed = 0
        trackStarted = nil
        timedTracks = 0
        trackSeconds = 0
        paused = false
        stopRequested = false
        running = true
        append("Starting V\(selectedTrack) · \(plan.timeline)")
        Task {
            defer {
                running = false
                paused = false
                stopRequested = false
            }
            do {
                try await runBatch(
                    snapshot: plan,
                    checkpoint: { betweenClips in
                        if betweenClips && paused && !stopRequested { message = "Paused · Resume to continue" }
                        while betweenClips && paused && !stopRequested { try? await Task.sleep(for: .milliseconds(150)) }
                        return stopRequested
                    },
                    show: { value in
                        if value == "Batch complete", !reviewClips.isEmpty {
                            append("Batch complete · \(reviewClips.count) clips to review")
                        } else {
                            append(value)
                        }
                    },
                    update: { id, state, detail, gaps in
                        guard let index = snapshot?.clips.firstIndex(where: { $0.id == id }) else { return }
                        snapshot?.clips[index].state = state
                        snapshot?.clips[index].detail = detail
                        snapshot?.clips[index].gaps = gaps
                        if state == .processing && trackStarted == nil { trackStarted = Date() }
                        if state == .tracked, let trackStarted {
                            trackSeconds += Date().timeIntervalSince(trackStarted)
                            timedTracks += 1
                        }
                        if state != .ready && state != .processing {
                            processed += 1
                        }
                        if state != .processing { trackStarted = nil }
                        let name = snapshot?.clips[index].name ?? "Clip"
                        append("\(name) · \(detail)")
                    }
                )
            } catch {
                append(error.localizedDescription)
            }
        }
    }
}
