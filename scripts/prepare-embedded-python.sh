#!/bin/sh
set -eu

# Xcode Run Script build phase for the `Lupine` app target.
# - Copies our pure-Python runtime (beancount/beangulp/pdfplumber shims + runner)
#   into the app bundle resources on all platforms.
# - On iOS (device & simulator), installs the CPython 3.13 stdlib from
#   Vendor/Python.xcframework and wraps/signs every lib-dynload/*.so into
#   Frameworks/*.framework with PEP 730 .fwork/.origin markers.

RUNTIME_SRC="${PROJECT_DIR}/PythonRuntime"
RESOURCES_DIR="${CODESIGNING_FOLDER_PATH}/${UNLOCALIZED_RESOURCES_FOLDER_PATH:+}"
# On iOS, resources live directly in $CODESIGNING_FOLDER_PATH.
# On macOS, resources live in $CODESIGNING_FOLDER_PATH/Contents/Resources.
if [ "${PLATFORM_NAME:-}" = "macosx" ]; then
  RESOURCES_DIR="${CODESIGNING_FOLDER_PATH}/Contents/Resources"
else
  RESOURCES_DIR="${CODESIGNING_FOLDER_PATH}"
fi

mkdir -p "${RESOURCES_DIR}/PythonRuntime"
rsync -au --delete --exclude '__pycache__' --exclude '*.pyc' \
  "${RUNTIME_SRC}/" "${RESOURCES_DIR}/PythonRuntime/"

if [ "${PLATFORM_NAME:-}" != "iphoneos" ] && [ "${PLATFORM_NAME:-}" != "iphonesimulator" ]; then
  echo "Skipping iOS Python stdlib installation for platform: ${PLATFORM_NAME:-unknown}"
  exit 0
fi

XCFW="${PROJECT_DIR}/Vendor/Python.xcframework"
if [ ! -d "${XCFW}" ]; then
  echo "error: Missing ${XCFW}. Run scripts/setup-python-xcframework.sh first." >&2
  exit 1
fi

if [ "${PLATFORM_NAME}" = "iphonesimulator" ]; then
  SLICE_FOLDER="ios-arm64_x86_64-simulator"
else
  SLICE_FOLDER="ios-arm64"
fi

# Pick the active slice architecture directory (handles single-arch and multi-arch ARCHS).
SLICE_ARCH=""
for arch in ${ARCHS:-arm64}; do
  if [ -d "${XCFW}/${SLICE_FOLDER}/lib-${arch}" ]; then
    SLICE_ARCH="${arch}"
    break
  fi
done
if [ -z "${SLICE_ARCH}" ]; then
  echo "error: No matching lib-<arch> directory in ${XCFW}/${SLICE_FOLDER} for ARCHS='${ARCHS:-}'" >&2
  exit 1
fi

mkdir -p "${CODESIGNING_FOLDER_PATH}/python/lib"
rsync -au --delete \
  --exclude 'libpython*.dylib' \
  --exclude '__pycache__' \
  --exclude '*.pyc' \
  "${XCFW}/lib/" "${CODESIGNING_FOLDER_PATH}/python/lib/"

rsync -au \
  --exclude 'libpython*.dylib' \
  --exclude '__pycache__' \
  --exclude '*.pyc' \
  "${XCFW}/${SLICE_FOLDER}/lib-${SLICE_ARCH}/" "${CODESIGNING_FOLDER_PATH}/python/lib/"

PYTHON_LIBDIR=$(ls -1 "${CODESIGNING_FOLDER_PATH}/python/lib" | grep -E '^python3\.[0-9]+$' | head -n 1)
DYNLOAD_REL="python/lib/${PYTHON_LIBDIR}/lib-dynload"
DYNLOAD_ABS="${CODESIGNING_FOLDER_PATH}/${DYNLOAD_REL}"
TEMPLATE_PLIST="${XCFW}/build/iOS-dylib-Info-template.plist"

SIGN_ID="${EXPANDED_CODE_SIGN_IDENTITY:-}"
if [ -z "${SIGN_ID}" ] && [ "${CODE_SIGNING_ALLOWED:-YES}" != "NO" ]; then
  SIGN_ID="-"
fi

if [ -d "${DYNLOAD_ABS}" ]; then
  find "${DYNLOAD_ABS}" -name '*.so' | while IFS= read -r FULL_EXT; do
    RELATIVE_EXT="${FULL_EXT#"${CODESIGNING_FOLDER_PATH}/"}"
    PYTHON_EXT="${RELATIVE_EXT#"${DYNLOAD_REL}/"}"
    FULL_MODULE_NAME=$(printf '%s' "${PYTHON_EXT}" | cut -d '.' -f 1 | tr '/' '.')
    FRAMEWORK_BUNDLE_ID=$(printf '%s.%s' "${PRODUCT_BUNDLE_IDENTIFIER}" "${FULL_MODULE_NAME}" | tr '_' '-')
    FRAMEWORK_FOLDER="Frameworks/${FULL_MODULE_NAME}.framework"
    FRAMEWORK_ABS="${CODESIGNING_FOLDER_PATH}/${FRAMEWORK_FOLDER}"

    mkdir -p "${FRAMEWORK_ABS}"
    cp "${TEMPLATE_PLIST}" "${FRAMEWORK_ABS}/Info.plist"
    plutil -replace CFBundleExecutable -string "${FULL_MODULE_NAME}" "${FRAMEWORK_ABS}/Info.plist"
    plutil -replace CFBundleIdentifier -string "${FRAMEWORK_BUNDLE_ID}" "${FRAMEWORK_ABS}/Info.plist"

    mv "${FULL_EXT}" "${FRAMEWORK_ABS}/${FULL_MODULE_NAME}"
    printf '%s\n' "${FRAMEWORK_FOLDER}/${FULL_MODULE_NAME}" > "${FULL_EXT%.so}.fwork"
    printf '%s\n' "${RELATIVE_EXT%.so}.fwork" > "${FRAMEWORK_ABS}/${FULL_MODULE_NAME}.origin"

    if [ -n "${SIGN_ID}" ]; then
      if [ "${SIGN_ID}" = "-" ]; then
        /usr/bin/codesign --force --sign - --timestamp=none "${FRAMEWORK_ABS}"
      else
        /usr/bin/codesign --force --sign "${SIGN_ID}" ${OTHER_CODE_SIGN_FLAGS:-} -o runtime --timestamp=none --preserve-metadata=identifier,entitlements,flags --generate-entitlement-der "${FRAMEWORK_ABS}"
      fi
    fi
  done
fi

echo "Prepared embedded Python (${PYTHON_LIBDIR}, ${SLICE_FOLDER}/${SLICE_ARCH})"
