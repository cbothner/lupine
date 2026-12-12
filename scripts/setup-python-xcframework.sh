#!/bin/sh
set -eu

# Downloads and trims BeeWare's official PEP 730 Python 3.13 iOS support XCFramework
# into Vendor/Python.xcframework so the Xcode project builds out of the box.

cd "$(dirname "$0")/.."

VERSION="${PYTHON_APPLE_SUPPORT_VERSION:-3.13-b19}"
ARCHIVE="Python-3.13-iOS-support.${VERSION#3.13-}.tar.gz"
URL="https://github.com/beeware/Python-Apple-support/releases/download/${VERSION}/${ARCHIVE}"
DEST="Vendor/Python.xcframework"

work=$(mktemp -d "${TMPDIR:-/tmp}/python-ios-support.XXXXXX")
trap 'rm -rf "$work"' EXIT

if [ -f "/tmp/${ARCHIVE}" ]; then
  cp "/tmp/${ARCHIVE}" "$work/${ARCHIVE}"
else
  echo "Downloading ${URL}..."
  curl -fL "$URL" -o "$work/${ARCHIVE}"
fi

echo "Extracting Python.xcframework..."
tar -xzf "$work/${ARCHIVE}" -C "$work" Python.xcframework

# Trim large test suites, desktop GUI modules, and CPython test C extensions
# that are unused at runtime on iOS.
stdlib="$work/Python.xcframework/lib/python3.13"
rm -rf \
  "$stdlib/test" \
  "$stdlib/idlelib" \
  "$stdlib/tkinter" \
  "$stdlib/turtledemo" \
  "$stdlib/ensurepip" \
  "$stdlib/pydoc_data" \
  "$stdlib/turtle.py" \
  "$stdlib/_pyrepl"

find "$work/Python.xcframework" -type f \( \
  -name '_test*.so' -o \
  -name 'xx*.so' -o \
  -name '_ctypes_test*.so' \
\) -delete

find "$work/Python.xcframework" -type d -name '__pycache__' -exec rm -rf {} +

mkdir -p Vendor
rm -rf "$DEST"
mv "$work/Python.xcframework" "$DEST"

echo "Installed trimmed Python.xcframework (${VERSION}) to ${DEST}:"
du -sh "$DEST"
