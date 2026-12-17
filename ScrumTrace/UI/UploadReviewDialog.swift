import AppKit
import SwiftUI

@MainActor
enum UploadReviewDialog {
    static func requestUploadConsent(_ review: UploadReview) -> UploadConsent {
        guard !review.entries.isEmpty else { return .denied }
        NSApp.activate(ignoringOtherApps: true)
        let alert = makeAlert(review)
        return answer(to: review, response: alert.runModal())
    }

    static func makeAlert(_ review: UploadReview) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = "Send evidence to selected AI services?"
        alert.informativeText = "Review the exact text and JPEGs below. No audio or video is sent for analysis. The archive stays on this Mac."
        let height = min(420, max(180, (NSScreen.main?.visibleFrame.height ?? 720) - 320))
        let preview = NSHostingView(rootView: UploadReviewView(review: review))
        preview.sizingOptions = []
        preview.frame = NSRect(x: 0, y: 0, width: 556, height: height)
        alert.accessoryView = preview
        alert.addButton(withTitle: "Local export only")
        alert.addButton(withTitle: "Approve upload")
        return alert
    }

    static func answer(to review: UploadReview, response: NSApplication.ModalResponse) -> UploadConsent {
        let approved = response == .alertSecondButtonReturn
        AgentLog.event("consent_result", [
            "approved": approved ? "1" : "0", "destinations": String(review.destinations.count), "clip": "0"
        ])
        return review.decision(approved: approved)
    }
}

struct UploadReviewView: View {
    let review: UploadReview
    private enum Section { case text, images, system }
    @State private var selected = 0
    @State private var section: Section = .text

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Picker("Evidence", selection: $selected) {
                ForEach(review.entries.indices, id: \.self) { i in
                    let entry = review.entries[i]
                    Text("\(i + 1) of \(review.entries.count) · \(time(entry.start))–\(time(entry.end))")
                        .tag(i)
                }
            }
            if review.entries.indices.contains(selected) {
                let item = review.entries[selected]
                Picker("Content", selection: $section) {
                    Text("Evidence and context").tag(Section.text)
                    Text("Images (\(item.input.images.count))").tag(Section.images)
                    Text("System instructions").tag(Section.system)
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        ForEach(item.destinations) { destination in
                            VStack(alignment: .leading, spacing: 3) {
                                Text(verbatim: destination.serviceName).bold()
                                Text(verbatim: [destination.provider, destination.model, destination.endpoint]
                                    .filter { !$0.isEmpty }.joined(separator: " · "))
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        Divider()
                        switch section {
                        case .text:
                            Text(verbatim: item.input.userPrompt).font(.body.monospaced())
                        case .images:
                            if item.input.images.isEmpty {
                                Text("No images in this request.").foregroundStyle(.secondary)
                            }
                            ForEach(item.input.images.indices, id: \.self) { index in
                                Text("JPEG \(index + 1) of \(item.input.images.count)").font(.caption)
                                if let bytes = Data(base64Encoded: item.input.images[index].base64),
                                   let image = NSImage(data: bytes) {
                                    Image(nsImage: image).resizable().scaledToFit()
                                        .accessibilityLabel("JPEG \(index + 1) of \(item.input.images.count)")
                                }
                            }
                        case .system:
                            Text(verbatim: item.input.systemPrompt).font(.body.monospaced())
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled).padding(10)
                }
                .id(item.id).id(section)
                .background(.background, in: RoundedRectangle(cornerRadius: 8))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func time(_ seconds: TimeInterval) -> String {
        guard seconds.isFinite, seconds >= 0, seconds < Double(Int.max) else { return "—" }
        return String(format: "%02ld:%02ld", Int(seconds) / 60, Int(seconds) % 60)
    }
}
