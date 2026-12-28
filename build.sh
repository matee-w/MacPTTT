#!/bin/bash
# Build MacPTTT.app — ต้องมี Xcode หรือ Command Line Tools (xcode-select --install)
#   ./build.sh            build สำหรับเครื่องนี้
#   ./build.sh --install  build + ติดตั้งลง /Applications + เปิดแอป
#   ./build.sh --transcribe  build ./transcribe (ทดสอบ VISAI OpenSpeech กับไฟล์ WAV)
#   ./build.sh --setup-signing  สร้าง cert สำหรับเซ็น (ทำครั้งเดียว) — build ใหม่แล้วสิทธิ์ Accessibility ไม่หลุด
#   ./build.sh --dist     build universal (Apple Silicon + Intel) + สร้าง dist/MacPTTT-<version>.dmg
set -euo pipefail
cd "$(dirname "$0")"

MODE="${1:-}"
NAME="MacPTTT"
MIN_OS="13.0"
CERT_NAME="MacPTTT Self-Signed"

# SHA-1 ของ cert ใน keychain (ว่าง = ยังไม่ได้สร้าง)
signing_identity() {
    security find-identity -p codesigning | awk -v name="\"$CERT_NAME\"" 'index($0, name) && !id { id = $2 } END { print id }'
}

if [[ "$MODE" == "--setup-signing" ]]; then
    if [[ -n "$(signing_identity)" ]]; then
        echo "Already set up: \"$CERT_NAME\" is in your keychain."
        exit 0
    fi
    TMP="$(mktemp -d)"
    trap 'rm -rf "$TMP"' EXIT
    cat > "$TMP/cert.conf" <<EOF
[req]
prompt = no
distinguished_name = dn
x509_extensions = ext
[dn]
CN = $CERT_NAME
[ext]
basicConstraints = critical,CA:false
keyUsage = critical,digitalSignature
extendedKeyUsage = critical,codeSigning
EOF
    # ใช้ openssl ของระบบ: p12 จาก OpenSSL 3 (Homebrew) import เข้า keychain ไม่ได้
    /usr/bin/openssl req -x509 -newkey rsa:2048 -nodes -sha256 -days 7300 -config "$TMP/cert.conf" \
        -keyout "$TMP/key.pem" -out "$TMP/cert.pem" 2>/dev/null
    PASS="$(/usr/bin/openssl rand -hex 16)"
    /usr/bin/openssl pkcs12 -export -name "$CERT_NAME" -inkey "$TMP/key.pem" -in "$TMP/cert.pem" \
        -out "$TMP/cert.p12" -passout "pass:$PASS"
    security import "$TMP/cert.p12" -P "$PASS" -T /usr/bin/codesign >/dev/null
    echo "Testing the certificate. If macOS asks, enter your login password and click Always Allow."
    cp /bin/ls "$TMP/test"
    codesign --force --sign "$(signing_identity)" "$TMP/test"
    echo "Created \"$CERT_NAME\" in your keychain. Next: ./build.sh --install"
    exit 0
fi

# ONNX Runtime (MIT) สำหรับ VISAI OpenSpeech — ดาวน์โหลดครั้งแรกครั้งเดียวไว้ใน vendor/
ORT_VERSION="1.23.2"
ORT_SHA256="49ae8e3a66ccb18d98ad3fe7f5906b6d7887df8a5edd40f49eb2b14e20885809"
ORT="vendor/onnxruntime-$ORT_VERSION"
if [[ ! -d "$ORT" ]]; then
    echo "Downloading ONNX Runtime ${ORT_VERSION}…"
    rm -rf vendor/tmp
    mkdir -p vendor/tmp
    curl -fL --retry 3 -o vendor/tmp/ort.tgz \
        "https://github.com/microsoft/onnxruntime/releases/download/v$ORT_VERSION/onnxruntime-osx-universal2-$ORT_VERSION.tgz"
    echo "$ORT_SHA256  vendor/tmp/ort.tgz" | shasum -a 256 -c -
    tar -xzf vendor/tmp/ort.tgz -C vendor/tmp
    mv "vendor/tmp/onnxruntime-osx-universal2-$ORT_VERSION" "$ORT"
    rm -rf vendor/tmp
fi
ORT_LIB="$ORT/lib/libonnxruntime.$ORT_VERSION.dylib"
SWIFT_FLAGS=(-O -I Sources/COnnxRuntime -Xcc "-I$ORT/include")
# installTap แบบใหม่มีเฉพาะใน SDK ของ macOS 27 ขึ้นไป
SDK_VERSION="$(xcrun --sdk macosx --show-sdk-version)"
if [[ "${SDK_VERSION%%.*}" -ge 27 ]]; then SWIFT_FLAGS+=(-D MACOS_27_SDK); fi
SOURCES=(Sources/main.swift Sources/OpenSpeech.swift)

