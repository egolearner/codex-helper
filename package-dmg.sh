#!/bin/zsh

set -euo pipefail

cd "${0:A:h}"
version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' Resources/Info.plist)
mkdir -p dist
staging=$(mktemp -d "${PWD}/dist/.dmg-XXXXXXXX")
trap 'rm -rf "$staging"' EXIT
mkdir "$staging/volume"
zsh build.sh "$staging/volume" --universal
codesign --verify --deep --strict --all-architectures "$staging/volume/Codex 用量.app"
ln -s /Applications "$staging/volume/Applications"
name="CodexUsageBar-${version}-universal.dmg"
hdiutil create -volname "Codex 用量" -srcfolder "$staging/volume" -format UDZO "$staging/$name"
hdiutil verify "$staging/$name"
mv -f "$staging/$name" "dist/$name"
echo "dist/$name"
