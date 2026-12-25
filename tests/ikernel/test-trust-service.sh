#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
set -euo pipefail
repo=$(cd "$(dirname "$0")/../.." && pwd)
: "${ANDROID_SERIAL:?select the Android device}"
base=${1:?expected the prepared device runtime directory}
out=$(mktemp -d "$repo/build/trust-service-strict.XXXXXX")
# NativePanelActivity or HostActivity keeps AndroidTrustService running during this test.
openssl req -x509 -newkey rsa:2048 -nodes -keyout "$out/root.key" -out "$out/root.pem" \
    -days 3650 -subj '/CN=Runtime test root' > "$out/openssl.log" 2>&1
openssl req -newkey rsa:2048 -nodes -keyout "$out/leaf.key" -out "$out/leaf.csr" \
    -subj '/CN=trust.runtime.test' >> "$out/openssl.log" 2>&1
cat > "$out/leaf.ext" <<'CERT'
basicConstraints=critical,CA:FALSE
keyUsage=critical,digitalSignature,keyEncipherment
extendedKeyUsage=serverAuth
subjectAltName=DNS:trust.runtime.test
CERT
openssl x509 -req -in "$out/leaf.csr" -CA "$out/root.pem" -CAkey "$out/root.key" -CAcreateserial \
    -days 2 -extfile "$out/leaf.ext" -out "$out/leaf.pem" >> "$out/openssl.log" 2>&1
for name in root leaf; do
    openssl x509 -in "$out/$name.pem" -outform DER -out "$out/$name.der"
done
xcrun --sdk iphoneos clang -arch arm64e -miphoneos-version-min=27.0 -O1 -fobjc-arc \
    -framework Foundation -framework Security "$repo/tests/ikernel/trust-service.m" -o "$out/trust-service"
codesign --force --sign - "$out/trust-service"
(cd "$repo" && ./gradlew :app:buildRuntimeServices)
cp -p "$repo/app/build/generated/guest/assets/RuntimeServices" "$out/runtime-services"
adb -s "$ANDROID_SERIAL" push "$out/runtime-services" "$base/root/usr/local/bin/runtime-services" >/dev/null
adb -s "$ANDROID_SERIAL" shell "mkdir -p '$base/root/usr/local/share/trust-tests'"
adb -s "$ANDROID_SERIAL" push "$out/leaf.der" "$out/root.der" "$base/root/usr/local/share/trust-tests/" >/dev/null
adb -s "$ANDROID_SERIAL" push "$out/trust-service" "$base/root/usr/local/bin/trust-service" >/dev/null
adb -s "$ANDROID_SERIAL" shell "mkdir -p '$base/root/usr/local/share/runtime'"
adb -s "$ANDROID_SERIAL" push "$repo/guest/runtime-manager/providers.plist" \
    "$base/root/usr/local/share/runtime/providers.plist" >/dev/null
adb -s "$ANDROID_SERIAL" shell "cd '$base'; s=\$(mktemp -d trust-check.XXXXXX); \
    timeout -k 2 45 ./ikernel --pid 1 --root root --scratch \"\$s\" --panel-port 0 \
    --log trap --only trust-service,runtime-services --guest-env OS_ACTIVITY_DT_MODE=1 \
    /usr/local/bin/runtime-manager --probe-exec /usr/local/bin/trust-service /usr/local/share/trust-tests" > "$out/device.log" 2>&1
rg 'trusted accepted|wrong-host accepted|untrusted-root accepted|expired-at-verify-date accepted|changed-signature accepted|PASSED|FAILED' "$out/device.log"
rg -q 'PASSED' "$out/device.log"
printf 'Evidence: %s\n' "$out"
