#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
SDK="${ANDROID_SDK_ROOT:-$HOME/workspace/.sdk/wfc-tools/android-sdk}"
JDK="${JAVA_HOME:-$HOME/workspace/.sdk/wfc-tools/jdk}"
KOTLINC="${KOTLINC:-$HOME/workspace/.sdk/wfc-tools/kotlinc/bin/kotlinc}"
export JAVA_HOME="$JDK"
export PATH="$JDK/bin:$PATH"
AJAR="$SDK/platforms/android-34/android.jar"
BT="$SDK/build-tools/34.0.0"
OUT="build"
rm -rf "$OUT"; mkdir -p "$OUT/classes" "$OUT/dex" "$OUT/res"

echo "== static reliability guard == "
if grep -nE 'catch[[:space:]]*\\([^)]*\\)[[:space:]]*\\{[[:space:]]*\\}' src/main/java/com/nexo/app/MainActivity.kt; then
  echo "Empty catch block is not allowed" >&2
  exit 1
fi

echo "== unit tests =="
"$KOTLINC" src/main/java/com/nexo/app/Core.kt src/main/java/com/nexo/app/Themes.kt src/main/java/com/nexo/app/AdaptiveThemes.kt src/test/java/com/nexo/app/CoreTest.kt \
  -include-runtime -d "$OUT/core-test.jar"
"$JDK/bin/java" -jar "$OUT/core-test.jar"

echo "== compile kotlin =="
"$KOTLINC" src/main/java/com/nexo/app/Core.kt src/main/java/com/nexo/app/Themes.kt src/main/java/com/nexo/app/AdaptiveThemes.kt \
  src/main/java/com/nexo/app/MainActivity.kt \
  src/main/java/com/nexo/app/NexoDiagnostics.kt \
  src/main/java/com/nexo/app/NexoFileProvider.kt \
  -cp "$AJAR" -include-runtime -d "$OUT/classes.jar"

echo "== dex =="
cd "$OUT/classes" && "$JDK/bin/jar" xf ../classes.jar && cd ../..
"$BT/d8" --lib "$AJAR" --min-api 26 --output "$OUT/dex" \
  $(find "$OUT/classes" -name '*.class' -not -path '*/META-INF/*' | sort) \
  >"$OUT/d8.log" 2>&1 || { tail -50 "$OUT/d8.log"; exit 1; }

echo "== resources + manifest =="
"$BT/aapt2" compile --dir res -o "$OUT/res/res.zip"
"$BT/aapt2" link -o "$OUT/nexo-unsigned.apk" -I "$AJAR" \
  --manifest AndroidManifest.xml "$OUT/res/res.zip" \
  --min-sdk-version 26 --target-sdk-version 34 \
  --version-code 4 --version-name 1.1.0-ui-trial

cd "$OUT/dex" && zip -q ../nexo-unsigned.apk classes.dex && cd ../..
"$BT/zipalign" -f 4 "$OUT/nexo-unsigned.apk" "$OUT/nexo-aligned.apk"

KEYSTORE="${NEXO_KEYSTORE:-$HOME/.nexo-signing/nexo-debug.keystore}"
KEYSTORE_PASSWORD="${NEXO_KEYSTORE_PASSWORD:-}"
KEY_PASSWORD="${NEXO_KEY_PASSWORD:-$KEYSTORE_PASSWORD}"
KEY_ALIAS="${NEXO_KEY_ALIAS:-nexo-debug}"
if [ -z "$KEYSTORE_PASSWORD" ]; then
  # CI/local trial fallback: generate an ephemeral debug-only key; never commit it.
  KEYSTORE="$OUT/nexo-debug.keystore"
  KEYSTORE_PASSWORD="$(openssl rand -hex 20)"
  KEY_PASSWORD="$KEYSTORE_PASSWORD"
  KEY_ALIAS="nexo-debug"
fi
mkdir -p "$(dirname "$KEYSTORE")"
if [ ! -f "$KEYSTORE" ]; then
  "$JDK/bin/keytool" -genkeypair -keystore "$KEYSTORE" -storepass "$KEYSTORE_PASSWORD" -keypass "$KEY_PASSWORD" \
    -alias "$KEY_ALIAS" -keyalg RSA -keysize 2048 -validity 3650 \
    -dname "CN=NEXO Trial, O=Ahmed, C=EG" >/dev/null 2>&1
fi
"$BT/apksigner" sign --ks "$KEYSTORE" --ks-pass "pass:$KEYSTORE_PASSWORD" --key-pass "pass:$KEY_PASSWORD" --ks-key-alias "$KEY_ALIAS" \
  --out nexo-trial.apk "$OUT/nexo-aligned.apk"
"$BT/apksigner" verify --verbose nexo-trial.apk
"$BT/aapt2" dump badging nexo-trial.apk > "$OUT/badging.txt"
grep -E "package:|sdkVersion|targetSdkVersion|application-label:" "$OUT/badging.txt" || true
ls -lh nexo-trial.apk
sha256sum nexo-trial.apk
if [[ "$KEYSTORE" == "$OUT/nexo-debug.keystore" ]]; then rm -f "$KEYSTORE"; fi
