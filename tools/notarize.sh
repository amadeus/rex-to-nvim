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
mkdir -p "$(dirname "$archive")"
mv "$work/release.zip" "$archive"
echo "Created $archive"
