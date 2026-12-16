#!/usr/bin/env bash
# Built-in macOS Bash 3.2 is supported. Never enable xtrace here.
set -euo pipefail

common=(--release --no-pub --build-number="$BTR_CODE"
        --dart-define-from-file=pili_release.json
        --dart-define=BTR_DEFAULT=true --dart-define=BTR_DIAG_LOG=false)
test_apk="dist/PiliPlus_android_${BTR_TAG}_arm64-v8a_DEBUG-SIGNED-NOT-UPGRADABLE.apk"
mkdir -p dist
case "$1" in
  android)
    test ! -f android/key.properties
    flutter build apk "${common[@]}" --build-name="$BTR_TAG" \
      --split-per-abi --target-platform android-arm64 --android-project-arg btr=1
    mv build/app/outputs/flutter-apk/app-arm64-v8a-release.apk "$test_apk"
    python3 .github/btr/package.py android
    ;;
  ios)
    flutter build ios "${common[@]}" --build-name="$BTR_VERSION" --no-codesign
    mkdir Payload
    mv build/ios/iphoneos/Runner.app Payload/
    app=Payload/Runner.app
    # lipo treats every argument after -verify_arch as an architecture.
    xcrun lipo "$app/Runner" -verify_arch arm64
    xcrun lipo "$app/Frameworks/App.framework/App" -verify_arch arm64
    # Sign nested frameworks before their containers for AltSign compatibility.
    # pipefail propagates a failed traversal, signing operation, or verification.
    find "$app" -depth -type d -name '*.framework' -print0 |
      while IFS= read -r -d '' fw; do
        codesign --force --sign - --preserve-metadata=identifier,entitlements "$fw" || exit $?
        codesign --verify "$fw" || exit $?
      done
    # Versioned frameworks contain symlinks covered by the code signature.
    zip -qr9 -y "dist/PiliPlus_ios_${BTR_TAG}.ipa" "$app"
    python3 .github/btr/package.py ios
    ;;
  sign)
    : "${SIGN_KEYSTORE_BASE64:?}" "${KEYSTORE_PASSWORD:?}" "${KEY_ALIAS:?}" "${KEY_PASSWORD:?}"
    signer=$(find "$ANDROID_HOME/build-tools" -name apksigner -type f | sort -V | tail -1)
    key=$(mktemp)
    trap 'rm -f "$key"' EXIT
    printf '%s' "$SIGN_KEYSTORE_BASE64" | base64 --decode > "$key"
    unset SIGN_KEYSTORE_BASE64
    "$signer" sign --ks "$key" --ks-key-alias "$KEY_ALIAS" --ks-pass env:KEYSTORE_PASSWORD \
      --key-pass env:KEY_PASSWORD --out "dist/PiliPlus_android_${BTR_TAG}_arm64-v8a.apk" "$test_apk"
    ;;
  *) exit 2 ;;
esac
