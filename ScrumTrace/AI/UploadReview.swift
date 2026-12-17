import Foundation

/// A review contains only the prepared comparison input. No file paths, provider keys or raw media.
struct UploadReview: Sendable {
    typealias Prompt = @MainActor @Sendable (UploadReview) -> UploadConsent

    struct Entry: Identifiable, Sendable {
        let id: String
        let start: TimeInterval
        let end: TimeInterval
        let destinations: [UploadDestination]
        let input: ComparisonInput
        let digest: String

        init(slice: SliceRecord, destinations: [UploadDestination], input: ComparisonInput) throws {
            id = slice.sliceId
            start = slice.startMedia
            end = slice.endMedia
            self.destinations = destinations
            self.input = input
            digest = try input.fingerprint()
        }
    }

    let destinations: [UploadDestination]
    let entries: [Entry]

    func requiresDecision(_ previous: UploadConsent) -> Bool {
        guard !entries.isEmpty else { return false }
        if previous.needsReprompt(destinations: destinations) { return true }
        return previous.approved && entries.contains { previous.reviewedInputs?[$0.id] != $0.digest }
    }

    func decision(approved: Bool) -> UploadConsent {
        var consent = UploadConsent(
            approved: approved, approvedAt: Date(), provider: destinations.first?.provider ?? "",
            endpoint: destinations.first?.endpoint ?? "", model: destinations.first?.model ?? "",
            includesClipAudio: false, includesClipVideo: false, includesStills: approved, destinations: destinations
        )
        if approved {
            consent.reviewedInputs = Dictionary(entries.map { ($0.id, $0.digest) }, uniquingKeysWith: { first, _ in first })
        }
        return consent
    }

    func apply(_ answer: UploadConsent, to manifest: inout SessionManifest) throws {
        let previous = manifest.uploadConsent
        guard !answer.approved || (!entries.isEmpty && !answer.needsReprompt(destinations: destinations)) else {
            throw ComparisonInputError.changed
        }
        manifest.uploadConsent = decision(approved: answer.approved)
        guard answer.approved, !previous.destinations.isEmpty || !previous.provider.isEmpty,
              previous.needsReprompt(destinations: destinations) else { return }
        manifest.invalidate(from: .evaluating)
        let unchanged = Set(destinations.filter { previous.destinations.contains($0) }.map(\.serviceId))
        manifest.tasks.removeAll { !unchanged.contains($0.serviceId ?? "") }
        for index in manifest.slices.indices {
            manifest.slices[index].analysisStatus = .pending
            manifest.slices[index].serviceEvaluations.removeAll { !unchanged.contains($0.serviceId) }
        }
    }
}
