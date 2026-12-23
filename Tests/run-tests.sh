#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

TMP_BIN="$(mktemp -t itemradar-tests)"
trap 'rm -f "$TMP_BIN"' EXIT

swiftc -swift-version 5 \
    Sources/Config.swift \
    Sources/Constants.swift \
    Sources/ProcessManager.swift \
    Sources/ProcessRunner.swift \
    Sources/Scanner.swift \
    Sources/URLDetector.swift \
    Sources/Validator.swift \
    Sources/WebLauncher.swift \
    Tests/main.swift \
    -o "$TMP_BIN"

"$TMP_BIN"
