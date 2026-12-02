#!/bin/bash
# Fuzzes sequences of edits and Undo/Redo through CanvasController, with AddressSanitizer.
#
#   Tests/fuzz-history.sh [options]
#
# Options: --seconds S (default 120), --iterations N (sequences), --seed N (repeat a run),
#          --length N (operations per sequence, default 40),
#          --stage 1|2|3 (1: history model, invariants, round trip; 2: + merge and lasso;
#                         3: + cached vs fresh render and merge look; default 3),
#          --scale N (render scale, default 1), --render-tolerance N (default 2),
#          --merge-tolerance N (default 8), --roundtrip-on-load (JSON round trip only on save/load),
#          --ignore kind,kind (count these without stopping), --shrink-runs N (default 400),
#          --replay FILE... (run saved sequences again).
#
# Findings: .agents/artifacts/fuzz/history/findings/<kind>.json (+ PNGs for picture findings),
# the first of each kind per run, shrunk. Later occurrences of a kind are only counted.
# A crash saves its sequence as findings/crash-<time>.json; replay it with --replay.
# PAINT_APP_VERSION overrides the app version the tools are gated by (default: MARKETING_VERSION).
set -euo pipefail
cd "$(dirname "$0")/.."

out=".agents/artifacts/fuzz/history"
mkdir -p "$out/findings"
build_dir="$(mktemp -d "${TMPDIR:-/tmp}/paint-history-fuzz.XXXXXX")"
trap 'rm -rf "$build_dir"' EXIT

# AppReleaseFeatures reads the version from Bundle.main; embed one so every tool is available.
version="${PAINT_APP_VERSION:-$(grep -o 'MARKETING_VERSION = [^;]*' "Paint Anytime.xcodeproj/project.pbxproj" | head -1 | sed 's/.*= //')}"
cat > "$build_dir/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>com.deniskolchev.paintanytime.history-fuzz</string>
<key>CFBundleShortVersionString</key><string>${version:-1.2}</string>
</dict></plist>
PLIST

watch="Paint Anytime (Watch) Watch App"
sources=(
  Shared/Document/CanvasDocument.swift Shared/Localization/AppLanguage.swift Shared/App/AppReleaseFeatures.swift
  Shared/Drawing/BrushGeometry.swift Shared/Drawing/FountainPenGeometry.swift Shared/Drawing/PencilTool.swift
  Shared/Drawing/ShapeRecognizer.swift Shared/Drawing/CanvasController.swift
  Shared/Tools/ToolSettings.swift Shared/Tools/ToolPreferencesStore.swift Shared/Document/PaintProject.swift
  "$watch/Rendering/AuthoredNibBrush.swift"
  "$watch/Rendering/WatchStrokeDrawing.swift"
  "$watch/Rendering/WatchDryGrainField.swift"
  "$watch/Rendering/WatchDryPixelFill.swift"
  "$watch/Rendering/WatchDrawingCommands.swift"
  "$watch/Rendering/WatchBitmapRenderer.swift"
  "$watch/Rendering/WatchBitmapCache.swift"
  "$watch/Rendering/WatchBlurBrush.swift"
  "$watch/Rendering/WatchLayerCompositor.swift"
  "$watch/Rendering/WatchRegionInk.swift"
  "$watch/Rendering/RenderProgress.swift"
  "$watch/Rendering/WatchSelectionRenderCache.swift"
  "$watch/Rendering/WatchFloodFill.swift"
  "$watch/Rendering/WatchFillWorker.swift"
  "$watch/Rendering/WatchArtworkRenderer.swift"
  "$watch/Rendering/WatchRenderDiagnostics.swift"
  "$watch/Rendering/WatchStrokeCoverage.swift"
  "$watch/Layers/LayerMerge.swift"
  "$watch/Lasso/WatchLassoBuilder.swift"
  "$watch/Lasso/WatchLassoSelection.swift"
  "$watch/Lasso/WatchLassoMode.swift"
  "$watch/Lasso/WatchLassoGeometry.swift"
  "$watch/Lasso/WatchBlurBaking.swift"
  "$watch/Lasso/WatchTransparencyClipping.swift"
)

xcrun swiftc -parse-as-library -O -g -sanitize=address \
  -Xlinker -sectcreate -Xlinker __TEXT -Xlinker __info_plist -Xlinker "$build_dir/Info.plist" \
  "${sources[@]}" Tests/HistoryFuzz.swift -o "$build_dir/history-fuzz"

current="$out/current.json"
rm -f "$current"
status=0
ASAN_OPTIONS="abort_on_error=1:max_allocation_size_mb=4096:allocator_may_return_null=0" \
  "$build_dir/history-fuzz" --findings "$out/findings" --current-file "$current" "$@" || status=$?

# The harness removes the file when it finishes; one left behind belongs to a crash.
if [[ -s "$current" && $status -ne 0 && $status -ne 1 ]]; then
  saved="$out/findings/crash-$(date +%Y%m%d-%H%M%S).json"
  mv "$current" "$saved"
  echo "Crash (exit $status). Sequence saved to $saved" >&2
  echo "Reproduce: Tests/fuzz-history.sh --replay $saved" >&2
fi
rm -f "$current"
exit "$status"
