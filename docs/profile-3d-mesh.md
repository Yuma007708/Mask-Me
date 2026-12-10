# 横顔用 3D メッシュ（設計メモ）

目的: MediaPipe の 478 点メッシュが外れる横顔〜真横でも、同じ見た目のモザイクを続ける。

## 方針（決定済み）
- **併用**: 顔の向きが大きいとき（ヨーが約 50° 超、または MediaPipe が外れたフレーム）だけ 3D 経路へ。
  正面〜斜めの現行精度は触らない。全面置き換えはしない。
- 描画は既存の `FaceMeshMosaicRenderer`（正面化 → ブロック平均 → 貼り戻し）を流用し、
  頂点バッファ（正面 UV / 姿勢 UV）と三角形の並びだけを差し替える。

## 構成
1. 検出: 横顔を拾える検出器（下記ライセンス注意）
2. 3D 当てはめ: 3DDFA_V2 mb1（120x120 → 62 パラメータ → 68 点）＋額の補助 10 点 = 78 点
3. 幾何（このブランチで実装済み・純 Swift）: `ProfileMeshGeometry`
   - `delaunay`: 平均顔の正面 xy（キャノニカル UV）に **1 回だけ**作る三角形分割
   - `visibleTriangles`: 向きが裏返った・潰れた三角形を描かない
   - `scaled`: 中心から 1.07 倍に広げる
   - 平滑化は既存 `LandmarkSmoother(alpha: 0.6)` を使う（新規実装しない）
4. 取りこぼし補い（横顔の鼻・口の縁）: 肌領域のうちキャノニカル中央に近い画素だけ最寄り UV を借りる（原本待ち）

## 原本待ち
平均顔の頂点・基底（`bfm_noneck_v3` 相当）、62 パラメータの平均/標準偏差、額補助点の式、
粗さ→ブロックの換算（粗さ × 256/380 px、幅・高さに 0.105）。

## ライセンス（2026-12 時点の調査。配布前に原本で再確認すること）
| 対象 | 状況 |
|---|---|
| 3DDFA_V2 コード・重み | MIT と表記（HF の CoreML 変換カードも MIT）。**学習データ 300W-LP の条件は未確認** |
| CoreML 変換（mlboydaisuke/3DDFA-V2-CoreML） | MIT 表記。**最低 iOS 17.0**（本アプリは iOS 16.0+）。入出力の仕様はカードに記載なし |
| SCRFD（insightface の学習済み重み） | **非商用・研究用のみ**（コードは MIT だが重みは別）。**商用アプリへは同梱できない** |

→ SCRFD は使えない。代替の検出器（既存の YuNet = MIT、MediaPipe BlazeFace full-range など）で
横顔の検出率を実測して選ぶ。

## 実装状況（静止画スライス）

- `Sources/MosaicCore/ProfileMesh/TDDFAShape.swift` — 62 パラメータ → 78 点（68 点＋額の補助 10 点）、
  キャノニカル UV、ROI 計算。Python 参照実装と数値一致（0.02px 以内）をテストで固定。
- `Sources/MosaicCore/ProfileMesh/TDDFAFitter.swift` — Core ML（3DDFA_V2、120×120 入力）で当てはめ。
  **入力の第 1 チャンネルは B**（元の TFLite 版に BGR 配列をそのまま渡していた名残。R/B を入れ替えて渡す）。
- `FaceMeshMosaicRenderer.render(input:output:geometry:block:waitForCompletion:)` — 任意メッシュの描画口を追加。
  既存の 478 点経路の挙動は変えていない。ブロックの粗さ換算（粗さ×256/380）は既存と共通。
- 検証は `Tests/MosaicCoreTests/TDDFAProfileMeshTests.swift`。基底・モデルは公開リポジトリに置かないため、
  環境変数 `MASKME_3DDFA_DIR` / `MASKME_3DDFA_MODEL` / `MASKME_3DDFA_FRAMES` があるときだけ動く（無ければスキップ）。

### 未実装・要判断
- 横顔の鼻先・唇のはみ出し補い（肌領域セグメンテーションで最寄り UV を借りる）。真横では鼻先・唇がメッシュの外に出るため**必須**。
- 動画での追従（前フレームの 78 点から ROI、EMA 0.6）、検出器（YuNet）との結線、MediaPipe 経路との切り替え条件。
- Core ML 版は iOS 17.0 以上。アプリは iOS 16.0+ のため、iOS 16 では 3D 経路を無効にして従来経路のまま。
- **ライセンス（配布前に必ず確認）**: 平均顔・形状/表情の基底は Basel Face Model 由来で、BFM は非商用研究用の条件。
  課金アプリへ同梱する前に権利関係を確認する。確認が済むまで基底・モデルは Git に入れない（`.gitignore` 済み）。
