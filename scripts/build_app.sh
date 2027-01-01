#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
APP_NAME="Prism"
VERSION_FILE="${ROOT_DIR}/VERSION"
if [ ! -f "${VERSION_FILE}" ]; then
  echo "ERROR: VERSION file not found at ${VERSION_FILE}"
  exit 1
fi
VERSION="$(tr -d '[:space:]' < "${VERSION_FILE}")"
BUNDLE_ID="com.nickel9740.prism"
APP_DIR="${ROOT_DIR}/dist/${APP_NAME}.app"
# Read optional signing identity from environment (never hardcode personal cert fingerprints)
PREFERRED_SIGN_ID="${PRISM_SIGN_ID:-}"

INSTALL_DIR="/Applications/${APP_NAME}.app"

MODE="full"
case "${1:-}" in
  --stage-only)
    MODE="stage"
    ;;
  --install-only)
    MODE="install"
    ;;
  "")
    MODE="full"
    ;;
  -h|--help)
    echo "Usage: bash scripts/build_app.sh [--stage-only | --install-only]"
    echo "  (no flag)       Run full steps [1/7]..[7/7]: build, assemble, sign, install, launch"
    echo "  --stage-only    Run steps [1/7]..[4/7]: build Release & stage dist/${APP_NAME}.app"
    echo "  --install-only  Run steps [5/7]..[7/7]: sign staged dist/${APP_NAME}.app, install & launch"
    echo ""
    echo "Environment variables:"
    echo "  PRISM_SIGN_ID   Optional codesigning identity SHA-1 or name (defaults to first Apple Development cert, or ad-hoc '-')"
    exit 0
    ;;
  *)
    echo "Unknown option: $1 (expected --stage-only or --install-only)"
    exit 1
    ;;
esac

cd "${ROOT_DIR}"

if [ "${MODE}" = "full" ] || [ "${MODE}" = "stage" ]; then
  echo "[1/7] Building Release app binary only (--product ${APP_NAME}, skipping test runner)..."
  swift build -c release --product "${APP_NAME}" --disable-sandbox --cache-path /tmp/swiftpm-cache --config-path /tmp/swiftpm-cfg --security-path /tmp/swiftpm-sec

  BIN_PATH="${ROOT_DIR}/.build/release/${APP_NAME}"
  if [ ! -f "${BIN_PATH}" ]; then
    echo "ERROR: Release binary not found at ${BIN_PATH}"
    exit 1
  fi

  echo "[2/7] Assembling ${APP_DIR}..."
  rm -rf "${APP_DIR}"
  mkdir -p "${APP_DIR}/Contents/MacOS" \
           "${APP_DIR}/Contents/Resources"
  cp "${BIN_PATH}" "${APP_DIR}/Contents/MacOS/${APP_NAME}"
  chmod +x "${APP_DIR}/Contents/MacOS/${APP_NAME}"

  echo "[3/7] Generating AppIcon.icns, PrismAddonDoc.icns & Full i18n Language Packs..."
  if [ -f "${ROOT_DIR}/scripts/gen_icon.swift" ]; then
    swift "${ROOT_DIR}/scripts/gen_icon.swift" "${APP_DIR}/Contents/Resources/AppIcon.icns" --doc-icon "${APP_DIR}/Contents/Resources/PrismAddonDoc.icns"
  fi
  if [ -f "${ROOT_DIR}/scripts/extract_i18n.py" ]; then
    python3 "${ROOT_DIR}/scripts/extract_i18n.py" --repo-root "${ROOT_DIR}" --output-dir "Resources/Languages"
    mkdir -p "${APP_DIR}/Contents/Resources/Languages"
    cp "${ROOT_DIR}/Resources/Languages/"*.json "${APP_DIR}/Contents/Resources/Languages/"
  fi

  echo "[4/7] Writing Info.plist & dynamic localized .lproj bundles..."
  LOCALIZATION_CODES=("en" "zh-Hans")
  if [ -d "${ROOT_DIR}/Resources/Languages" ]; then
    for lang_file in "${ROOT_DIR}/Resources/Languages/"*.json; do
      [ -f "${lang_file}" ] || continue
      code="$(basename "${lang_file}" .json)"
      if [ "${code}" != "en" ] && [ "${code}" != "zh-Hans" ]; then
        LOCALIZATION_CODES+=("${code}")
      fi
    done
  fi

  LOCALIZATIONS_XML=""
  for code in "${LOCALIZATION_CODES[@]}"; do
    mkdir -p "${APP_DIR}/Contents/Resources/${code}.lproj"
    if [ "${code}" = "zh-Hans" ]; then
      cat > "${APP_DIR}/Contents/Resources/${code}.lproj/InfoPlist.strings" <<'EOF'
