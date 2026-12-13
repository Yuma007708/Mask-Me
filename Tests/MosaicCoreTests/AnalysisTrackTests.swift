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
        track.insert(AnalysisFrame(faces: [face(x: 0.5)]), at: 1.3)
        XCTAssertEqual(track.frame(at: 1.297)?.faces, [face(x: 0.5)])
        XCTAssertEqual(track.frame(at: 1.010)?.faces, [face(x: 0.1)])
        XCTAssertNil(track.frame(at: 1.4), "解析していない時刻は使わない")
    }

    func test_frame_interpolatesAtAnalysisInterval() {
        // 解析は 7.5fps（0.133 秒おき）。この間隔の中間は前後から補う。
        var track = AnalysisTrack()
        track.insert(AnalysisFrame(faces: [face(x: 0.1)]), at: 1.0)
        track.insert(AnalysisFrame(faces: [face(x: 0.16)]), at: 1.0 + 1 / 7.5)
        XCTAssertEqual(track.frame(at: 1.0 + 0.5 / 7.5)?.faces.first?.points.first?.x ?? 0, 0.13, accuracy: 0.001)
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

    func test_frame_interpolatesBetweenSparseNeighbours() {
        var track = AnalysisTrack()
        track.insert(AnalysisFrame(faces: [face(x: 0.1)]), at: 1.0)
        track.insert(AnalysisFrame(faces: [face(x: 0.16)]), at: 1.066)
        XCTAssertEqual(track.frame(at: 1.033)?.faces.first?.points.first?.x ?? 0, 0.13, accuracy: 0.001)
    }

    func test_frame_doesNotInterpolateDifferentFaces() {
        var track = AnalysisTrack()
        track.insert(AnalysisFrame(faces: [face(x: 0.1)]), at: 1.0)
        track.insert(AnalysisFrame(faces: [face(x: 0.7)]), at: 1.066)
        // 別の場所の顔は混ぜず、両方とも覆う。
        XCTAssertEqual(track.frame(at: 1.033)?.faces, [face(x: 0.1), face(x: 0.7)])
    }

    func test_frame_keepsFaceThatExistsOnOnlyOneSide() {
        var track = AnalysisTrack()
        track.insert(AnalysisFrame(faces: []), at: 1.0)
        track.insert(AnalysisFrame(faces: [face(x: 0.3)]), at: 1.066)
        XCTAssertEqual(track.frame(at: 1.02)?.faces, [face(x: 0.3)])
    }
}
