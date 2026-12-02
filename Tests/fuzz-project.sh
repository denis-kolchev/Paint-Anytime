#!/bin/bash
# Fuzzes project files with AddressSanitizer along the app's open/save chain:
# PaintProject.decode → CanvasDocument → render → encode → PaintProject.decode → CanvasDocument.
#
#   Tests/fuzz-project.sh [options]
#
# Options: --iterations N, --seconds S (default 180), --seed N (repeat a run),
#          --slow-ms N (default 3000), --hang-seconds N (default 60),
#          --max-render-side PX (default 1024; renders above it are scaled down),
#          --full-scale-chance P (default 0.03; render at the app's 2× regardless),
#          --scale X (one render scale for every input),
#          --memory-chance P (default 0.15; NaN/inf put into the decoded document in memory),
#          --memory-budget-mb N (default 512), --corpus-max-mb N (default 2),
#          --replay FILE... (check .paintanytime, document .json or .nonfinite.json files at full scale).
#
# Findings: .agents/artifacts/fuzz/project/findings/<kind>.paintanytime + .txt (first input per kind);
# in-memory inputs are <kind>.nonfinite.json. A crash or a hang saves its input as
# findings/crash-<time>.* or findings/hang-<time>.*; replay it with --replay.
# Seeds: generated projects, DebugGallerySamples/ (files up to --corpus-max-mb) and
# .agents/artifacts/fuzz/project/corpus/ (.paintanytime or gallery .json).
set -euo pipefail
cd "$(dirname "$0")/.."

out=".agents/artifacts/fuzz/project"
mkdir -p "$out/findings" "$out/corpus"
build_dir="$(mktemp -d "${TMPDIR:-/tmp}/paint-project-fuzz.XXXXXX")"
trap 'rm -rf "$build_dir"' EXIT

rendering="Paint Anytime (Watch) Watch App/Rendering"
sources=(
  Shared/Document/CanvasDocument.swift Shared/Document/PaintProject.swift
  Shared/Localization/AppLanguage.swift Shared/App/AppReleaseFeatures.swift
  Shared/Drawing/BrushGeometry.swift Shared/Drawing/FountainPenGeometry.swift Shared/Drawing/PencilTool.swift
  Shared/Drawing/ShapeRecognizer.swift
  "$rendering/WatchStrokeDrawing.swift"
  "$rendering/WatchDryGrainField.swift"
  "$rendering/WatchDryPixelFill.swift"
  "$rendering/WatchDrawingCommands.swift"
  "$rendering/WatchBitmapRenderer.swift"
  "$rendering/WatchBitmapCache.swift"
  "$rendering/WatchBlurBrush.swift"
  "$rendering/WatchLayerCompositor.swift"
  "$rendering/WatchRegionInk.swift"
  "$rendering/RenderProgress.swift"
  "$rendering/WatchSelectionRenderCache.swift"
  "$rendering/WatchFloodFill.swift"
  "$rendering/WatchFillWorker.swift"
  "$rendering/WatchArtworkRenderer.swift"
  "$rendering/WatchRenderDiagnostics.swift"
  "$rendering/WatchStrokeCoverage.swift"
)

xcrun swiftc -parse-as-library -O -g -sanitize=address \
  "${sources[@]}" Tests/ProjectFuzz.swift -o "$build_dir/project-fuzz"

crash_file="$out/crash-current"
rm -f "$crash_file"
status=0
# Allocations over 4 GB abort with a report instead of swapping the Mac to a halt.
ASAN_OPTIONS="abort_on_error=1:max_allocation_size_mb=4096:allocator_may_return_null=0" \
  "$build_dir/project-fuzz" --findings "$out/findings" --corpus DebugGallerySamples --corpus "$out/corpus" \
  --crash-file "$crash_file" "$@" || status=$?

if [[ -s "$crash_file" ]]; then
  kind="crash"
  [[ $status -eq 124 ]] && kind="hang"
  extension="paintanytime"
  [[ "$(head -c 9 "$crash_file")" == "NONFINITE" ]] && extension="nonfinite.json"
  saved="$out/findings/$kind-$(date +%Y%m%d-%H%M%S).$extension"
  mv "$crash_file" "$saved"
  echo "$kind (exit $status). Input saved to $saved" >&2
  echo "Reproduce: Tests/fuzz-project.sh --replay $saved" >&2
fi
rm -f "$crash_file"
exit "$status"
