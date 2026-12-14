import ApplicationServices
import CoreGraphics
import SwiftUI

enum ClipState: String, Codable {
    case ready, processing, previouslyTracked, tracked, skipped, failed

    var name: String {
        switch self {
        case .ready: "Ready"
        case .processing: "Processing"
        case .previouslyTracked: "Previously tracked"
        case .tracked: "Tracked"
        case .skipped: "Skipped"
        case .failed: "Failed"
        }
    }

    var symbol: String {
        switch self {
        case .ready: "circle"
        case .processing: "arrow.trianglehead.clockwise"
        case .previouslyTracked, .tracked: "checkmark.circle"
        case .skipped: "minus.circle"
        case .failed: "exclamationmark.circle"
        }
    }

    var color: Color {
        switch self {
        case .tracked, .previouslyTracked: .green
        case .processing: .accentColor
        case .failed: .orange
        default: .secondary
        }
    }
}

struct BatchTrack: Codable, Identifiable {
    let id: Int
    let label: String

    var name: String { label.isEmpty ? "V\(id)" : "V\(id) · \(label)" }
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

private func scanBatch(track: Int?) async throws -> BatchSnapshot {
    let root = try engineRoot()
    return try await Task.detached {
        let process = Process()
        let output = Pipe()
        let errors = Pipe()
        process.executableURL = URL(fileURLWithPath:
            "/Applications/DaVinci Resolve/DaVinci Resolve.app/Contents/Applications/ResolvePython")
        process.arguments = [root + "/macos/run-batch.py", "scan"] + (track.map { [String($0)] } ?? [])
        process.standardOutput = output
        process.standardError = errors
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        let diagnostics = errors.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw LabError(String(decoding: diagnostics, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return try JSONDecoder().decode(BatchSnapshot.self, from: data)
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

    private var clips: [BatchClip] { snapshot?.clips ?? [] }
    private var ready: Int { clips.filter { $0.state == .ready }.count }
    private var tracked: Int { clips.filter { $0.state == .tracked || $0.state == .previouslyTracked }.count }
    private var failed: Int { clips.filter { $0.state == .failed }.count }
    private var canRetry: Bool { clips.contains { $0.state == .failed && $0.node != nil } }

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
                .disabled(running || (snapshot?.tracks.isEmpty ?? true))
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
                .disabled(running || scanning)
            if running {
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
                if canRetry {
                    Button("Retry Failed") { begin(retry: true) }
                        .disabled(scanning)
                }
                Spacer()
                Button(message == "Stopped safely" ? "Resume Batch" : "Start Batch Tracking",
                       systemImage: "play.circle") { begin(retry: false) }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(scanning || ready == 0)
            }
        }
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
        guard !running, var plan = snapshot, plan.track == selectedTrack else { return }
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
                    show: append,
                    update: { id, state, detail in
                        guard let index = snapshot?.clips.firstIndex(where: { $0.id == id }) else { return }
                        snapshot?.clips[index].state = state
                        snapshot?.clips[index].detail = detail
                        if state == .processing && trackStarted == nil { trackStarted = Date() }
                        if state == .tracked, let trackStarted {
                            trackSeconds += Date().timeIntervalSince(trackStarted)
                            timedTracks += 1
                        }
                        if state == .tracked || state == .previouslyTracked || state == .skipped || state == .failed {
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
