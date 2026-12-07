#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
# 完全隔离的合成模型目录与账本,不探测 Provider,不读写用户配置。
swift build -c release --product KeyDrop
BIN_DIR="$(swift build -c release --show-bin-path)"
swiftc -O -swift-version 5 -I "$BIN_DIR/Modules" -I "$BIN_DIR/CSQLite.build" \
    Scripts/PerformanceAudit/main.swift \
    "$BIN_DIR"/KeyDropCore.build/*.swift.o "$BIN_DIR"/CSQLite.build/*.o \
    -o "$BIN_DIR/KeyDropPerformanceBenchmark"
"$BIN_DIR/KeyDropPerformanceBenchmark" "$@"
