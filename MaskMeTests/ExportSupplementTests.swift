import CoreVideo
import MosaicCore
import XCTest
@testable import MaskMe

final class ExportSupplementTests: XCTestCase {
    private let sourceID = UUID()
    private let box = CGRect(x: 0.4, y: 0.4, width: 0.1, height: 0.1)

    private func paths(drawn: [FaceLandmarkSet] = [], unselected: [CGRect] = []) throws -> Int {
        var track = SupplementTrack()
        track.insert([box], at: 1)
        var supplement = ExportSupplement(tracks: [sourceID: track])
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, 320, 240, kCVPixelFormatType_32BGRA, nil, &buffer)
        let entry = ExportSupplement.Entry(clipID: nil, sourceID: sourceID, sourceTime: 1)
        return supplement.paths(try XCTUnwrap(buffer), entries: [entry], overlap: nil,
                                drawn: drawn, unselected: unselected).count
    }

    func testAnalyzedFaceIsCovered() throws {
        XCTAssertEqual(try paths(), 1)
    }

    func testFaceAlreadyDrawnIsNotCoveredTwice() throws {
        XCTAssertEqual(try paths(drawn: [SupplementFaces.face(box)]), 0)
    }

    func testUnselectedFaceStaysUncovered() throws {
        XCTAssertEqual(try paths(unselected: [box]), 0)
    }
}
