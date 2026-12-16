import CoreGraphics
import XCTest
@testable import MosaicCore

final class SupplementFacesTests: XCTestCase {
    private func hit(_ x: CGFloat, _ y: CGFloat, _ side: CGFloat, confidence: Float = 0.9,
                     window: Int = 0) -> SupplementFaces.Hit {
        SupplementFaces.Hit(box: CGRect(x: x, y: y, width: side, height: side),
                            confidence: confidence, window: window)
    }

    func testWindowsCoverTheWholeFrame() {
        XCTAssertEqual(SupplementFaces.windows.count, 10)
        XCTAssertEqual(SupplementFaces.windows[0], CGRect(x: 0, y: 0, width: 1, height: 1))
        let tiles = SupplementFaces.windows.dropFirst().reduce(CGRect.null) { $0.union($1) }
        XCTAssertEqual(tiles.maxX, 1, accuracy: 0.001)
        XCTAssertEqual(tiles.maxY, 1, accuracy: 0.001)
    }

    func testSelectDropsUnsureAndLargeTileHits() {
        let boxes = SupplementFaces.select([
            hit(0.1, 0.1, 0.05, confidence: 0.4),
            hit(0.3, 0.3, 0.2, window: 1),
            hit(0.6, 0.6, 0.2)
        ])
        XCTAssertEqual(boxes, [CGRect(x: 0.6, y: 0.6, width: 0.2, height: 0.2)])
    }

    func testSelectKeepsOneBoxPerFace() {
        let boxes = SupplementFaces.select([
            hit(0.101, 0.1, 0.05, window: 2),
            hit(0.1, 0.1, 0.05),
            hit(0.5, 0.5, 0.05, window: 3)
        ])
        XCTAssertEqual(boxes.count, 2)
        XCTAssertEqual(boxes[0].minX, 0.1, accuracy: 0.0001)
    }

    func testFaceCoversTheBoxWithMargin() {
        let box = CGRect(x: 0.4, y: 0.4, width: 0.1, height: 0.2)
        let cover = SupplementFaces.face(box).boundingBox
        XCTAssertTrue(cover.contains(box))
        XCTAssertLessThan(cover.width, box.width * 1.2)
        XCTAssertLessThan(cover.height, box.height * 1.35)
    }

    func testUncoveredDropsOnlyFacesAlreadyHidden() {
        let hidden = SupplementFaces.face(CGRect(x: 0.1, y: 0.1, width: 0.1, height: 0.1))
        let open = SupplementFaces.face(CGRect(x: 0.6, y: 0.6, width: 0.1, height: 0.1))
        let detected = [SupplementFaces.face(CGRect(x: 0.08, y: 0.08, width: 0.16, height: 0.16))]
        XCTAssertEqual(SupplementFaces.uncovered([hidden, open], by: detected), [open])
    }

    func testTrackInterpolatesAndKeepsUnmatched() throws {
        var track = SupplementTrack()
        track.insert([CGRect(x: 0.1, y: 0.1, width: 0.1, height: 0.1)], at: 0)
        track.insert([CGRect(x: 0.14, y: 0.1, width: 0.1, height: 0.1),
                      CGRect(x: 0.7, y: 0.7, width: 0.1, height: 0.1)], at: 0.133)
        let boxes = try XCTUnwrap(track.boxes(at: 0.0665))
        XCTAssertEqual(boxes.count, 2)
        XCTAssertEqual(boxes[0].minX, 0.12, accuracy: 0.001)
    }

    func testTrackFollowsFastFaceWithoutLeavingACopy() throws {
        var track = SupplementTrack()
        track.insert([CGRect(x: 0.1, y: 0.1, width: 0.04, height: 0.04)], at: 0)
        track.insert([CGRect(x: 0.15, y: 0.1, width: 0.04, height: 0.04)], at: 0.133)
        let boxes = try XCTUnwrap(track.boxes(at: 0.0665))
        XCTAssertEqual(boxes.count, 1)
        XCTAssertEqual(boxes[0].minX, 0.125, accuracy: 0.001)
    }

    func testUncoveredDropsMostlyHiddenFaces() {
        let supplement = SupplementFaces.face(CGRect(x: 0.4, y: 0.4, width: 0.1, height: 0.1))
        let half = SupplementFaces.face(CGRect(x: 0.43, y: 0.4, width: 0.1, height: 0.1))
        XCTAssertEqual(SupplementFaces.uncovered([supplement], by: [half]), [])
    }

    func testTrackDistinguishesNotAnalyzedFromNoFace() {
        var track = SupplementTrack()
        track.insert([], at: 1)
        XCTAssertEqual(track.boxes(at: 1.05), [])
        XCTAssertNil(track.boxes(at: 2))
    }
}
