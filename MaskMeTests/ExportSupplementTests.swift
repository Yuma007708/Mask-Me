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

/// 解析結果の保存。下書きは素材をコピーするので、場所が変わっても同じ鍵になること。
final class AnalysisCacheTests: XCTestCase {
    private func write(_ text: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data(text.utf8).write(to: url)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    func testKeyFollowsContentNotLocation() async throws {
        let settings = DetectionSettings()
        let first = await AnalysisCache.key(for: try write("abc"), settings: settings)
        let copy = await AnalysisCache.key(for: try write("abc"), settings: settings)
        let other = await AnalysisCache.key(for: try write("abd"), settings: settings)
        XCTAssertNotNil(first)
        XCTAssertEqual(first, copy)
        XCTAssertNotEqual(first, other)
    }

    func testSaveThenLoad() async throws {
        AnalysisCache.isEnabled = true
        addTeardownBlock { AnalysisCache.isEnabled = false }
        var track = AnalysisTrack()
        track.insert(AnalysisFrame(faces: []), at: 0)
        let key = "test-\(UUID().uuidString)"
        addTeardownBlock { try? FileManager.default.removeItem(at: AnalysisCache.directory.appendingPathComponent(key)) }
        await AnalysisCache.save(track, key: key)
        let restored = await AnalysisCache.load(key)
        XCTAssertEqual(restored?.count, 1)
        let missing = await AnalysisCache.load(key + "x")
        XCTAssertNil(missing)
    }
}
