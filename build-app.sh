#!/bin/bash
# Build SpaceWrap.app: release-compile the SwiftPM executable and assemble a
# minimal .app bundle (menu-bar agent). Ad-hoc code-signs so it can run locally.
set -euo pipefail

cd "$(dirname "$0")"

APP_NAME="SpaceWrap"
BUNDLE_ID="co.in10s.spacewrap"
APP_DIR="${APP_NAME}.app"

echo "==> Building release binary"
swift build -c release

BIN_PATH="$(swift build -c release --show-bin-path)/${APP_NAME}"
if [[ ! -x "${BIN_PATH}" ]]; then
	echo "ERROR: built binary not found at ${BIN_PATH}" >&2
	exit 1
fi

echo "==> Assembling ${APP_DIR}"
rm -rf "${APP_DIR}"
mkdir -p "${APP_DIR}/Contents/MacOS"
mkdir -p "${APP_DIR}/Contents/Resources"

cp "${BIN_PATH}" "${APP_DIR}/Contents/MacOS/${APP_NAME}"
cp "Resources/Info.plist" "${APP_DIR}/Contents/Info.plist"

# Ad-hoc signature ("-"). Enough to run locally and to keep a stable code
# identity across launches (required for Accessibility permission to stick).
echo "==> Code signing (ad-hoc)"
codesign --force --deep --sign - "${APP_DIR}"

echo "==> Done: ${PWD}/${APP_DIR}"
echo "    Move it to /Applications and launch, then grant Accessibility permission."
