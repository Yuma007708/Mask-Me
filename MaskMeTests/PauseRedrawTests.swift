import AVFoundation
import XCTest
@testable import MaskMe

/// 再生を止めた直後にそのコマを描き直す（再生中の遅れたモザイクを画面に残さない）。
@MainActor
final class PauseRedrawTests: XCTestCase {
    func test_pausingPlayback_redrawsTheStoppedFrame() async throws {
        let url = try await makeTestVideo(seconds: 3)
        defer { try? FileManager.default.removeItem(at: url) }
        let model = MosaicEditorModel(mode: .video, recents: RecentItemsStore())
        model.load(videoURL: url)
        for _ in 0..<300 where model.isLoading { try await Task.sleep(nanoseconds: 100_000_000) }
        let controller = try XCTUnwrap(model.previewController)

        model.togglePlayback()
        try await Task.sleep(nanoseconds: 800_000_000)
        var draws: [Bool] = []
        controller.geometryProbe = { _, _, _ in draws.append(model.isPlaying) }
        model.togglePlayback()

        XCTAssertEqual(draws, [false], "停止した条件で 1 回描き直す")
        controller.geometryProbe = nil
    }

    private func makeTestVideo(seconds: Double, width: Int = 320, height: Int = 240) async throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(UUID().uuidString).mp4")
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height
        ]
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height
            ])
        writer.add(input)
        writer.startWriting()
        writer.startSession(atSourceTime: .zero)
        let fps = 30
        let total = Int(seconds * Double(fps))
        for index in 0..<total {
            while !input.isReadyForMoreMediaData {
                try await Task.sleep(nanoseconds: 1_000_000)
            }
            var pixelBuffer: CVPixelBuffer?
            CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA, nil, &pixelBuffer)
            guard let buffer = pixelBuffer else { continue }
            CVPixelBufferLockBaseAddress(buffer, [])
            memset(CVPixelBufferGetBaseAddress(buffer), 0x40, CVPixelBufferGetBytesPerRow(buffer) * height)
            CVPixelBufferUnlockBaseAddress(buffer, [])
            adaptor.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(index), timescale: CMTimeScale(fps)))
        }
        input.markAsFinished()
        await writer.finishWriting()
        return url
    }
}
