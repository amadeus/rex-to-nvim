#!/bin/sh
set -eu

app=$1
identity=$2
profile=$3
archive=$4
work=$(dirname "$app")

codesign --force --options runtime --timestamp --sign "$identity" "$app"
codesign --verify --strict "$app"
ditto -c -k --keepParent "$app" "$work/submission.zip"
xcrun notarytool submit "$work/submission.zip" --keychain-profile "$profile" --wait
xcrun stapler staple "$app"

# Check the exact archive users will extract before replacing the previous release.
ditto -c -k --sequesterRsrc --keepParent "$app" "$work/release.zip"
ditto -x -k "$work/release.zip" "$work/extracted"
extracted="$work/extracted/$(basename "$app")"
codesign --verify --strict "$extracted"
xcrun stapler validate "$extracted"
spctl --assess --type execute --verbose=2 "$extracted"
dir=$(dirname "$archive")
mkdir -p "$dir"
[ ! -d "$archive" ] || { echo "Archive path is a directory: $archive" >&2; exit 1; }
mv "$work/release.zip" "$archive"

# Keep the last good release until its replacement is in place. Only remove
# versioned archives for this app and platform, leaving other zips alone.
name=$(basename "$app" .app)
for old in "$dir/$name-"*"-macOS-arm64.zip"; do
  [ -f "$old" ] && [ ! "$old" -ef "$archive" ] || continue
  version=${old#"$dir/$name-"}
  version=${version%-macOS-arm64.zip}
  case "$version" in
    *[!0-9.]*|.*|*.|*..*|*.*.*.*) continue ;;
    *.*.*) rm "$old" ;;
  esac
done
echo "Created $archive"