"NSLocalNetworkUsageDescription" = "Prism 需要局域网权限以发现通过 Wi-Fi 连接的 iPhone / iPad 设备。";
"Prism Addon Package" = "Prism 插件包";
EOF
    elif [ "${code}" = "fr" ]; then
      cat > "${APP_DIR}/Contents/Resources/${code}.lproj/InfoPlist.strings" <<'EOF'
"NSLocalNetworkUsageDescription" = "Prism nécessite l'accès au réseau local pour détecter les appareils iPhone / iPad connectés en Wi-Fi.";
"Prism Addon Package" = "Paquet d'extension Prism";
EOF
    elif [ "${code}" = "es" ]; then
      cat > "${APP_DIR}/Contents/Resources/${code}.lproj/InfoPlist.strings" <<'EOF'
"NSLocalNetworkUsageDescription" = "Prism necesita acceso a la red local para detectar dispositivos iPhone / iPad conectados por Wi-Fi.";
"Prism Addon Package" = "Paquete de complemento Prism";
EOF
    elif [ "${code}" = "ru" ]; then
      cat > "${APP_DIR}/Contents/Resources/${code}.lproj/InfoPlist.strings" <<'EOF'
"NSLocalNetworkUsageDescription" = "Prism требуется доступ к локальной сети для обнаружения устройств iPhone / iPad, подключённых по Wi-Fi.";
"Prism Addon Package" = "Пакет расширения Prism";
EOF
    else
      cat > "${APP_DIR}/Contents/Resources/${code}.lproj/InfoPlist.strings" <<'EOF'
"NSLocalNetworkUsageDescription" = "Prism requires local network access to discover iPhone / iPad devices connected over Wi-Fi.";
"Prism Addon Package" = "Prism Addon Package";
EOF
    fi
    LOCALIZATIONS_XML+="        <string>${code}</string>"$'\n'
  done

  cat > "${APP_DIR}/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleLocalizations</key>
    <array>
${LOCALIZATIONS_XML}    </array>
    <key>CFBundleExecutable</key>
    <string>${APP_NAME}</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>${BUNDLE_ID}</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>${APP_NAME}</string>
    <key>CFBundleDisplayName</key>
    <string>${APP_NAME}</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>${VERSION}</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>NSHumanReadableCopyright</key>
    <string>Copyright © 2026 NickeL9740 (nickel9740@gmail.com)</string>
    <key>LSMinimumSystemVersion</key>
    <string>15.0</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSSupportsAutomaticGraphicsSwitching</key>
    <true/>
    <key>NSLocalNetworkUsageDescription</key>
    <string>Prism requires local network access to discover iPhone / iPad devices connected over Wi-Fi.</string>
    <key>CFBundleDocumentTypes</key>
    <array>
        <dict>
            <key>CFBundleTypeName</key>
            <string>Folder</string>
            <key>CFBundleTypeRole</key>
            <string>Viewer</string>
            <key>LSItemContentTypes</key>
            <array>
                <string>public.folder</string>
            </array>
        </dict>
        <dict>
            <key>CFBundleTypeName</key>
            <string>Prism Addon Package</string>
            <key>CFBundleTypeRole</key>
            <string>Editor</string>
            <key>CFBundleTypeIconFile</key>
            <string>PrismAddonDoc</string>
            <key>LSHandlerRank</key>
            <string>Owner</string>
            <key>LSItemContentTypes</key>
            <array>
                <string>com.nickel9740.prism.addon</string>
            </array>
        </dict>
    </array>
    <key>UTExportedTypeDeclarations</key>
    <array>
        <dict>
            <key>UTTypeIdentifier</key>
            <string>com.nickel9740.prism.addon</string>
            <key>UTTypeDescription</key>
            <string>Prism Addon Package</string>
            <key>UTTypeIconFile</key>
            <string>PrismAddonDoc</string>
            <key>UTTypeConformsTo</key>
            <array>
                <string>public.zip-archive</string>
                <string>public.data</string>
            </array>
            <key>UTTypeTagSpecification</key>
            <dict>
                <key>public.filename-extension</key>
                <array>
                    <string>prismaddon</string>
                </array>
                <key>public.mime-type</key>
                <array>
                    <string>application/x-prism-addon</string>
                </array>
            </dict>
        </dict>
    </array>