if [[ "$MODE" == "--transcribe" ]]; then
    swiftc "${SWIFT_FLAGS[@]}" Tools/transcribe/main.swift Sources/OpenSpeech.swift -o transcribe
    echo "Built ./transcribe  (รัน: ./transcribe ~/Library/Application\ Support/MacPTTT/OpenSpeechStreaming $ORT_LIB file.wav)"
    exit 0
fi

# build และเซ็นในโฟลเดอร์ชั่วคราว: โฟลเดอร์ที่ sync กับ iCloud จะใส่ extended attributes
# (FinderInfo) กลับเข้ามาที่ bundle ระหว่างเซ็น ทำให้ codesign ล้มเป็นบางครั้ง
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
APP="$TMP/$NAME.app"
BIN="$APP/Contents/MacOS/$NAME"

mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources/onnxruntime" "$APP/Contents/Frameworks"
cp Info.plist "$APP/Contents/Info.plist"
cp Resources/AppIcon.icns "$APP/Contents/Resources/"   # สร้างใหม่ได้ด้วย: swift Tools/make-icon.swift

cp "$ORT/LICENSE" "$ORT/ThirdPartyNotices.txt" "$APP/Contents/Resources/onnxruntime/"
LIB="$APP/Contents/Frameworks/libonnxruntime.dylib"

echo "Compiling…"
if [[ "$MODE" == "--dist" ]]; then
    for arch in arm64 x86_64; do
        swiftc "${SWIFT_FLAGS[@]}" -target "$arch-apple-macos$MIN_OS" "${SOURCES[@]}" -o "$TMP/$NAME-$arch"
    done
    lipo -create "$TMP/$NAME-arm64" "$TMP/$NAME-x86_64" -output "$BIN"
    cp "$ORT_LIB" "$LIB"
else
    swiftc "${SWIFT_FLAGS[@]}" -target "$(uname -m)-apple-macos$MIN_OS" "${SOURCES[@]}" -o "$BIN"
    lipo -thin "$(uname -m)" "$ORT_LIB" -output "$LIB"
fi

# cert เดิมทุกครั้ง = macOS เห็นเป็นแอปเดิม สิทธิ์จึงไม่หลุด · ad-hoc = แอปใหม่ทุก build
IDENTITY="$(signing_identity)"
if [[ -n "$IDENTITY" ]]; then
    echo "Signing with \"$CERT_NAME\"…"
else
    IDENTITY="-"
    echo "Signing (ad-hoc)… run ./build.sh --setup-signing once to keep Accessibility permission between builds"
fi
xattr -cr "$APP"
codesign --force --timestamp=none --sign "$IDENTITY" "$LIB"
codesign --force --timestamp=none --sign "$IDENTITY" "$APP"
codesign --verify "$APP"

# สำเนาไว้ในโฟลเดอร์โปรเจกต์ด้วย (การติดตั้ง/แจกจ่ายใช้ตัวที่เซ็นในโฟลเดอร์ชั่วคราว)
rm -rf "./$NAME.app"
ditto "$APP" "./$NAME.app"

case "$MODE" in
--install)
    pkill -x "$NAME" 2>/dev/null || true
    # รอให้ตัวเก่าปิดสนิท ไม่เช่นนั้น open จะล้มด้วย error -600
    for _ in 1 2 3 4 5 6 7 8 9 10; do pgrep -x "$NAME" >/dev/null || break; sleep 0.5; done
    rm -rf "/Applications/$NAME.app"
    ditto "$APP" "/Applications/$NAME.app"
    echo "Installed to /Applications/$NAME.app"
    open "/Applications/$NAME.app"
    ;;
--dist)
    VERSION="$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' Info.plist)"
    DMG="dist/$NAME-$VERSION.dmg"
    STAGE="$TMP/stage"
    mkdir -p "$STAGE" dist
    ditto "$APP" "$STAGE/$NAME.app"
    ln -s /Applications "$STAGE/Applications"
    cp INSTALL.txt "$STAGE/READ ME FIRST.txt"
    rm -f "$DMG"
    # macOS 27+ (hdiutil deprecated) · รุ่นก่อนหน้ามีคำสั่งนี้แต่ยังไม่มี --volumeName
    if [[ "$(diskutil image create from --help 2>&1 || true)" == *--volumeName* ]]; then
        diskutil image create from --format UDZO --volumeName "$NAME $VERSION" "$STAGE" "$DMG" >/dev/null
    else
        hdiutil create -volname "$NAME $VERSION" -srcfolder "$STAGE" -format UDZO -ov "$DMG" >/dev/null
    fi
    echo "Created $DMG"
    lipo -archs "$BIN" | sed 's/^/Architectures: /'
    ;;
*)
    echo "Built ./$NAME.app  (รัน: open $NAME.app  หรือ ./build.sh --install)"
    ;;
esac
