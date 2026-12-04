#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
: "${ANDROID_HOME:?Set ANDROID_HOME to the Android SDK path}"
: "${JAVA_HOME:?Set JAVA_HOME to a JDK 17 installation}"
export PATH="$JAVA_HOME/bin:$PATH"
tools="$ANDROID_HOME/build-tools/35.0.1"
platform="$ANDROID_HOME/platforms/android-35/android.jar"
mkdir -p build/{deps,classes,dex}

fetch() {
    local path="$1" url="$2" checksum="$3"
    if [[ ! -f "$path" ]]; then
        curl -fsSL --retry 2 "https://repo.maven.apache.org/maven2/$url" -o "$path.tmp"
        mv "$path.tmp" "$path"
    fi
    printf '%s  %s\n' "$checksum" "$path" | shasum -a 256 -c -
}

fetch build/deps/websocket.jar org/java-websocket/Java-WebSocket/1.6.0/Java-WebSocket-1.6.0.jar eae29213e4f16515639c28957200f011b3967fffcada1962cf0255d24919c22f
fetch build/deps/slf4j.jar org/slf4j/slf4j-api/2.0.13/slf4j-api-2.0.13.jar e7c2a48e8515ba1f49fa637d57b4e2f590b3f5bd97407ac699c3aa5efb1204a9

"$tools/aapt2" compile --dir res -o build/res.zip
mkdir -p build/generated
"$tools/aapt2" link --manifest AndroidManifest.xml -I "$platform" --java build/generated -A licenses -A assets -o build/base.apk build/res.zip
javac --release 8 -encoding UTF-8 -cp "$platform:build/deps/websocket.jar:build/deps/slf4j.jar" -d build/classes src/com/lancast/receiver/*.java build/generated/com/lancast/receiver/R.java
jar cf build/classes.jar -C build/classes .
"$tools/d8" --release --min-api 26 --lib "$platform" --output build/dex build/classes.jar build/deps/websocket.jar build/deps/slf4j.jar
zip -j -q build/base.apk build/dex/classes.dex
"$tools/zipalign" -f 4 build/base.apk build/aligned.apk

umask 077
key="${LANCAST_KEYSTORE:-build/local-preview.p12}"
if [[ -z "${LANCAST_KEYSTORE:-}" ]]; then
    export LANCAST_KEY_PASSWORD=android
    if [[ ! -f "$key" ]]; then
        keytool -genkeypair -noprompt -keystore "$key" -storepass:env LANCAST_KEY_PASSWORD -alias lancast -keyalg RSA -keysize 3072 -validity 10000 -dname 'CN=LanCast Android Local Preview'
    fi
fi
: "${LANCAST_KEY_PASSWORD:?Set LANCAST_KEY_PASSWORD for your keystore}"
"$tools/apksigner" sign --ks "$key" --ks-key-alias lancast --ks-pass env:LANCAST_KEY_PASSWORD --out build/LanCast-Android.apk build/aligned.apk
"$tools/apksigner" verify --verbose build/LanCast-Android.apk
