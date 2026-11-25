#!/bin/zsh

set -euo pipefail

project_dir="${0:A:h}"
output_dir="${1:-${project_dir}/dist}"
app_dir="${output_dir}/Codex 用量.app"

cd "$project_dir"
swift build -c release

mkdir -p "${app_dir}/Contents/MacOS" "${app_dir}/Contents/Resources"
cp ".build/release/CodexUsageBar" "${app_dir}/Contents/MacOS/CodexUsageBar"
cp "Resources/Info.plist" "${app_dir}/Contents/Info.plist"
codesign --force --deep --sign - "$app_dir"

echo "$app_dir"
