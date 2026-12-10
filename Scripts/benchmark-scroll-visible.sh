#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
# 真实可见、非激活的隔离面板。只运行模拟数据，不启动后台服务或请求 Provider。
swift build -c release --product KeyDrop
BIN_DIR="$(swift build -c release --show-bin-path)"
swiftc -O -whole-module-optimization -num-threads 4 -swift-version 5 -I "$BIN_DIR/Modules" -I "$BIN_DIR/CSQLite.build" \
    Sources/KeyDrop/AppDelegate.swift Sources/KeyDrop/UI.swift Sources/KeyDrop/ProviderRow.swift \
    Sources/KeyDrop/MainWindow.swift Sources/KeyDrop/Updater.swift \
    Sources/KeyDrop/CLI.swift Sources/KeyDrop/ModelPicker.swift Sources/KeyDrop/MCPImageServer.swift \
    Scripts/ScrollFramePerformance/Metrics.swift Scripts/ScrollFramePerformance/main.swift \
    "$BIN_DIR"/KeyDropCore.build/*.swift.o "$BIN_DIR"/CSQLite.build/*.o \
    -o "$BIN_DIR/KeyDropVisibleScrollBenchmark"
"$BIN_DIR/KeyDropVisibleScrollBenchmark" "$@"