</dict>
</plist>
EOF

  if [ "${MODE}" = "stage" ]; then
    echo "Staged ${APP_DIR} (v${VERSION}). Run 'bash scripts/build_app.sh --install-only' to sign, install & launch."
    exit 0
  fi
fi

if [ ! -x "${APP_DIR}/Contents/MacOS/${APP_NAME}" ] || [ ! -f "${APP_DIR}/Contents/Info.plist" ]; then
  echo "ERROR: Staged app not found at ${APP_DIR}. Run 'bash scripts/build_app.sh --stage-only' (or without flags) first."
  exit 1
fi

echo "[5/7] Code signing ${APP_DIR} (Hardened Runtime, no --deep)..."
SIGN_IDENTITY="-"
if [ -n "${PREFERRED_SIGN_ID}" ] && security find-identity -v -p codesigning 2>/dev/null | grep -Fq "${PREFERRED_SIGN_ID}"; then
  SIGN_IDENTITY="${PREFERRED_SIGN_ID}"
  echo "  -> Using PRISM_SIGN_ID identity: ${SIGN_IDENTITY} (preserves TCC permissions)"
else
  DETECTED_ID="$(security find-identity -v -p codesigning 2>/dev/null | awk '/"Apple Development:/ {print $2; exit}')"
  if [ -n "${DETECTED_ID}" ]; then
    SIGN_IDENTITY="${DETECTED_ID}"
    echo "  -> Using detected Apple Development identity: ${SIGN_IDENTITY}"
  else
    echo "  -> Fallback to ad-hoc signing (-)"
  fi
fi

# Sign executable & bundle explicitly without deprecated --deep; enable Hardened Runtime
codesign --force --options runtime --timestamp=none --identifier "${BUNDLE_ID}" --sign "${SIGN_IDENTITY}" "${APP_DIR}/Contents/MacOS/${APP_NAME}"
codesign --force --options runtime --timestamp=none --identifier "${BUNDLE_ID}" --sign "${SIGN_IDENTITY}" "${APP_DIR}"

echo "[6/7] Stopping running ${APP_NAME} instances & installing atomically to ${INSTALL_DIR}..."
if pgrep -x "${APP_NAME}" >/dev/null 2>&1; then
  osascript -e "tell application id \"${BUNDLE_ID}\" to quit" >/dev/null 2>&1 || true
  for _ in 1 2 3 4 5 6 7 8 9 10; do
    if ! pgrep -x "${APP_NAME}" >/dev/null 2>&1; then
      break
    fi
    sleep 0.2
  done
  if pgrep -x "${APP_NAME}" >/dev/null 2>&1; then
    pkill -TERM -x "${APP_NAME}" 2>/dev/null || true
    sleep 0.5
  fi
  if pgrep -x "${APP_NAME}" >/dev/null 2>&1; then
    pkill -KILL -x "${APP_NAME}" 2>/dev/null || true
    sleep 0.2
  fi
fi

# Atomic backup + swap with automatic rollback on failure
BACKUP_DIR=""
if [ -e "${INSTALL_DIR}" ]; then
  BACKUP_DIR="/Applications/.${APP_NAME}.app.backup.$$"
  mv "${INSTALL_DIR}" "${BACKUP_DIR}"
fi

if ! mv "${APP_DIR}" "${INSTALL_DIR}"; then
  echo "ERROR: Failed to install ${APP_DIR} to ${INSTALL_DIR}; rolling back..."
  if [ -n "${BACKUP_DIR}" ] && [ -e "${BACKUP_DIR}" ]; then
    mv "${BACKUP_DIR}" "${INSTALL_DIR}" || true
  fi
  exit 1
fi

if [ -n "${BACKUP_DIR}" ] && [ -e "${BACKUP_DIR}" ]; then
  rm -rf "${BACKUP_DIR}"
fi

echo "Installed! Bundle size:"
du -sh "${INSTALL_DIR}"

echo "[7/7] Launching ${INSTALL_DIR}..."
sleep 0.5
open -a "${INSTALL_DIR}"
