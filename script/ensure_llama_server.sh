#!/usr/bin/env bash
set -euo pipefail

if [ "$#" -ne 1 ]; then
  echo "usage: $0 /path/to/Omdo.app/Contents/MacOS" >&2
  exit 2
fi

DESTINATION_DIR="${1%/}"
case "$DESTINATION_DIR" in
  *.app/Contents/MacOS) ;;
  *)
    echo "error: expected an app bundle's Contents/MacOS directory" >&2
    exit 2
    ;;
esac

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
LLAMA_CPP_VERSION="b11960"
ARCHIVE_SHA256="58e5a5e1d7c2bf66cedd9c29e0323f3e570660a70a1e2156d32eed08f4cc1e3c"
ARCHIVE_NAME="llama-${LLAMA_CPP_VERSION}-bin-macos-arm64.tar.gz"
DOWNLOAD_URL="https://github.com/ggml-org/llama.cpp/releases/download/${LLAMA_CPP_VERSION}/${ARCHIVE_NAME}"
CACHE_DIR="$ROOT_DIR/.build/llama.cpp/${LLAMA_CPP_VERSION}/arm64"
ARCHIVE_PATH="$CACHE_DIR/$ARCHIVE_NAME"
THIRD_PARTY_DIR="$(dirname "$DESTINATION_DIR")/Resources/ThirdParty"

verify_archive() {
  printf '%s  %s\n' "$ARCHIVE_SHA256" "$1" | shasum -a 256 --check
}

mkdir -p "$CACHE_DIR"
WORK_DIR="$(mktemp -d "$CACHE_DIR/stage.XXXXXXXX")"
trap 'rm -rf "$WORK_DIR"' EXIT

if ! [ -f "$ARCHIVE_PATH" ] || ! verify_archive "$ARCHIVE_PATH"; then
  echo "Downloading $DOWNLOAD_URL"
  curl --fail --location --retry 3 --output "$WORK_DIR/$ARCHIVE_NAME" "$DOWNLOAD_URL"
  verify_archive "$WORK_DIR/$ARCHIVE_NAME"
  mv -f "$WORK_DIR/$ARCHIVE_NAME" "$ARCHIVE_PATH"
fi

tar -xzf "$ARCHIVE_PATH" -C "$WORK_DIR"
SOURCE_DIR="$WORK_DIR/llama-$LLAMA_CPP_VERSION"
runtime_files=(
  "$SOURCE_DIR/llama-server"
  "$SOURCE_DIR"/libggml*.dylib
  "$SOURCE_DIR"/libllama.*.dylib
  "$SOURCE_DIR/libllama.dylib"
  "$SOURCE_DIR"/libllama-common*.dylib
  "$SOURCE_DIR/libllama-server-impl.dylib"
  "$SOURCE_DIR"/libmtmd*.dylib
)

test -x "$SOURCE_DIR/llama-server"
test -f "$SOURCE_DIR/LICENSE"
for runtime_file in "${runtime_files[@]}"; do
  test -f "$runtime_file"
done

mkdir -p "$DESTINATION_DIR" "$THIRD_PARTY_DIR"
rm -rf "$DESTINATION_DIR/AudioRuntime"
rm -f "$DESTINATION_DIR/llama-server" "$DESTINATION_DIR/LICENSE" \
  "$DESTINATION_DIR"/libggml*.dylib "$DESTINATION_DIR"/libllama*.dylib "$DESTINATION_DIR"/libmtmd*.dylib
cp -pR "${runtime_files[@]}" "$DESTINATION_DIR/"
install -m 644 "$SOURCE_DIR/LICENSE" "$THIRD_PARTY_DIR/llama.cpp-LICENSE"

SIGN_IDENTITY="${EXPANDED_CODE_SIGN_IDENTITY:-${CODE_SIGN_IDENTITY:--}}"
if [ "${CODE_SIGNING_ALLOWED:-YES}" != "NO" ]; then
  SIGN_ARGS=(--force --sign "$SIGN_IDENTITY")
  if [ "$SIGN_IDENTITY" != "-" ]; then
    SIGN_ARGS+=(--options runtime)
    if [ "${CONFIGURATION:-Debug}" = Release ]; then
      SIGN_ARGS+=(--timestamp)
    else
      SIGN_ARGS+=(--timestamp=none)
    fi
  fi

  for runtime_file in "${runtime_files[@]}"; do
    [ ! -L "$runtime_file" ] || continue
    codesign "${SIGN_ARGS[@]}" "$DESTINATION_DIR/$(basename "$runtime_file")"
  done
fi

echo "Bundled llama-server $LLAMA_CPP_VERSION at $DESTINATION_DIR/llama-server"
