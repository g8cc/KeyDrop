#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
# 完全隔离的原生离屏列表：134 个模拟 Provider，含旧版多凭据池和长模型列表。
# 不显示窗口，不发送请求，不读取或修改用户账本。--check 启用宽松的 CPU 回归预算。
swift build -c release --product KeyDrop
BIN_DIR="$(swift build -c release --show-bin-path)"
swiftc -O -swift-version 5 -I "$BIN_DIR/Modules" -I "$BIN_DIR/CSQLite.build" \
    Sources/KeyDrop/AppDelegate.swift Sources/KeyDrop/UI.swift Sources/KeyDrop/ProviderRow.swift \
    Sources/KeyDrop/MainWindow.swift Sources/KeyDrop/Updater.swift \
    Sources/KeyDrop/CLI.swift Sources/KeyDrop/ModelPicker.swift Sources/KeyDrop/MCPImageServer.swift \
    Scripts/ScrollPerformance/main.swift \
    "$BIN_DIR"/KeyDropCore.build/*.swift.o "$BIN_DIR"/CSQLite.build/*.o \
    -o "$BIN_DIR/KeyDropScrollBenchmark"
"$BIN_DIR/KeyDropScrollBenchmark" "$@"
