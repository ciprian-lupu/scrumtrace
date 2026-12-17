import AppKit
import SwiftUI

enum TranscriptionReviewText {
    static func fullText(_ transcript: FullTranscript?) -> String {
        guard let transcript else { return "Result file is unavailable." }
        let timed = transcript.segments.map(\.text)
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let untimed = transcript.untimedText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let parts = [timed, untimed].filter { !$0.isEmpty }
        return parts.isEmpty ? "No recognized speech." : parts.joined(separator: "\n\n")
    }
}

struct TranscriptReview: Sendable {
    enum Source: Hashable, Sendable {
        case primary
        case correction
        case run(Int)
    }

    private let sessionURL: URL
    private let original: Data?
    private let primary: FullTranscript?
    private let correction: FullTranscript?
    let runs: [TranscriptionRun]
    let glossary: String?

    init(sessionURL: URL, glossary: String?) throws {
        self.sessionURL = sessionURL
        self.glossary = glossary
        runs = try TranscriptionRunStore.load(sessionURL: sessionURL)
        original = ExportRel.readContainedData(relative: ScrumTracePath.fullTranscript, sessionURL: sessionURL)
        primary = original.flatMap { try? JSONDecoder().decode(FullTranscript.self, from: $0) }
        if let glossary, let primary {
            correction = try TranscriptGlossary(glossary).preview(primary)
        } else {
            correction = nil
        }
    }

    var sources: [Source] {
        var result: [Source] = []
        if primary != nil { result.append(.primary) }
        if correction != nil { result.append(.correction) }
        return result + runs.indices.map(Source.run)
    }

    func transcript(_ source: Source) -> FullTranscript? {
        switch source {
        case .primary: return primary
        case .correction: return correction
        case .run(let index):
            guard runs.indices.contains(index) else { return nil }
            return TranscriptionRunStore.loadTranscript(id: runs[index].id, sessionURL: sessionURL)
        }
    }

    /// Keep a private derivative separate from immutable engine results. The
    /// usual manual selection handles backup, consent and export invalidation.
    func prepareCorrection() throws -> String? {
        guard let correction, correction.hasTimedSegments else { return nil }
        guard let original, original == ExportRel.readContainedData(
            relative: ScrumTracePath.fullTranscript, sessionURL: sessionURL
        ) else {
            throw SettingsValidationError("The primary transcript changed. Refresh before applying corrections.")
        }
        let id = "glossary-" + UUID().uuidString
        try TranscriptionRunStore.saveTranscript(correction, id: id, sessionURL: sessionURL)
        return id
    }
}

/// Archive-only inspection with one player and one timeline shared by both results.
struct TranscriptionReviewView: View {
    private typealias Source = TranscriptReview.Source
    @ObservedObject var controller: SessionController
    let sessionID: String
    @Environment(\.dismiss) private var dismiss
    @State private var review: TranscriptReview?
    @State private var left: Source = .primary
    @State private var right: Source = .primary
    @State private var comparison: TranscriptComparison?
    @State private var canPromote = false
    @State private var availability: [Source: String] = [:]
    @State private var message = ""
    @State private var revision = UUID()
    @StateObject private var preview = SpeakerPreviewModel()

    private var sessionURL: URL { controller.vault.sessionURL(id: sessionID) }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Review transcription results").font(.title2)
                Spacer()
                Button("Refresh") { message = ""; revision = UUID() }
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            if let review, !review.sources.isEmpty {
                if let player = preview.player {
                    SpeakerVideoPlayer(player: player).frame(minHeight: 100, idealHeight: 180, maxHeight: 230)
                }
                HStack {
                    Text(preview.message)
                    Spacer()
                    if left != right { Text("Highlighted words differ between results.") }
                }.font(.caption).foregroundStyle(.secondary)
                .task(id: [left, right]) { await compare() }
                HStack(alignment: .top) {
                    if review.sources.count > 1 { picker("Left", selection: $left, review: review) }
                    picker(review.sources.count > 1 ? "Right" : "Result", selection: $right, review: review)
                }
                if let comparison {
                    passages(comparison)
                } else {
                    ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                HStack {
                    Button(right == .correction ? "Apply glossary corrections" : (review.sources.count > 1 ? "Use right transcript" : "Use selected transcript")) {
                        promote(review)
                    }
                    .disabled(!canPromote || !controller.canChangeCaptureSettings)
                    Text(right == .primary
                         ? (review.glossary == nil ? "Add spelling rules in the saved project context, then refresh to preview corrections." : "Choose the glossary preview on the right if corrections are available.")
                         : "Selecting a timed result replaces the primary transcript. The original stays in the archive. Run Retry Analysis to rebuild outputs.")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            } else if review != nil {
                ContentUnavailableView("No saved transcripts", systemImage: "waveform")
            }
            if !message.isEmpty { Text(message).font(.callout).textSelection(.enabled) }
        }
        .padding(20).frame(minWidth: 700, idealWidth: 860, minHeight: 540)
        .task(id: revision) { await reload() }
        .task { await preview.load(sessionURL: sessionURL) }
        .onDisappear { preview.stop() }
    }

