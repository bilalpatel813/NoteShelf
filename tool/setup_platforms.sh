#!/usr/bin/env bash
# Generate the Android (and optionally Windows) runner and apply NoteShelf's
# customisations: SAF plugin + MainActivity, compileSdk 36, optional signing.
#
# The repo does not commit android/ or windows/; CI and local builds generate
# them with this script. It is safe to re-run:
#   * a platform folder that already exists is not regenerated;
#   * MainActivity.kt is only written if it does not already register SafPlugin;
#   * the Gradle patch is idempotent.
#
# Usage: tool/setup_platforms.sh [platforms]      (default: android)
#   e.g. tool/setup_platforms.sh android,windows
#
# Needs: flutter and python3 on PATH. Signing secrets are read from the
# environment only (ANDROID_KEYSTORE_BASE64 / _PASSWORD, ANDROID_KEY_ALIAS /
# _PASSWORD) and are never printed or committed.
set -euo pipefail
cd "$(dirname "$0")/.."

PLATFORMS="${1:-android}"
PROJECT_NAME="booknotes"
ORG="com.booknotes"

for tool in flutter python3; do
  command -v "$tool" >/dev/null 2>&1 || { echo "error: '$tool' not found on PATH" >&2; exit 1; }
done
[[ -f pubspec.yaml ]] || { echo "error: pubspec.yaml not found (run from the repo)" >&2; exit 1; }
grep -q "^name: ${PROJECT_NAME}\$" pubspec.yaml || {
  echo "error: pubspec name is not '${PROJECT_NAME}'; the SAF package would not match" >&2; exit 1; }

# Only generate platforms whose runner folder is missing.
missing=()
IFS=',' read -ra wanted <<< "$PLATFORMS"
for p in "${wanted[@]}"; do
  [[ -d "$p" ]] || missing+=("$p")
done
had_widget_test=false
[[ -f test/widget_test.dart ]] && had_widget_test=true
if (( ${#missing[@]} > 0 )); then
  flutter create --platforms="$(IFS=,; echo "${missing[*]}")" --project-name "$PROJECT_NAME" --org "$ORG" .
else
  echo "Platform folders already exist (${PLATFORMS}); not regenerating."
fi
# `flutter create` adds a stock counter test that does not match this app.
if [[ "$had_widget_test" == false && -f test/widget_test.dart ]]; then
  rm test/widget_test.dart
fi

if [[ " ${wanted[*]} " != *" android "* ]]; then
  echo "Platforms ready."
  exit 0
fi

# Install NoteShelf SAF plugin (kept in android_native/, never overwritten there).
KT_DIR=android/app/src/main/kotlin/com/booknotes/booknotes
[[ -f android_native/SafPlugin.kt ]] || { echo "error: android_native/SafPlugin.kt missing" >&2; exit 1; }
mkdir -p "$KT_DIR"
cp android_native/SafPlugin.kt "$KT_DIR/SafPlugin.kt"

if ! grep -qs "SafPlugin" "$KT_DIR/MainActivity.kt"; then
cat > "$KT_DIR/MainActivity.kt" <<'KT'
package com.booknotes.booknotes

import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine

class MainActivity : FlutterActivity() {
    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        flutterEngine.plugins.add(SafPlugin())
    }
}
KT
fi

# Configure Android compile SDK and release signing.
python3 - <<'PY'
from pathlib import Path
import re

gradle = next(
    (p for p in (
        Path("android/app/build.gradle.kts"),
        Path("android/app/build.gradle"),
    ) if p.exists()),
    None,
)

if gradle is None:
    raise SystemExit("Android Gradle file not found")

kts = gradle.suffix == ".kts"
s = gradle.read_text()

# Require Android API 36.
if kts:
    pattern = r"(?m)^(\s*)compileSdk(?:Version)?\s*=.*$"
    replacement = r"\g<1>compileSdk = 36"
else:
    pattern = r"(?m)^(\s*)compileSdk(?:Version)?\s+.*$"
    replacement = r"\g<1>compileSdkVersion 36"

s, count = re.subn(pattern, replacement, s, count=1)

if count != 1:
    raise SystemExit("Could not update compileSdk declaration")

# Add signing configuration only once.
if "NOTE_SHELF_SIGNING_CONFIG" not in s:
    if kts:
        imports = """import java.util.Properties
import java.io.FileInputStream

"""
        if "import java.util.Properties" not in s:
            s = imports + s

        config = """// NOTE_SHELF_SIGNING_CONFIG
val keystoreProps = Properties().apply {
    val f = rootProject.file("key.properties")
    if (f.exists()) load(FileInputStream(f))
}

"""
        s = s.replace("android {", config + "android {", 1)

        signing = """signingConfigs {
        create("release") {
            if (keystoreProps.isNotEmpty()) {
                keyAlias = keystoreProps["keyAlias"] as String
                keyPassword = keystoreProps["keyPassword"] as String
                storeFile = file(keystoreProps["storeFile"] as String)
                storePassword = keystoreProps["storePassword"] as String
            }
        }
    }
    """

        s = s.replace("buildTypes {", signing + "buildTypes {", 1)

        s = s.replace(
            'signingConfig = signingConfigs.getByName("debug")',
            'signingConfig = if (keystoreProps.isNotEmpty()) '
            'signingConfigs.getByName("release") '
            'else signingConfigs.getByName("debug")'
        )
    else:
        config = """// NOTE_SHELF_SIGNING_CONFIG
def keystoreProps = new Properties()
def keystoreFile = rootProject.file("key.properties")
if (keystoreFile.exists()) {
    keystoreProps.load(new FileInputStream(keystoreFile))
}

"""
        s = s.replace("android {", config + "android {", 1)

        signing = """signingConfigs {
        release {
            if (!keystoreProps.isEmpty()) {
                keyAlias keystoreProps["keyAlias"]
                keyPassword keystoreProps["keyPassword"]
                storeFile file(keystoreProps["storeFile"])
                storePassword keystoreProps["storePassword"]
            }
        }
    }
    """

        s = s.replace("buildTypes {", signing + "buildTypes {", 1)

        s = re.sub(
            r"signingConfig\s+signingConfigs\.debug",
            'signingConfig keystoreProps.isEmpty() '
            '? signingConfigs.debug : signingConfigs.release',
            s,
        )

gradle.write_text(s)
print(f"Configured {gradle}: compileSdk 36 and signing")
PY

# Configure release signing only when all secrets are provided.
if [[ -n "${ANDROID_KEYSTORE_BASE64:-}" ]]; then
    : "${ANDROID_KEYSTORE_PASSWORD:?Missing keystore password}"
    : "${ANDROID_KEY_ALIAS:?Missing key alias}"
    : "${ANDROID_KEY_PASSWORD:?Missing key password}"

    echo "$ANDROID_KEYSTORE_BASE64" | base64 -d > android/app/release.jks

    cat > android/key.properties <<PROPS
storePassword=${ANDROID_KEYSTORE_PASSWORD}
keyPassword=${ANDROID_KEY_PASSWORD}
keyAlias=${ANDROID_KEY_ALIAS}
storeFile=release.jks
PROPS
fi

echo "Platforms ready."