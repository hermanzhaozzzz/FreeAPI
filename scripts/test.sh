#!/bin/bash
set -euo pipefail
project_root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$project_root"
mkdir -p build/tests
xcrun swiftc -swift-version 5 \
  Sources/Models.swift Sources/ConfigLocation.swift Sources/ConfigStore.swift Sources/ConfigBackup.swift \
  Tests/main.swift -o build/tests/models -framework AppKit
build/tests/models
xcrun swiftc -swift-version 5 Sources/*.swift -o build/tests/FreeAPI
python3 Tests/guardian_test.py
plutil -lint Resources/Info.plist
sh -n Resources/guardian.sh
bash -n scripts/build.sh scripts/package.sh scripts/test.sh
