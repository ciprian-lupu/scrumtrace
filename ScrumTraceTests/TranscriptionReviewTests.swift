import XCTest
@testable import ScrumTrace

final class TranscriptionReviewTests: XCTestCase {
    @MainActor
    func testGlossaryFollowsRecordingContextAcrossRelaunchAndStaysOutOfSnapshots() throws {
        let suite = "ScrumTrace.Glossary.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: defaults, keyStore: .empty)
        let project = SavedProductContext(name: "Demo", glossary: "Stefan = Ștefan")
        let unrelated = SavedProductContext(name: "Client", glossary: "Stefan = STEFAN")
        try settings.saveProductContext(project, isNew: true)
        try settings.saveProductContext(unrelated, isNew: true)
        let snapshot = try settings.selectProductContext(id: project.id)
        try settings.selectProductContext(id: unrelated.id)
        let library = AppSettings(defaults: defaults, keyStore: .empty).contextLibrary
        XCTAssertEqual(library.glossary(for: snapshot), "Stefan = Ștefan")
        XCTAssertNil(library.glossary(for: .empty))
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(snapshot), as: UTF8.self).contains("Stefan"))
    }

    @MainActor
    func testAmbiguousGlossaryEditDoesNotOverwriteSavedProject() throws {
        let suite = "ScrumTrace.Glossary.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: defaults, keyStore: .empty)
        var profile = SavedProductContext(name: "App", glossary: "Stefan = Ștefan")
        try settings.saveProductContext(profile, isNew: true)
        profile.glossary = "Ana = Anna\nANA = Ana Maria"
        XCTAssertThrowsError(try settings.saveProductContext(profile, isNew: false))
        XCTAssertEqual(settings.contextLibrary.glossary(for: profile.snapshot), "Stefan = Ștefan")
    }

    func testGlossaryCorrectsOnlyWholeTermsOnceWhilePreservingSpeakersAndSegmentTimes() throws {
        let terms = try TranscriptGlossary("scrum = ședință\nscrum trace = ScrumTrace\nȘtefan = Ion\nStefan = Ștefan\nc++ = C++")
        let segment = TranscriptSegment(start: 4.5, end: 9, text: "STEFAN și scrum trace, scrumuri c++.",
                                        speaker: "speaker01", words: [.init(start: 4.5, end: 5, text: "STEFAN")], source: "room")
        let input = FullTranscript(sessionId: "test", language: "ro", segments: [segment])
        let preview = try XCTUnwrap(terms.preview(input))
        var expected = segment
        expected.text = "Ștefan și ScrumTrace, scrumuri C++."
        expected.words = [] // Original word times cannot refer to new spellings.
        XCTAssertEqual(preview.segments, [expected])
        XCTAssertEqual(input.segments, [segment])
    }

    func testSplitPassagesAlignByMediaTimeAndHighlightOnlyChanges() throws {
        func segment(_ start: Double, _ end: Double, _ text: String) -> TranscriptSegment {
            .init(start: start, end: end, text: text, speaker: nil, words: [])
        }
        let primary = FullTranscript(sessionId: "test", language: "ro", segments: [
            segment(5, 9, "Luni facem testul"), segment(12, 14, "Final")
        ])
        let result = FullTranscript(sessionId: "test", language: "ro", segments: [
            segment(4.9, 6, "Marți"), segment(6, 9, "facem testul"), segment(10, 11, "OK")
        ], untimedText: "fără timp")
        let comparison = TranscriptComparison(left: primary, right: result)
        XCTAssertEqual(comparison.rows.map(\.start), [4.9, 10, 12, nil])
        let first = try XCTUnwrap(comparison.rows.first)
        XCTAssertEqual(first.left.map(\.word), ["Luni", "facem", "testul"])
        XCTAssertEqual(first.right.map(\.word), ["Marți", "facem", "testul"])
        XCTAssertEqual(first.left.map(\.changed), [true, false, false])
        XCTAssertEqual(first.right.map(\.changed), [true, false, false])
        XCTAssertEqual(comparison.activeRow(at: 6.5), 0)
        XCTAssertNil(comparison.activeRow(at: 9))
        XCTAssertEqual(comparison.activeRow(at: 10.1), 1)
        XCTAssertEqual(comparison.rows.last?.right.map(\.word), ["fără", "timp"])
    }

    func testGlossaryReviewPreparesPrivateResultAndManualPromotionBacksUpOriginal() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("glossary-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let vault = SessionVault(rootURL: root)
        let id = try vault.createSession(product: .empty).manifest.sessionId
        let session = vault.sessionURL(id: id)
        try SpeakerTimeline.save(.init(sessionId: id, language: "ro", segments: [
            .init(start: 2, end: 4, text: "Stefan", speaker: nil, words: [])
        ]), sessionURL: session)
        let bytes = try XCTUnwrap(ExportRel.readContainedData(relative: ScrumTracePath.fullTranscript, sessionURL: session))
        let review = try TranscriptReview(sessionURL: session, glossary: "Stefan = Ștefan")
        let correctionID = try XCTUnwrap(try review.prepareCorrection())
        XCTAssertEqual(TranscriptionRunStore.loadTranscript(id: correctionID, sessionURL: session)?.segments.first?.text, "Ștefan")
        XCTAssertEqual(ExportRel.readContainedData(relative: ScrumTracePath.fullTranscript, sessionURL: session), bytes)
        _ = try SessionProcessor(vault: vault, transcriber: WhisperTranscriber()).selectPrimaryTranscription(sessionId: id, runID: correctionID)
        XCTAssertEqual(SpeakerTimeline.load(sessionURL: session)?.segments.first?.text, "Ștefan")
        let backups = try FileManager.default.contentsOfDirectory(at: session.appendingPathComponent(TranscriptionRunStore.priorPrimaryDirectory), includingPropertiesForKeys: nil)
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(backups.first)), bytes)
        XCTAssertThrowsError(try review.prepareCorrection(), "Another edit invalidates this preview")
    }

    func testEditorClearsOnlyTheDuplicateProjectsGlossary() {
        let project = SavedProductContext(name: "App", glossary: "Stefan = Ștefan")
        var copy = ProductContextNaming.duplicate(of: project, existing: [project])
        XCTAssertEqual(copy.glossaryText, "Stefan = Ștefan")
        copy.glossaryText = ""
        XCTAssertNil(copy.glossary)
        XCTAssertEqual(project.glossaryText, "Stefan = Ștefan")
    }
}
