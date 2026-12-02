#!/bin/bash
# PSD files the fuzzer found crashing PSDReader (Int overflow, multi-GB allocations).
# Each must now be refused or read without decoding anything oversized; --no-screen
# makes the fuzzer really decode, so a regression crashes this check.
set -euo pipefail
cd "$(dirname "$0")/.."
Tests/fuzz-psd.sh reader --no-screen --replay Tests/Fixtures/PSD/*.psd