    private func picker(_ title: String, selection: Binding<Source>, review: TranscriptReview) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Picker(title, selection: selection) {
                ForEach(review.sources, id: \.self) { source in
                    switch source {
                    case .primary: Text("Current transcript").tag(source)
                    case .correction: Text("Project glossary preview").tag(source)
                    case .run(let index):
                        let run = review.runs[index]
                        Text("\(run.configuration.name) · \(run.status.rawValue) · #\(index + 1)").tag(source)
                    }
                }
            }
            if let detail = availability[selection.wrappedValue] {
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
            if case .run(let index) = selection.wrappedValue, review.runs.indices.contains(index) {
                let run = review.runs[index]
                let inputs = run.inputs.map { "\($0.source) · \($0.transform) · \($0.bytes) bytes" }.joined(separator: ", ")
                Text("\(run.configuration.requestedModel) → \(run.resolvedModel ?? "not reported") · \(run.processingSeconds ?? 0, specifier: "%.1f")s")
                    .font(.caption).textSelection(.enabled)
                if !inputs.isEmpty { Text(inputs).font(.caption).lineLimit(2).help(inputs).textSelection(.enabled) }
                if let diagnostic = run.diagnostic { Text(diagnostic).font(.caption).lineLimit(2).help(diagnostic).textSelection(.enabled) }
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private func passages(_ comparison: TranscriptComparison) -> some View {
        let active = preview.player == nil ? nil : comparison.activeRow(at: preview.time)
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 4) {
                    if comparison.rows.isEmpty { Text("No recognized speech or result file unavailable.") }
                    ForEach(comparison.rows) { row in
                        HStack(alignment: .top, spacing: 10) {
                            Group {
                                if let start = row.start {
                                    Button(SessionController.clock(start.rounded(.down))) { preview.seek(to: start) }
                                        .buttonStyle(.link).disabled(preview.player == nil)
                                } else {
                                    Text("Untimed").foregroundStyle(.secondary)
                                }
                            }.monospacedDigit().frame(width: 64)
                            if left != right {
                                passage(row.left)
                                Divider()
                            }
                            passage(row.right)
                        }
                        .padding(6)
                        .background(Color.accentColor.opacity(row.id == active ? 0.14 : 0), in: RoundedRectangle(cornerRadius: 6))
                        .id(row.id)
                    }
                }
            }
            .onChange(of: active, initial: true) { _, id in
                if let id { proxy.scrollTo(id, anchor: .center) }
            }
        }.frame(minHeight: 132)
    }

    private func passage(_ words: [TranscriptComparison.Token]) -> some View {
        var text = AttributedString(words.isEmpty ? "—" : "")
        for token in words {
            var word = AttributedString(token.word)
            if token.changed { word.backgroundColor = Color.orange.opacity(0.32); word.inlinePresentationIntent = .stronglyEmphasized }
            if !text.characters.isEmpty { text += AttributedString(" ") }
            text += word
        }
        return Text(text).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
    }

    private func reload() async {
        let vault = controller.vault, library = controller.settings.contextLibrary, id = sessionID
        review = nil
        canPromote = false
        comparison = nil
        availability = [:]
        do {
            let loaded = try await Task.detached(priority: .userInitiated) {
                let product = try vault.loadManifest(id: id).productContext
                return try TranscriptReview(sessionURL: vault.sessionURL(id: id), glossary: library.glossary(for: product))
            }.value
            guard !Task.isCancelled else { return }
            review = loaded
            left = loaded.sources.first ?? .primary
            right = loaded.sources.dropFirst().first ?? left
        } catch { message = error.localizedDescription }
    }

    private func compare() async {
        guard let review else { return }
        comparison = nil
        canPromote = false
        let lhs = left, rhs = right, generation = revision
        let (rows, timed, status) = await Task.detached(priority: .userInitiated) {
            let a = review.transcript(lhs)
            let b = lhs == rhs ? a : review.transcript(rhs)
            func detail(_ result: FullTranscript?) -> String {
                guard let result else { return "Result file unavailable" }
                guard result.hasUsableText else { return "No recognized speech" }
                return result.hasTimedSegments ? "Timed transcript" : "No timestamps · review only"
            }
            var status = [lhs: detail(a)]
            status[rhs] = detail(b)
            return (TranscriptComparison(left: a, right: b), b?.hasTimedSegments == true, status)
        }.value
        guard !Task.isCancelled, generation == revision, lhs == left, rhs == right else { return }
        comparison = rows
        availability = status
        canPromote = timed && rhs != .primary
    }

    private func promote(_ review: TranscriptReview) {
        guard controller.canChangeCaptureSettings, canPromote else { return }
        do {
            let runID: String
            switch right {
            case .primary: return
            case .run(let index): runID = review.runs[index].id
            case .correction:
                let product = try controller.vault.loadManifest(id: sessionID).productContext
                guard controller.settings.contextLibrary.glossary(for: product) == review.glossary else {
                    throw SettingsValidationError("The project glossary changed. Refresh to preview it again.")
                }
                guard let id = try review.prepareCorrection() else { return }
                runID = id
            }
            controller.lastError = nil
            controller.selectPrimaryTranscription(sessionId: sessionID, runID: runID)
            message = controller.lastError ?? controller.statusLine
            revision = UUID()
        } catch { message = error.localizedDescription }
    }
}

@MainActor
final class TranscriptionReviewPresenter {
    private var window: NSWindow?

    func show(controller: SessionController, sessionID: String) {
        window?.close()
        let hosting = NSHostingController(rootView: TranscriptionReviewView(controller: controller, sessionID: sessionID))
        hosting.sizingOptions = []
        let created = NSWindow(contentViewController: hosting)
        created.title = "ScrumTrace — Transcription results"
        created.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        created.setContentSize(NSSize(width: 820, height: 690))
        created.contentMinSize = NSSize(width: 700, height: 560)
        created.isReleasedWhenClosed = false
        created.center()
        window = created
        NSApp.activate(ignoringOtherApps: true)
        created.makeKeyAndOrderFront(nil)
    }
}
