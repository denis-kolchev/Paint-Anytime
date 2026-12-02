#!/bin/bash
# Fuzzes the Photoshop import with AddressSanitizer.
#
#   Tests/fuzz-psd.sh [reader|import] [options]
#
# reader  PSDReader only (default; ~3 000 inputs/s).
# import  The whole PhotoshopImport: layers, clipping, raster strokes, ImageIO fallback,
#         project encoding (~500 inputs/s). Both stop at 50 000 inputs or --seconds.
#
# Options: --iterations N, --seconds S (default 120), --seed N (repeat a run),
#          --layer-budget-mb N (default 256), --slow-ms N (default 2000),
#          --no-screen (really decode oversized layers), --replay FILE... (check files),
#          --valid (with --replay: the files are valid, so the import must accept them).
#
# Findings: .agents/artifacts/fuzz/psd/findings/<kind>.psd + .txt (first input per kind).
# A crash saves its input as findings/crash-<time>.psd; replay it with --replay.
# Real PSD files placed in .agents/artifacts/fuzz/psd/corpus/ are used as extra seeds.
set -euo pipefail
cd "$(dirname "$0")/.."

mode="reader"
if [[ $# -gt 0 && ( "$1" == "reader" || "$1" == "import" ) ]]; then
  mode="$1"
  shift
fi

out=".agents/artifacts/fuzz/psd"
mkdir -p "$out/findings" "$out/corpus"
build_dir="$(mktemp -d "${TMPDIR:-/tmp}/paint-psd-fuzz.XXXXXX")"
trap 'rm -rf "$build_dir"' EXIT

sources=(Shared/Document/PSDWriter.swift "Paint Anytime iPhone/Drawing/PSDReader.swift")
flags=()
if [[ "$mode" == "import" ]]; then
  flags+=(-D PSD_FUZZ_IMPORT)
  sources+=(
    Shared/Document/CanvasDocument.swift Shared/Localization/AppLanguage.swift Shared/App/AppReleaseFeatures.swift
    Shared/Drawing/BrushGeometry.swift Shared/Drawing/FountainPenGeometry.swift Shared/Drawing/PencilTool.swift
    Shared/Drawing/ShapeRecognizer.swift Shared/Document/PaintProject.swift
    Shared/Connectivity/PhotoImportProtocol.swift Shared/Connectivity/SketchAssistProtocol.swift
    "Paint Anytime (Watch) Watch App/Rendering/AuthoredNibBrush.swift"
    "Paint Anytime (Watch) Watch App/Rendering/WatchStrokeDrawing.swift"
    "Paint Anytime (Watch) Watch App/Rendering/WatchDryGrainField.swift"
    "Paint Anytime (Watch) Watch App/Rendering/WatchDryPixelFill.swift"
    "Paint Anytime (Watch) Watch App/Rendering/WatchDrawingCommands.swift"
    "Paint Anytime (Watch) Watch App/Rendering/WatchBitmapRenderer.swift"
    "Paint Anytime (Watch) Watch App/Rendering/WatchBitmapCache.swift"
    "Paint Anytime (Watch) Watch App/Rendering/WatchBlurBrush.swift"
    "Paint Anytime (Watch) Watch App/Rendering/WatchLayerCompositor.swift"
    "Paint Anytime (Watch) Watch App/Rendering/WatchRegionInk.swift"
    "Paint Anytime (Watch) Watch App/Rendering/RenderProgress.swift"
    "Paint Anytime (Watch) Watch App/Rendering/WatchSelectionRenderCache.swift"
    "Paint Anytime (Watch) Watch App/Rendering/WatchFloodFill.swift"
    "Paint Anytime (Watch) Watch App/Rendering/WatchFillWorker.swift"
    "Paint Anytime (Watch) Watch App/Rendering/WatchArtworkRenderer.swift"
    "Paint Anytime (Watch) Watch App/Rendering/WatchRenderDiagnostics.swift"
    "Paint Anytime (Watch) Watch App/Rendering/WatchStrokeCoverage.swift"
    "Paint Anytime iPhone/Drawing/PhotoshopImport.swift"
  )
fi

xcrun swiftc -parse-as-library -O -g -sanitize=address ${flags[@]+"${flags[@]}"} \
  "${sources[@]}" Tests/PSDFuzz.swift -o "$build_dir/psd-fuzz"

crash_file="$out/crash-current.psd"
rm -f "$crash_file"
status=0
# Allocations over 4 GB abort with a report instead of swapping the Mac to a halt.
ASAN_OPTIONS="abort_on_error=1:max_allocation_size_mb=4096:allocator_may_return_null=0" \
  "$build_dir/psd-fuzz" --mode "$mode" --findings "$out/findings" --corpus "$out/corpus" \
  --crash-file "$crash_file" "$@" \
  2> >(grep -v --line-buffered "Photoshop layers could not be read" >&2) || status=$?

if [[ -s "$crash_file" ]]; then
  saved="$out/findings/crash-$(date +%Y%m%d-%H%M%S).psd"
  mv "$crash_file" "$saved"
  echo "Crash (exit $status). Input saved to $saved" >&2
  echo "Reproduce: Tests/fuzz-psd.sh $mode --replay $saved" >&2
fi
rm -f "$crash_file"
exit "$status"
