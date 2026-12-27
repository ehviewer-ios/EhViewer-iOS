#!/usr/bin/env bash
# 使用临时数据和离线传输运行集成测试。可通过 SIM_FAMILY=iPad 或 SIM_DEVICE 指定模拟器；
# 设 TEST_WITHOUT_BUILDING=1 可直接复用上次构建产物（如在同一工作区连续跑 iPhone 与 iPad）。
set -euo pipefail
cd "$(dirname "$0")/.."
export PATH="$HOME/bin:$PATH"
if [[ -n "${SIM_DEVICE:-}" ]]; then
  destination="platform=iOS Simulator,name=$SIM_DEVICE"
else
  udid=$(xcrun simctl list devices available -j | python3 -c '
import json, os, sys
family = os.getenv("SIM_FAMILY", "iPhone")
devices = json.load(sys.stdin)["devices"]
matches = [d for runtime, items in devices.items() if ".iOS-" in runtime for d in items if d["name"].startswith(family)]
if not matches:
    sys.exit("缺少可用的 " + family + " 模拟器")
print(min(matches, key=lambda d: d["state"] != "Booted")["udid"])')
  destination="platform=iOS Simulator,id=$udid"
fi
action="test"
if [[ "${TEST_WITHOUT_BUILDING:-0}" == "1" ]]; then
  action="test-without-building"
else
  xcodegen generate --quiet --spec project-tests.yml
fi
xcodebuild "$action" -project EhViewer.xcodeproj -scheme EhViewerTests -configuration Debug \
  -destination "$destination" -derivedDataPath build/TestData \
  -clonedSourcePackagesDirPath build/SourcePackages \
  -parallel-testing-enabled NO CODE_SIGNING_ALLOWED=NO "$@"
