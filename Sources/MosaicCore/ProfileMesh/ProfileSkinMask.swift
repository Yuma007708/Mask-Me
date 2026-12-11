import Foundation

/// 顔の肌領域のマスク（セグメンテーション結果）。画像全体ではなく、顔まわりの切り出し（crop）だけを持つ。
/// `ProfileRimExtension` に「この画素は顔の肌か」を答える。
public struct ProfileSkinMask: Sendable {
    /// マスク画素（0 以外が肌）。`width × height`、行優先。
    public let bytes: [UInt8]
    public let width: Int
    public let height: Int
    /// 切り出しの左上（元画像の px）。
    public let originX: Int
    public let originY: Int
    /// マスク 1 画素あたりの元画像 px（切り出しをマスク解像度へ縮小していれば 1 より大きい）。
    public let scale: Float

    public init(bytes: [UInt8], width: Int, height: Int, originX: Int, originY: Int, scale: Float = 1) {
        self.bytes = bytes; self.width = width; self.height = height
        self.originX = originX; self.originY = originY; self.scale = max(scale, 1e-3)
    }

    /// 元画像の画素 (x, y) が肌か。切り出しの外は `false`。
    public func contains(_ x: Int, _ y: Int) -> Bool {
        // 切り捨て（0 方向）だと、切り出しの直前の画素が 0 番に入ってしまうので floor で丸める。
        let mx = Int((Float(x - originX) / scale).rounded(.down)), my = Int((Float(y - originY) / scale).rounded(.down))
        guard mx >= 0, my >= 0, mx < width, my < height, bytes.count >= width * height else { return false }
        return bytes[my * width + mx] != 0
    }
}
