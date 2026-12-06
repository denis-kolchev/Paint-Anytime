#!/bin/bash
# Draw-and-hold: snap on hold, jitter, scale/turn adjustment, lift, failed holds and
# the two Undo steps a snapped stroke records. The recognizer alone: check-shape-recognition.sh.
set -euo pipefail
cd "$(dirname "$0")/.."
check_dir="$(mktemp -d "${TMPDIR:-/tmp}/paint-shape-hold-check.XXXXXX")"
trap 'rm -rf "$check_dir"' EXIT
xcrun swiftc -parse-as-library \
  Shared/Document/CanvasDocument.swift Shared/Localization/AppLanguage.swift Shared/App/AppReleaseFeatures.swift \
  Shared/Drawing/BrushGeometry.swift Shared/Drawing/FountainPenGeometry.swift Shared/Drawing/PencilTool.swift \
  Shared/Drawing/ShapeRecognizer.swift Shared/Drawing/CanvasController.swift \
  Shared/Tools/ToolSettings.swift Shared/Tools/ToolPreferencesStore.swift Shared/Document/PaintProject.swift \
  Tests/ShapeHoldChecks.swift -o "$check_dir/check"
"$check_dir/check"
