#!/bin/sh
set -eu
output="$TARGET_BUILD_DIR/$EXECUTABLE_FOLDER_PATH/TargetTun"
if [ "${TARGET_ENABLE_TUN:-NO}" != YES ]; then
    rm -f "$output"
    exit 0
fi
cd "$SRCROOT/TunAdapter"
export PATH="/opt/homebrew/bin:/usr/local/go/bin:/usr/local/bin:$PATH"
go="${TARGET_GO:-go}"
mkdir -p "$TARGET_BUILD_DIR/$EXECUTABLE_FOLDER_PATH"
set --
for cpu in $ARCHS; do
    case "$cpu" in
        arm64) arch=arm64 ;;
        x86_64) arch=amd64 ;;
        *) exit 1 ;;
    esac
    part="$DERIVED_FILE_DIR/TargetTun-$arch"
    CGO_ENABLED=0 GOOS=darwin GOARCH="$arch" "$go" build -mod=readonly -buildvcs=false -trimpath -tags with_gvisor -o "$part" .
    set -- "$@" "$part"
done
/usr/bin/lipo -create "$@" -output "$output"
if [ "${CODE_SIGNING_ALLOWED:-YES}" = YES ]; then
    /usr/bin/codesign --force --sign "${EXPANDED_CODE_SIGN_IDENTITY:--}" "$output"
fi
