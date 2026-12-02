#!/bin/bash
# Valid PSD files the fuzzer found PhotoshopImport refusing; each must import.
# flat-16bit-gray-alpha: ImageIO decodes it, but its PNG encoder refuses 16-bit gray with alpha.
set -euo pipefail
cd "$(dirname "$0")/.."
Tests/fuzz-psd.sh import --valid --replay Tests/Fixtures/PSD/valid/*.psd
