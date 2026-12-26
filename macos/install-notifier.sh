#!/bin/sh
# Build a user-local notification sender with the Xcode command line tools.
set -eu
umask 077
cd "$(dirname "$0")"
dest="${1:-$HOME/Applications}/Codex Sidebar.app"
if [ -e "$dest" ] || [ -L "$dest" ]; then
    echo "Already exists at $dest" >&2
    exit 1
fi
mkdir -p "$(dirname "$dest")"
build=$(mktemp -d "${TMPDIR:-/tmp}/codex-sidebar.XXXXXXXX")
trap 'rm -rf "$build"' EXIT
app="$build/Codex Sidebar.app"
icons="$build/Sidebar.iconset"
mkdir "$icons"
for size in 16 32 128 256 512; do
    double=$((size * 2))
    sips -s format png -z "$size" "$size" icon.svg --out "$icons/icon_${size}x${size}.png" >/dev/null
    sips -s format png -z "$double" "$double" icon.svg --out "$icons/icon_${size}x${size}@2x.png" >/dev/null
done
resources="$app/Contents/Resources"
mkdir -p "$resources" "$app/Contents/MacOS"
xcrun swiftc -O -target "$(uname -m)-apple-macosx11.0" Notifier.swift \
    -o "$app/Contents/MacOS/CodexSidebarNotifier"
iconutil -c icns "$icons" -o "$resources/Sidebar.icns"
# Notification Center looks in the sender bundle for named sounds.
for sound in Basso Glass Ping Tink; do
    file="/System/Library/Sounds/$sound.aiff"
    if [ -f "$file" ]; then cp "$file" "$resources/"; fi
done
plist="$app/Contents/Info.plist"
plutil -create xml1 "$plist"
plutil -insert CFBundleIdentifier -string org.emacs.codex-sidebar.notifications "$plist"
plutil -insert CFBundleExecutable -string CodexSidebarNotifier "$plist"
plutil -insert CFBundleName -string "Codex Sidebar" "$plist"
plutil -insert CFBundleIconFile -string Sidebar.icns "$plist"
plutil -insert CFBundlePackageType -string APPL "$plist"
plutil -insert CFBundleVersion -string 2 "$plist"
plutil -insert LSMinimumSystemVersion -string 11.0 "$plist"
plutil -insert LSUIElement -bool YES "$plist"
codesign --force --sign - "$app"
codesign --verify --strict "$app"
mv "$app" "$dest"
# Register the installed bundle with Launch Services before Emacs starts it
# through a pipe.  The status check neither prompts nor posts a banner.
/usr/bin/open -gnW "$dest" --args --status
echo "Installed $dest"
