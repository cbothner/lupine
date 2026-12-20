#!/bin/sh
set -eu

# Xcode Run Script build phase for the `Lupine` app target.
# - Copies our pure-Python runtime (beancount/beangulp/pdfplumber shims + runner)
#   into the app bundle resources on all platforms.
# - On iOS (device & simulator), installs the CPython 3.13 stdlib from
#   Vendor/Python.xcframework and wraps/signs every lib-dynload/*.so into
#   Frameworks/*.framework with PEP 730 .fwork/.origin markers.
# - Skips stdlib rsync, framework wrapping, and re-signing when a stamp
#   matches the active slice, signing identity, and xcframework metadata.

RUNTIME_SRC="${PROJECT_DIR}/PythonRuntime"
# On iOS, resources live directly in $CODESIGNING_FOLDER_PATH.
# On macOS, resources live in $CODESIGNING_FOLDER_PATH/Contents/Resources.
if [ "${PLATFORM_NAME:-}" = "macosx" ]; then
  RESOURCES_DIR="${CODESIGNING_FOLDER_PATH}/Contents/Resources"
else
  RESOURCES_DIR="${CODESIGNING_FOLDER_PATH}"
fi

mkdir -p "${RESOURCES_DIR}/PythonRuntime"
rsync -au --delete --exclude '__pycache__' --exclude '*.pyc' --exclude 'AGENTS.md' \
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

PYTHON_LIBDIR=$(ls -1 "${XCFW}/lib" | grep -E '^python3\.[0-9]+$' | head -n 1)
if [ -z "${PYTHON_LIBDIR}" ]; then
  echo "error: No python3.* stdlib directory found in ${XCFW}/lib" >&2
  exit 1
fi

DYNLOAD_REL="python/lib/${PYTHON_LIBDIR}/lib-dynload"
DYNLOAD_ABS="${CODESIGNING_FOLDER_PATH}/${DYNLOAD_REL}"
SRC_DYNLOAD="${XCFW}/${SLICE_FOLDER}/lib-${SLICE_ARCH}/${PYTHON_LIBDIR}/lib-dynload"
TEMPLATE_PLIST="${XCFW}/build/iOS-dylib-Info-template.plist"

SIGN_ID="${EXPANDED_CODE_SIGN_IDENTITY:-}"
if [ -z "${SIGN_ID}" ] && [ "${CODE_SIGNING_ALLOWED:-YES}" != "NO" ]; then
  SIGN_ID="-"
fi

STAMP_FILE="${CODESIGNING_FOLDER_PATH}/python/lib/.lupine-python-stamp"
SRC_FP=$(
  {
    stat -f '%m %z %N' "${XCFW}/Info.plist"
    if [ -d "${SRC_DYNLOAD}" ]; then
      ls -ln "${SRC_DYNLOAD}"
    fi
  } | cksum | awk '{print $1 ":" $2}'
)
WANT_STAMP="${PYTHON_LIBDIR}|${PLATFORM_NAME}|${SLICE_FOLDER}|${SLICE_ARCH}|${PRODUCT_BUNDLE_IDENTIFIER}|${SIGN_ID}|${OTHER_CODE_SIGN_FLAGS:-}|${CODE_SIGNING_ALLOWED:-YES}|${SRC_FP}"

is_prepared() {
  [ -f "${STAMP_FILE}" ] || return 1
  [ "$(cat "${STAMP_FILE}")" = "${WANT_STAMP}" ] || return 1
  [ -d "${DYNLOAD_ABS}" ] || return 1
  if [ -n "$(find "${DYNLOAD_ABS}" -name '*.so' -print -quit)" ]; then
    return 1
  fi
  if ! find "${DYNLOAD_ABS}" -name '*.fwork' | while IFS= read -r fwork; do
    target=$(cat "${fwork}")
    [ -f "${CODESIGNING_FOLDER_PATH}/${target}" ] || exit 1
  done; then
    return 1
  fi
  return 0
}

if is_prepared; then
  echo "Embedded Python already prepared (${PYTHON_LIBDIR}, ${SLICE_FOLDER}/${SLICE_ARCH})"
  exit 0
fi

rm -f "${STAMP_FILE}"
mkdir -p "${CODESIGNING_FOLDER_PATH}/python/lib"
rsync -au --delete \
  --exclude 'libpython*.dylib' \
  --exclude '__pycache__' \
  --exclude '*.pyc' \
  --exclude '.lupine-python-stamp' \
  "${XCFW}/lib/" "${CODESIGNING_FOLDER_PATH}/python/lib/"

rsync -au \
  --exclude 'libpython*.dylib' \
  --exclude '__pycache__' \
  --exclude '*.pyc' \
  "${XCFW}/${SLICE_FOLDER}/lib-${SLICE_ARCH}/" "${CODESIGNING_FOLDER_PATH}/python/lib/"

if [ -d "${DYNLOAD_ABS}" ]; then
  find "${DYNLOAD_ABS}" -name '*.so' | while IFS= read -r FULL_EXT; do
    RELATIVE_EXT="${FULL_EXT#"${CODESIGNING_FOLDER_PATH}/"}"
    PYTHON_EXT="${RELATIVE_EXT#"${DYNLOAD_REL}/"}"
    FULL_MODULE_NAME=$(printf '%s' "${PYTHON_EXT}" | cut -d '.' -f 1 | tr '/' '.')
    FRAMEWORK_BUNDLE_ID=$(printf '%s.%s' "${PRODUCT_BUNDLE_IDENTIFIER}" "${FULL_MODULE_NAME}" | tr '_' '-')
    FRAMEWORK_FOLDER="Frameworks/${FULL_MODULE_NAME}.framework"
    FRAMEWORK_ABS="${CODESIGNING_FOLDER_PATH}/${FRAMEWORK_FOLDER}"

    rm -rf "${FRAMEWORK_ABS}"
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

printf '%s\n' "${WANT_STAMP}" > "${STAMP_FILE}"
echo "Prepared embedded Python (${PYTHON_LIBDIR}, ${SLICE_FOLDER}/${SLICE_ARCH})"
