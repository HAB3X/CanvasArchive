import Testing
import Foundation
@testable import CanvasArchiveCore

@Suite("updated_at decoding")
struct UpdatedAtDecodingTests {

    @Test("Assignments decode updated_at")
    func assignmentUpdatedAt() throws {
        let json = #"{"id": 7, "name": "A1", "updated_at": "2026-08-01T02:03:04Z"}"#
        let dto = try CanvasJSON.decoder().decode(CanvasAssignmentDTO.self, from: Data(json.utf8))
        #expect(dto.updatedAt == ISO8601DateFormatter().date(from: "2026-08-01T02:03:04Z"))
    }

    @Test("Discussion topics tolerate a missing updated_at")
    func topicWithoutUpdatedAt() throws {
        let json = #"{"id": 9, "title": "Week 1"}"#
        let dto = try CanvasJSON.decoder().decode(CanvasDiscussionTopicDTO.self, from: Data(json.utf8))
        #expect(dto.updatedAt == nil)
    }

    @Test("Discussion topics decode updated_at when present")
    func topicWithUpdatedAt() throws {
        let json = #"{"id": 9, "updated_at": "2026-08-01T02:03:04Z"}"#
        let dto = try CanvasJSON.decoder().decode(CanvasDiscussionTopicDTO.self, from: Data(json.utf8))
        #expect(dto.updatedAt != nil)
    }
}
