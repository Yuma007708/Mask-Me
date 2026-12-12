import CoreGraphics
import XCTest
@testable import MosaicCore

final class AnalysisTrackTests: XCTestCase {
    private func face(x: Float) -> FaceLandmarkSet {
        FaceLandmarkSet(points: [FaceLandmark(x: x, y: 0.2, z: 0), FaceLandmark(x: x + 0.1, y: 0.3, z: 0)],
                        confidence: 1)
    }

    func test_frame_returnsNearestWithinTolerance() {
        var track = AnalysisTrack()
        track.insert(AnalysisFrame(faces: [face(x: 0.1)]), at: 1.000)
        track.insert(AnalysisFrame(faces: [face(x: 0.5)]), at: 1.033)
        XCTAssertEqual(track.frame(at: 1.030)?.faces, [face(x: 0.5)])
        XCTAssertEqual(track.frame(at: 1.010)?.faces, [face(x: 0.1)])
        XCTAssertNil(track.frame(at: 1.2), "解析していない時刻は使わない")
    }

    func test_insert_keepsOrderForOutOfOrderTimes() {
        var track = AnalysisTrack()
        track.insert(AnalysisFrame(faces: [face(x: 0.5)]), at: 2)
        track.insert(AnalysisFrame(faces: [face(x: 0.1)]), at: 1)
        XCTAssertEqual(track.frame(at: 1)?.faces, [face(x: 0.1)])
        XCTAssertEqual(track.frame(at: 2)?.faces, [face(x: 0.5)])
    }

    func test_faces_fallsBackWhenAnalysisFoundNothing() {
        // 解析で 0 顔でも、今あるキャッシュの覆いは消さない。
        let cached = [face(x: 0.3)]
        XCTAssertEqual(AnalysisTrack.faces(analyzed: [], cached: cached), cached)
    }

    func test_faces_replacesLaggingCacheButKeepsOtherFaces() {
        let analyzed = [face(x: 0.30)]
        let cached = [face(x: 0.33), face(x: 0.8)]
        XCTAssertEqual(AnalysisTrack.faces(analyzed: analyzed, cached: cached), [face(x: 0.30), face(x: 0.8)])
    }
}
