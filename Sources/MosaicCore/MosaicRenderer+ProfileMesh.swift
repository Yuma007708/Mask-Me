import Foundation
import Metal

extension MosaicRenderer {
    /// 横顔用の少数頂点メッシュ（3DDFA 由来）のモザイクを、`texture` へ**その場で**重ねる。
    /// 通常の `render(...landmarkSets:)` の後に呼ぶ（同じ出力テクスチャへ順番に掛ける）。
    /// - Returns: 1 つでも描いたら `true`。
    @discardableResult
    public func renderProfileMeshes(
        on texture: MTLTexture, meshes: [ProfileMeshFrame], waitForCompletion: Bool = false
    ) -> Bool {
        guard let meshRenderer, !meshes.isEmpty else { return false }
        var drew = false
        for (index, mesh) in meshes.enumerated() {
            let isLast = index == meshes.count - 1
            drew = meshRenderer.render(
                input: texture, output: texture, geometry: mesh, block: params.block,
                waitForCompletion: isLast ? waitForCompletion : true) || drew
        }
        return drew
    }
}
