import XCTest
@testable import ScrumTrace

/// Test setup only: put a fixture manifest straight into a saved state, the way a manifest on disk can be.
/// Production code changes the lifecycle through `SessionLifecycle`'s transitions.
extension SessionManifest {
    var fixtureStatus: PipelineStatus {
        get { pipelineStatus }
        set { self = fixture(status: newValue, stages: completedStages) }
    }

    var fixtureStages: [PipelineStatus] {
        get { completedStages }
        set { self = fixture(status: pipelineStatus, stages: newValue) }
    }

    private func fixture(status: PipelineStatus, stages: [PipelineStatus]) -> SessionManifest {
        do {
            // Exercise the same entry point as an older or interrupted session on disk.
            let data = try JSONEncoder().encode(self)
            var object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            object["pipeline_status"] = status.rawValue
            object["completed_stages"] = stages.map(\.rawValue)
            return try JSONDecoder().decode(SessionManifest.self, from: JSONSerialization.data(withJSONObject: object))
        } catch {
            XCTFail("Could not build a saved session: \(error)")
            return self
        }
    }
}
