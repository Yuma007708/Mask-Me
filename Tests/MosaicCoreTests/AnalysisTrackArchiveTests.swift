import XCTest
@testable import MosaicCore

final class AnalysisTrackArchiveTests: XCTestCase {
    func test_archive_roundTripsFacesMeshesAndSupplements() throws {
        var track = AnalysisTrack()
        let face = FaceLandmarkSet(points: [FaceLandmark(x: 0.1, y: 0.2, z: -0.3),
                                            FaceLandmark(x: 0.4, y: 0.5, z: 0.6)], confidence: 0.75)
        let mesh = ProfileMeshFrame(frontalUV: [SIMD2(0.1, 0.2)], posedUV: [SIMD2(0.3, 0.4)], triangles: [0, 0, 0])
        track.insert(AnalysisFrame(faces: [face], meshes: [mesh]), at: 1.0)
        track.insert(AnalysisFrame(faces: []), at: 1.133)
        track.supplements.insert([CGRect(x: 0.1, y: 0.2, width: 0.05, height: 0.06)], at: 1.0)

        let restored = try XCTUnwrap(AnalysisTrack(archive: try XCTUnwrap(track.archived())))

        XCTAssertEqual(restored.count, 2)
        XCTAssertEqual(restored.frame(at: 1.0)?.faces, [face])
        XCTAssertEqual(restored.frame(at: 1.0)?.meshes.first?.posedUV, [SIMD2(0.3, 0.4)])
        XCTAssertEqual(restored.frame(at: 1.0)?.meshes.first?.triangles, [0, 0, 0])
        XCTAssertEqual(restored.frame(at: 1.133)?.faces, [])
        XCTAssertEqual(restored.supplements.boxes(at: 1.0), track.supplements.boxes(at: 1.0))
    }

    func test_first_returnsEarliestFrame() {
        var track = AnalysisTrack()
        XCTAssertNil(track.first)
        track.insert(AnalysisFrame(faces: []), at: 2)
        track.insert(AnalysisFrame(faces: [FaceLandmarkSet(points: [FaceLandmark(x: 0, y: 0, z: 0)], confidence: 1)]), at: 1)
        XCTAssertEqual(track.first?.time, 1)
        XCTAssertEqual(track.first?.frame.faces.count, 1)
    }

    func test_archive_rejectsBrokenData() {
        XCTAssertNil(AnalysisTrack(archive: Data([1, 2, 3])))
    }
}
