#!/bin/bash
set -euo pipefail

desktop=$(cd "$(dirname "$0")/.." && pwd -P)
resources="$desktop/build/vSR Desktop.app/Contents/Resources"
clients=()
keychain=()
for option in "$@"; do
  case "$option" in
    --claude|--pi|--codex) clients+=("$option") ;;
    --keychain) keychain+=("$option") ;;
    *) echo "Usage: $0 [--claude] [--pi] [--codex] [--keychain]" >&2; exit 2 ;;
  esac
done
if [[ ! -x "$resources/router" || ! -x "$resources/dashboard" ]]; then
  echo "Build the application with Scripts/build.sh before running desktop checks." >&2
  exit 1
fi
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cd "$desktop"
node ../wasm/wasm_node_test.js "$resources/dist/signal-compiler.wasm" "$resources/dist/wasm_exec.js"
flags=(-swift-version 5 -target arm64-apple-macos14.0 -parse-as-library -strict-concurrency=complete -warnings-as-errors)
xcrun swiftc "${flags[@]}" -typecheck Sources/*.swift
compile() {
  local suite=$1
  shift
  xcrun swiftc "${flags[@]}" "$@" "Tests/$suite.swift" -o "$work/$suite"
}
compile SettingsChecks Sources/{Types,DesktopStorage}.swift
"$work/SettingsChecks"
compile AgentChecks Sources/AgentBridge.swift
"$work/AgentChecks"
compile PiChecks Sources/AgentBridge.swift
"$work/PiChecks"
compile ProviderChecks Sources/{Types,ProviderProbe,ProviderEditor}.swift
"$work/ProviderChecks" "$resources/model-catalog.json"
compile RouterConfigChecks Sources/{Types,RouterConfig}.swift
"$work/RouterConfigChecks" "$resources/router"
core=(Sources/{Types,RouterConfig,RouterRuntime}.swift)
compile RuntimeChecks "${core[@]}" Tests/Reservation.swift
"$work/RuntimeChecks" "$resources"
compile ControllerChecks "${core[@]}" Sources/{DesktopModel,DesktopStorage,AgentBridge}.swift Tests/Reservation.swift
"$work/ControllerChecks" "$resources" ${keychain[@]+"${keychain[@]}"}
compile DashboardChecks "${core[@]}" Sources/DashboardView.swift
"$work/DashboardChecks" "$resources"
python3 -B Tests/client_integration.py --router "$resources/router" ${clients[@]+"${clients[@]}"}
