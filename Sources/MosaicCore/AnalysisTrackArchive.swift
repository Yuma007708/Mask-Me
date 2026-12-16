import CoreGraphics
import Foundation

private struct ArchivedFace: Codable { var points: Data; var confidence: Float }
private struct ArchivedMesh: Codable { var frontal: Data; var posed: Data; var triangles: [UInt16] }
private struct ArchivedFrame: Codable { var time: Double; var faces: [ArchivedFace]; var meshes: [ArchivedMesh] }
private struct ArchivedSupplement: Codable { var time: Double; var boxes: [CGRect] }
private struct Archive: Codable {
    var frames: [ArchivedFrame]
    var supplements: [ArchivedSupplement]
}

/// 解析結果の保存形式。同じ動画を開き直したときに解析し直さないためのもの。
extension AnalysisTrack {
    public func archived() -> Data? {
        let archive = Archive(
            frames: entries.map { time, frame in
                ArchivedFrame(
                    time: time,
                    faces: frame.faces.map {
                        ArchivedFace(points: Self.data($0.points.flatMap { [$0.x, $0.y, $0.z] }),
                                     confidence: $0.confidence)
                    },
                    meshes: frame.meshes.map {
                        ArchivedMesh(frontal: Self.data($0.frontalUV.flatMap { [$0.x, $0.y] }),
                                     posed: Self.data($0.posedUV.flatMap { [$0.x, $0.y] }),
                                     triangles: $0.triangles)
                    })
            },
            supplements: supplements.entries.map { ArchivedSupplement(time: $0.0, boxes: $0.1) })
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        return try? encoder.encode(archive)
    }

    public init?(archive data: Data) {
        guard let archive = try? PropertyListDecoder().decode(Archive.self, from: data) else { return nil }
        self.init()
        for frame in archive.frames {
            let faces = frame.faces.map { face in
                let values = Self.floats(face.points)
                let points = stride(from: 0, to: values.count - 2, by: 3).map {
                    FaceLandmark(x: values[$0], y: values[$0 + 1], z: values[$0 + 2])
                }
                return FaceLandmarkSet(points: points, confidence: face.confidence)
            }
            let meshes = frame.meshes.map {
                ProfileMeshFrame(frontalUV: Self.pairs($0.frontal), posedUV: Self.pairs($0.posed),
                                 triangles: $0.triangles)
            }
            insert(AnalysisFrame(faces: faces, meshes: meshes), at: frame.time)
        }
        for supplement in archive.supplements {
            supplements.insert(supplement.boxes, at: supplement.time)
        }
    }

    private static func data(_ values: [Float]) -> Data {
        values.withUnsafeBufferPointer { Data(buffer: $0) }
    }

    private static func floats(_ data: Data) -> [Float] {
        var values = [Float](repeating: 0, count: data.count / MemoryLayout<Float>.size)
        _ = values.withUnsafeMutableBytes { data.copyBytes(to: $0) }
        return values
    }

    private static func pairs(_ data: Data) -> [SIMD2<Float>] {
        let values = floats(data)
        return stride(from: 0, to: values.count - 1, by: 2).map { SIMD2(values[$0], values[$0 + 1]) }
    }
}
