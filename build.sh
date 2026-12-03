#!/bin/zsh

set -euo pipefail

project_dir="${0:A:h}"
output_dir="${1:-${project_dir}/dist}"
app_dir="${output_dir}/Codex 用量.app"

cd "$project_dir"
mkdir -p "${app_dir}/Contents/MacOS" "${app_dir}/Contents/Resources"
executable="${app_dir}/Contents/MacOS/CodexUsageBar"
if [[ "${2:-}" == "--universal" ]]; then
    binaries=()
    for arch in arm64 x86_64; do
        target="${arch}-apple-macosx13.0"
        swift build -c release --triple "$target"
        bin_dir=$(swift build -c release --triple "$target" --show-bin-path)
        binaries+=("${bin_dir}/CodexUsageBar")
    done
    lipo -create "${binaries[@]}" -output "$executable"
    lipo "$executable" -verify_arch arm64 x86_64
else
    swift build -c release
    cp ".build/release/CodexUsageBar" "$executable"
fi
cp "Resources/Info.plist" "${app_dir}/Contents/Info.plist"
codesign --force --deep --sign - "$app_dir"

echo "$app_dir"
