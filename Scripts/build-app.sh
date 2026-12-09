#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_NAME="Unclam"
DIST_DIR="${ROOT_DIR}/dist"
APP_BUNDLE="${DIST_DIR}/${APP_NAME}.app"
CONTENTS_DIR="${APP_BUNDLE}/Contents"
MACOS_DIR="${CONTENTS_DIR}/MacOS"
RESOURCES_DIR="${CONTENTS_DIR}/Resources"

MODULE_CACHE="${TMPDIR:-/tmp}/unclam-swift-module-cache"
mkdir -p "${MODULE_CACHE}"

echo "==> Building ${APP_NAME} (Release, arm64)..."
cd "${ROOT_DIR}"
CLANG_MODULE_CACHE_PATH="${MODULE_CACHE}" \
SWIFTPM_MODULECACHE_OVERRIDE="${MODULE_CACHE}" \
swift build -c release --disable-sandbox \
    -Xswiftc -module-cache-path -Xswiftc "${MODULE_CACHE}"

BIN_PATH="$(
    CLANG_MODULE_CACHE_PATH="${MODULE_CACHE}" \
    SWIFTPM_MODULECACHE_OVERRIDE="${MODULE_CACHE}" \
    swift build -c release --disable-sandbox --show-bin-path
)/${APP_NAME}"

if [[ ! -x "${BIN_PATH}" ]]; then
    echo "ERROR: Compiled binary not found at ${BIN_PATH}" >&2
    exit 1
fi

echo "==> Assembling ${APP_BUNDLE}..."
rm -rf "${APP_BUNDLE}"
mkdir -p "${MACOS_DIR}" "${RESOURCES_DIR}"

cp "${BIN_PATH}" "${MACOS_DIR}/${APP_NAME}"
chmod +x "${MACOS_DIR}/${APP_NAME}"
cp "${ROOT_DIR}/Resources/Info.plist" "${CONTENTS_DIR}/Info.plist"
cp "${ROOT_DIR}/Resources/AppIcon.icns" "${RESOURCES_DIR}/AppIcon.icns"
cp -R "${ROOT_DIR}/Resources/zh-Hans.lproj" "${RESOURCES_DIR}/"
cp -R "${ROOT_DIR}/Resources/en.lproj" "${RESOURCES_DIR}/"
printf "APPL????" > "${CONTENTS_DIR}/PkgInfo"

if [[ -n "${APP_VERSION:-}" ]]; then
    /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString ${APP_VERSION}" "${CONTENTS_DIR}/Info.plist"
fi

# Compile native macOS 26+ Liquid Glass layered `.icon` bundle into Assets.car when Xcode actool is present
ICON_BUNDLE="${ROOT_DIR}/Resources/AppIcon.icon"
if [[ -d "${ICON_BUNDLE}" ]] && xcrun --find actool >/dev/null 2>&1; then
    echo "==> Compiling layered AppIcon.icon via xcrun actool..."
    CAR_WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/unclam-actool.XXXXXX")"
    trap 'rm -rf "${CAR_WORK_DIR}"' EXIT

    xcrun actool "${ICON_BUNDLE}" \
        --compile "${CAR_WORK_DIR}" \
        --platform macosx \
        --minimum-deployment-target 14.0 \
        --target-device mac \
        --app-icon AppIcon \
        --output-format human-readable-text \
        --output-partial-info-plist "${CAR_WORK_DIR}/partial-info.plist"

    if [[ ! -f "${CAR_WORK_DIR}/Assets.car" ]]; then
        echo "ERROR: actool completed without producing Assets.car" >&2
        exit 1
    fi

    cp "${CAR_WORK_DIR}/Assets.car" "${RESOURCES_DIR}/Assets.car"
    /usr/libexec/PlistBuddy -c "Delete :CFBundleIconName" "${CONTENTS_DIR}/Info.plist" >/dev/null 2>&1 || true
    /usr/libexec/PlistBuddy -c "Add :CFBundleIconName string AppIcon" "${CONTENTS_DIR}/Info.plist"
    echo "==> Bundled native Assets.car (Liquid Glass / Dark / Clear appearances enabled)."
elif [[ "${REQUIRE_ASSETS_CAR:-0}" == "1" ]]; then
    echo "ERROR: REQUIRE_ASSETS_CAR=1 is set, but xcrun actool is unavailable." >&2
    exit 1
else
    echo "==> Note: xcrun actool unavailable (CLT-only host); using fallback AppIcon.icns."
fi

echo "==> Signing ${APP_BUNDLE} (ad-hoc local signature)..."
codesign --force --deep --sign - "${APP_BUNDLE}"

echo "==> Done! App bundle ready at: ${APP_BUNDLE}"
