#!/bin/sh
# 顔の解析にかかる時間を実機で測る（読み込み・最初の顔探し・解析・2回目）。
#
# 使い方:  scripts/measure-analysis-device.sh <端末のUDID> <動画を入れたフォルダ>
#   例:    scripts/measure-analysis-device.sh 00008150-000943C81E20401C ~/Movies/diag
# 事前に: iPhone を Mac につなぎ、ロックを解除して画面をつけておく（測定中は約5〜25分）。
#         低電力モードは測りたい状態にしておく（結果に「低電力=true/false」が出る）。
# 動画は個人の確認用で、リポジトリには入れない。結果は標準出力に出る。
set -eu
UDID="${1:?端末の UDID を指定してください（xcrun devicectl list devices で確認）}"
VIDEOS="${2:?動画を入れたフォルダを指定してください}"
cd "$(dirname "$0")/.."
export LANG=en_US.UTF-8 LC_ALL=en_US.UTF-8
for f in "$VIDEOS"/*.mp4 "$VIDEOS"/*.mov; do
  [ -f "$f" ] || continue
  xcrun devicectl device copy to --device "$UDID" --domain-type appDataContainer \
    --domain-identifier com.maskme.app --source "$f" --destination "Documents/diag/$(basename "$f")" >/dev/null
done
export TEST_RUNNER_MASKME_DIAG_VIDEOS=Documents/diag TEST_RUNNER_MASKME_DIAG_FRAMES=Documents/diag_frames \
       TEST_RUNNER_MASKME_3DDFA_OUT=Documents/diag_out
LOG="$(mktemp -t measure-analysis).log"
xcodebuild test -workspace MaskMe.xcworkspace -scheme MaskMe -destination "id=$UDID" \
  -derivedDataPath "${DERIVED_DATA:-/tmp/maskme-dd-device}" -allowProvisioningUpdates \
  -only-testing:MaskMeTests/DiagVideoSetTests SWIFT_OPTIMIZATION_LEVEL=-O GCC_OPTIMIZATION_LEVEL=s >"$LOG" 2>&1 || true
grep -E '^\[DIAG\].*(読込|尺|解析コマ|2回目)|TEST (SUCC|FAIL)|Unlock' "$LOG" | cut -c1-160
echo "ログ: $LOG"
