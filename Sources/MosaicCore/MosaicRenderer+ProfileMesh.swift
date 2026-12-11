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

    /// `input` は変えずに、横顔メッシュを重ねた**新しいテクスチャ**を返す（写真の描画用）。
    /// `input` が元素材のテクスチャと同一のことがあるため、その場描画は使えない。
    public func renderProfileMeshesToNewTexture(
        input: MTLTexture, meshes: [ProfileMeshFrame], waitForCompletion: Bool = false
    ) -> MTLTexture? {
        guard let meshRenderer, let first = meshes.first,
              let output = MetalTextureUtilities.makeOutputTexture(like: input, device: device) else { return nil }
        let rest = Array(meshes.dropFirst())
        guard meshRenderer.render(
            input: input, output: output, geometry: first, block: params.block,
            waitForCompletion: rest.isEmpty ? waitForCompletion : true) else { return nil }
        if !rest.isEmpty { renderProfileMeshes(on: output, meshes: rest, waitForCompletion: waitForCompletion) }
        return output
    }
}
