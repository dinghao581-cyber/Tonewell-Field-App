#!/bin/zsh
# Headless Field release and simulator checks. Uses disposable devices and internal Tonewell fixtures.
set -euo pipefail
cd "${0:A:h}/../.."
repo="$PWD"
build="${FIELD_BUILD_DIR:-$repo/field/app/build/check}"
shots="${FIELD_SHOTS_DIR:-$repo/docs/field/实现截图/F1}"
shotsF3="${FIELD_SHOTS_F3_DIR:-$repo/docs/field/实现截图/F3}"
shotsF4="${FIELD_SHOTS_F4_DIR:-$repo/docs/field/实现截图/F4}"
sample="$HOME/LRCDF/data/beauty_val/raw"
scratch=$(mktemp -d)
mkdir -p "$build" "$shots"
benchmarkRuns=${FIELD_BENCHMARK_RUNS:-3}
[[ $benchmarkRuns == <1-> ]] || { echo 'FIELD_BENCHMARK_RUNS must be positive'; exit 2; }
typeset -a devices
devices=()
cleanup() {
  local device
  for device in "${devices[@]}"; do
    xcrun simctl shutdown "$device" >/dev/null 2>&1 || true
    xcrun simctl delete "$device" >/dev/null 2>&1 || true
  done
  rm -rf "$scratch"
}
trap cleanup EXIT
trap 'exit 130' INT TERM

cryptoPython="${FIELD_CRYPTO_PYTHON:-python3}"
"$cryptoPython" -E -B "$repo/packaging/field/tfenc_open.py" --self-test
mkdir "$scratch/encryption-fixtures"
"$cryptoPython" -E -B - "$repo/docs/field/FORMAT.md" "$scratch/encryption-fixtures/vector.bin" <<'PYTHON'
import base64
from pathlib import Path
import sys
doc = Path(sys.argv[1]).read_text(encoding="utf-8")
encoded = doc.split("<!-- TFENC-V1-VECTOR -->\n```base64\n", 1)[1].split("\n```", 1)[0]
Path(sys.argv[2]).write_bytes(base64.b64decode("".join(encoded.split()), validate=True))
PYTHON
cp "$repo/packaging/field/bip39-256-vectors.json" "$scratch/encryption-fixtures/bip39.json"

/usr/bin/python3 -E -B "$repo/packaging/field/i18n_check.py" check "$repo/i18n/field/strings.json" || exit 1
xcodegen generate --quiet --spec "$repo/field/app/project.yml"
project="$repo/field/app/TonewellField.xcodeproj"
product="Build/Products/Release-iphonesimulator/TonewellField.app"
buildField() {
  local directory=$1 action=$2
  shift 2
  if ! xcodebuild -project "$project" -scheme TonewellField -configuration Release \
      -destination 'generic/platform=iOS Simulator' -derivedDataPath "$build/$directory" \
      CODE_SIGNING_ALLOWED=YES CODE_SIGN_IDENTITY=- SWIFT_OPTIMIZATION_LEVEL=-O "$@" "$action" > "$build/$directory.log" 2>&1; then
    grep -nE 'error:|BUILD FAILED' "$build/$directory.log" || tail -30 "$build/$directory.log"
    return 1
  fi
}
# 0 means verified clean, 1 means forbidden linkage, and 2 means verification failed.
checkNetwork() {
  local frameworks=$1 symbols=$2 grepStatus pattern input
  if [[ ! -f $frameworks || ! -r $frameworks || ! -s $frameworks ||
        ! -f $symbols || ! -r $symbols || ! -s $symbols ]] ||
     ! grep -E '^[[:space:]]+[^[:space:]].*compatibility version' "$frameworks" >/dev/null ||
     ! grep '[^[:space:]]' "$symbols" >/dev/null; then
    echo 'FAIL missing or unreadable network check input'
    return 2
  fi
  for pattern in 'Network\.framework/Network' 'urlsession'; do
    input=$frameworks
    [[ $pattern != urlsession ]] || input=$symbols
    if grep -inE "$pattern" "$input"; then
      echo 'FAIL release links networking'
      return 1
    else
      grepStatus=$?
      if (( grepStatus != 1 )); then
        echo 'FAIL could not inspect release linkage'
        return 2
      fi
    fi
  done
  return 0
}

buildField release build
app="$build/release/$product"
executable="$app/TonewellField"
otool -L "$executable" > "$scratch/frameworks"
# The shipped binary carries no test switches (they exist only under FIELD_TEST_HOOKS).
if strings -a "$executable" | grep -E -- '--field-(test|key-screen|self-test|encryption-test|fixture|batch|debug|store)'; then
  echo 'FAIL release binary contains test switches'; exit 1
fi
echo 'PASS release binary contains no test switches'
nm -u "$executable" > "$scratch/symbols"
checkNetwork "$scratch/frameworks" "$scratch/symbols"
printf '%s\n' '                 U _NSURLSession' > "$scratch/forbidden-symbols"
networkStatus=0
checkNetwork "$scratch/frameworks" "$scratch/forbidden-symbols" > "$build/network-self-check.log" || networkStatus=$?
if (( networkStatus != 1 )); then
  echo 'FAIL network check did not reject the injected URLSession symbol'
  exit 1
fi
echo 'PASS network check rejects an injected URLSession symbol'
python3 -E - "$app" <<'PY'
from pathlib import Path
import json
import plistlib
import sys

app = Path(sys.argv[1])
with (app / "PrivacyInfo.xcprivacy").open("rb") as manifest:
    privacy = plistlib.load(manifest)
assert privacy["NSPrivacyTracking"] is False
assert not privacy["NSPrivacyTrackingDomains"] and not privacy["NSPrivacyCollectedDataTypes"]
assert privacy["NSPrivacyAccessedAPITypes"] == [{
    "NSPrivacyAccessedAPIType": "NSPrivacyAccessedAPICategoryFileTimestamp",
    "NSPrivacyAccessedAPITypeReasons": ["C617.1"],
}]
with (app / "Info.plist").open("rb") as manifest:
    info = plistlib.load(manifest)
assert info["CFBundleIdentifier"] == "com.ding.tonewell.field"
assert info["UIDeviceFamily"] == [1, 2] and info["MinimumOSVersion"] == "27.0"
assert info["UISupportedInterfaceOrientations"] == ["UIInterfaceOrientationPortrait"]
assert set(info["UISupportedInterfaceOrientations~ipad"]) == {
    "UIInterfaceOrientationLandscapeLeft", "UIInterfaceOrientationLandscapeRight",
}
assert info.get("NSPhotoLibraryAddUsageDescription") and "NSPhotoLibraryUsageDescription" not in info
assert "NSLocalNetworkUsageDescription" not in info
assert "ITSAppUsesNonExemptEncryption" not in info
assert info.get("NSFaceIDUsageDescription")
assert info["UIFileSharingEnabled"] and info["LSSupportsOpeningDocumentsInPlace"]
assert any("com.ding.tonewell.field.tfenc" in entry["LSItemContentTypes"] for entry in info["CFBundleDocumentTypes"])
assert [p.name for p in app.rglob("*.mlmodelc")] == ["LUTNet2.mlmodelc"]
table = json.loads((app / "strings.json").read_text())
assert len(table["meta"]["languages"]) == 44, "the app bundle does not carry 44 languages"
folders = {"zh-CN": "zh-Hans", "zh-TW": "zh-Hant"}
for lang in table["meta"]["languages"]:
    text = (app / f"{folders.get(lang, lang)}.lproj/InfoPlist.strings").read_text(encoding="utf-8")
    assert "NSPhotoLibraryAddUsageDescription" in text and "NSFaceIDUsageDescription" in text, lang
assert set(info["CFBundleLocalizations"]) == {folders.get(l, l) for l in table["meta"]["languages"]}
print("PASS release linkage, privacy manifest, permissions, orientations and model inventory")
PY

buildField hooks build-for-testing 'SWIFT_ACTIVE_COMPILATION_CONDITIONS=$(inherited) FIELD_TEST_HOOKS'
hooks="$build/hooks/$product"
runtime=$(xcrun simctl list runtimes available -j | python3 -c '
import json, sys
versions = [r for r in json.load(sys.stdin)["runtimes"] if r["identifier"].startswith("com.apple.CoreSimulator.SimRuntime.iOS-") and r["isAvailable"]]
print(max(versions, key=lambda r: tuple(map(int, r["version"].split("."))))["identifier"])
')
xcrun swiftc -O "$repo/packaging/field/make_fixtures.swift" -o "$scratch/make-fixtures"
xcrun swiftc -O "$repo/packaging/field/check_capture.swift" -o "$scratch/check-capture"
mkdir "$scratch/fixtures"
"$scratch/make-fixtures" "$sample/group6.jpg" "$sample/family4.jpg" "$scratch/fixtures"
cp -L "$HOME/LRCDF/data/raw_cameras/hold_raw/1488_0.ARW" "$scratch/fixtures/input.ARW"
cp -L "$sample/family4.jpg" "$scratch/fixtures/layout.jpg"
cp "$scratch/fixtures/benchmark-48mp.heic" "$scratch/encryption-fixtures/input.heic"
bundle=com.ding.tonewell.field

runConsole() {
  SIMCTL_CHILD_NSUnbufferedIO=YES python3 - "$@" <<'PY'
import subprocess, sys
raise SystemExit(subprocess.run(["xcrun", "simctl", "launch", "--console", "--terminate-running-process", *sys.argv[1:]], timeout=180).returncode)
PY
}

failed=0
runDevice() {
  local label=$1 hardware=$2 device container fixtureDir appLog width height attempt fixture ext
  device=$(xcrun simctl create "Tonewell Field F1 $label" "com.apple.CoreSimulator.SimDeviceType.$hardware" "$runtime") || return 1
  devices+=("$device")
  xcrun simctl boot "$device" || return 1
  xcrun simctl bootstatus "$device" -b > "$build/$label-boot.log" 2>&1 || return 1
  xcrun simctl status_bar "$device" override --time '9:41' --dataNetwork wifi --wifiMode active \
    --wifiBars 3 --cellularMode active --cellularBars 4 --batteryState discharging --batteryLevel 100 || return 1
  xcrun simctl install "$device" "$hooks" || return 1
  xcrun simctl privacy "$device" grant photos-add "$bundle" || return 1
  container=$(xcrun simctl get_app_container "$device" "$bundle" data) || return 1
  if [[ $label == iPhone ]]; then
    ditto "$scratch/encryption-fixtures" "$container/tmp/field-encryption-fixtures" || return 1
    runConsole "$device" "$bundle" --field-encryption-test "$container/tmp/field-encryption-fixtures" \
      | tee "$build/$label-encryption.log" || failed=1
    if ! grep -qx 'FIELD_ENCRYPTION_PASS' "$build/$label-encryption.log"; then failed=1; fi
    if ! grep -qx 'FIELD_ENCRYPTION_FUZZ mutations=3000 garbage=2000 opened=0' "$build/$label-encryption.log"; then
      echo "FAIL $label encryption fuzzing did not run clean"; failed=1
    fi
    "$cryptoPython" -E -B - "$repo/packaging/field" "$container/Documents/Encrypted" "$build/$label-encryption.log" <<'PYTHON' || failed=1
from pathlib import Path
import hashlib
import re
import sys
sys.path.insert(0, sys.argv[1])
import tfenc_open

found = []
for path in Path(sys.argv[2]).glob("*.tfenc"):
    with path.open("rb") as stream:
        if stream.read(7) != tfenc_open.HEADER_START:
            continue
        stream.seek(0)
        words = tfenc_open.load_words()
        mnemonic = tfenc_open.entropy_to_mnemonic(bytes(range(32)), words)
        metadata, image = tfenc_open.open_independent(stream, mnemonic, "Field test 2026", words)
        assert metadata["width"] * metadata["height"] == 48_000_000
        found.append(hashlib.sha256(image).hexdigest())
expected = re.findall(r"^FIELD_ENCRYPTION_48MP .* sha256=([0-9a-f]{64})$",
                      Path(sys.argv[3]).read_text(), re.M)
assert len(expected) == 1 and found == expected, "Python does not reproduce the album bytes recovered by the app"
print("PASS Python opened the 48 MP app export and matched the SHA-256 of the album bytes")
PYTHON
  fi
  fixtureDir="$container/tmp/field-fixtures"
  ditto "$scratch/fixtures" "$fixtureDir" || return 1
  # Exercise a fresh simulator before timing fresh app processes.
  runConsole "$device" "$bundle" --field-self-test "$fixtureDir" | tee "$build/$label-self-test.log" || failed=1
  if ! grep -qx 'FIELD_SELF_TEST_PASS' "$build/$label-self-test.log"; then failed=1; fi
  # Batch: export waits until every photo was opened; covers stay with their photo; all export together.
  runConsole "$device" "$bundle" --field-batch-fixture > "$build/$label-batch.log" 2>&1 || failed=1
  for line in 'FIELD_BATCH ready=4 reviewed=1 export_enabled=0 blank_thumbnail=0$' \
              'FIELD_BATCH step=2 reviewed=2 export_enabled=0$' 'FIELD_BATCH step=3 reviewed=3 export_enabled=0$' \
              'FIELD_BATCH step=4 reviewed=4 export_enabled=1$' \
              'FIELD_BATCH reviewed=4 export_enabled=1 edits_kept=1$' 'FIELD_BATCH saved=4 ms='; do
    if ! grep -qE "$line" "$build/$label-batch.log"; then echo "FAIL $label batch: missing $line"; cat "$build/$label-batch.log" | grep FIELD_BATCH; failed=1; fi
  done
  # F3: the scene-cover and text-finder checks must have run, not merely been skipped.
  for line in 'FIELD_PASS export profile is always a system standard profile' 'FIELD_PASS scene covers: every shape kind black in render, preview, JPEG, HEIC and encrypted exports; nothing else changed' \
              'FIELD_PASS text finder proposes 12, 24 and 48 px sign lines'; do
    if ! grep -qxF "$line" "$build/$label-self-test.log"; then echo "FAIL $label missing: $line"; failed=1; fi
  done
  mkdir -p "$build/$label-audit" || return 1
  for fixture in group6 group6-full family4; do
    for ext in jpg json; do
      [[ -s "$fixtureDir/audit-$fixture.$ext" ]] || return 1
      cp "$fixtureDir/audit-$fixture.$ext" "$build/$label-audit/" || return 1
    done
    cp "$fixtureDir/$fixture-1.jpg" "$build/$label-audit/" || return 1
  done
  if [[ $label == iPhone ]]; then
    for ((attempt=1; attempt <= benchmarkRuns; attempt++)); do
      runConsole "$device" "$bundle" --field-fixture "$fixtureDir/benchmark-48mp.heic" --field-benchmark \
        | tee "$build/$label-benchmark-$attempt.log" || failed=1
    done
    runConsole "$device" "$bundle" --field-fixture "$fixtureDir/crowd-48mp.heic" --field-benchmark \
      | tee "$build/$label-crowd-benchmark.log" || failed=1
    python3 - "$build" "$benchmarkRuns" <<'PYTHON' || failed=1
from pathlib import Path
import re
import sys

directory = Path(sys.argv[1])
budgets = {
    # tap_ms is measured on display-link ticks (16.7 ms at 60 Hz): 50 ms is three refreshes, plus 2 ms timer jitter.
    "initial_ms": 1500, "detection_ms": 5000, "tone_ms": 1000, "tap_ms": 52,
    "export_jpeg_ms": 4000, "export_heic_ms": 4000, "peak_bytes": 3_000_000_000,
}
failed = False
crowd_log = (directory / "iPhone-self-test.log").read_text()
crowd_results = re.findall(
    r"FIELD_COUNTS fixture=crowd first=[0-9]+ final=([0-9]+) single=[0-9]+ cells=[0-9,]+ detection_ms=([0-9.]+)$",
    crowd_log, re.M,
)
if len(crowd_results) != 1 or not 0 < float(crowd_results[0][1]) <= budgets["detection_ms"]:
    print(f"FAIL crowd self-test timing: {crowd_results}, budget {budgets['detection_ms']}")
    failed = True
crowd_benchmark = (directory / "iPhone-crowd-benchmark.log").read_text()
crowd_import = re.findall(r"FIELD_METRIC detection_ms=([0-9.]+) first=[0-9]+ final=([0-9]+) failed=0$",
                          crowd_benchmark, re.M)
if (len(crowd_import) != 1 or len(crowd_results) != 1 or crowd_import[0][1] != crowd_results[0][0] or
        not 0 < float(crowd_import[0][0]) <= budgets["detection_ms"] or "FIELD_METRIC complete=1" not in crowd_benchmark):
    print(f"FAIL crowd editor import or export: {crowd_import}, detection budget {budgets['detection_ms']}")
    failed = True
for name in ("export_jpeg_ms", "export_heic_ms", "peak_bytes"):
    values = [float(v) for v in re.findall(rf"FIELD_METRIC {name}=([0-9.]+)", crowd_benchmark)]
    if len(values) != (2 if name == "peak_bytes" else 1) or any(v <= 0 or v > budgets[name] for v in values):
        print(f"FAIL crowd editor {name}: {values}, budget {budgets[name]}")
        failed = True
for i in range(1, int(sys.argv[2]) + 1):
    log = (directory / f"iPhone-benchmark-{i}.log").read_text()
    if "FIELD_METRIC complete=1" not in log or not re.search(r"tone_ms=[0-9.]+ applied=1", log):
        print(f"FAIL benchmark {i} did not complete with a model result")
        failed = True
    if not re.search(r"FIELD_METRIC initial_ms=[0-9.]+ scanning=1 export_enabled=0$", log, re.M):
        print(f"FAIL benchmark {i} did not show a covered frame with export disabled during the scan")
        failed = True
    if not re.search(r"FIELD_METRIC detection_ms=[0-9.]+ first=[1-9][0-9]* final=[1-9][0-9]* failed=0$", log, re.M):
        print(f"FAIL benchmark {i} did not complete both face detection passes")
        failed = True
    modes = re.findall(r"FIELD_METRIC tap_ms=[0-9.]+ mode=(\w+)", log)
    if modes != ["uncover", "cover"]:
        print(f"FAIL benchmark {i} did not measure both face toggles")
        failed = True
    for name, budget in budgets.items():
        values = [float(v) for v in re.findall(rf"FIELD_METRIC {name}=([0-9.]+)", log)]
        if len(values) != (2 if name in ("peak_bytes", "tap_ms") else 1) or any(v <= 0 or v > budget for v in values):
            print(f"FAIL benchmark {i} {name}: {values}, budget {budget}")
            failed = True
raise SystemExit(int(failed))
PYTHON
  fi

  if [[ $label == iPhone ]]; then
    if ! xcodebuild -project "$project" -scheme TonewellField -configuration Release \
        -destination "platform=iOS Simulator,id=$device" -derivedDataPath "$build/hooks" \
        -parallel-testing-enabled NO \
        -only-testing:TonewellFieldLayoutTests/FieldLayoutTests/testEncryptedLibraryOpensAfterChecksumAndClosesOnBackground \
        -only-testing:TonewellFieldLayoutTests/FieldLayoutTests/testIndependentExportAndOneTimeScreen \
        -only-testing:TonewellFieldLayoutTests/FieldLayoutTests/testKeyScreenHidesWithActiveCaptureTrait \
        test-without-building > "$build/$label-encryption-ui.log" 2>&1; then
      tail -40 "$build/$label-encryption-ui.log"
      failed=1
    fi
  fi
  if [[ $label == iPad ]]; then
    if ! xcodebuild -project "$project" -scheme TonewellField -configuration Release \
        -destination "platform=iOS Simulator,id=$device" -derivedDataPath "$build/hooks" \
        -parallel-testing-enabled NO -only-testing:TonewellFieldLayoutTests/FieldLayoutTests/testRotateIPadToLandscape \
        test-without-building > "$build/$label-orientation.log" 2>&1; then
      tail -30 "$build/$label-orientation.log"
      return 1
    fi
  fi
  appLog="$build/$label-screenshot.log"
  # XCTest can reinstall the app and move its data container. Resolve the fixture inside the app.
  runConsole "$device" "$bundle" --field-use-layout-fixture > "$appLog" 2>&1 &
  local console=$!
  screenshotReady() {
    grep -q 'FIELD_METRIC tone_ms=' "$appLog" &&
      grep -q 'FIELD_METRIC detection_ms=.* failed=0$' "$appLog"
  }
  for attempt in {1..80}; do
    if screenshotReady; then break; fi
    kill -0 "$console" 2>/dev/null || break
    sleep 0.25
  done
  if ! screenshotReady; then
    echo "FAIL $label fixture did not reach the screenshot-ready editor"
    cat "$appLog"
    return 1
  fi
  xcrun simctl io "$device" screenshot "$scratch/$label.png" || return 1
  width=$(sips -g pixelWidth "$scratch/$label.png" | awk '/pixelWidth/ {print $2}') || return 1
  height=$(sips -g pixelHeight "$scratch/$label.png" | awk '/pixelHeight/ {print $2}') || return 1
  if [[ $width != <1-> || $height != <1-> ]] ||
     [[ $label == iPhone && $width -ge $height ]] || [[ $label == iPad && $width -le $height ]]; then
    echo "FAIL $label screenshot orientation: ${width}x${height}"
    return 1
  fi
  cp "$scratch/$label.png" "$shots/$label.png" || return 1
  echo "PASS $label screenshot ${width}x${height}"
  countShields() {
    # A ready editor log may have no deactivations yet. awk emits zero in that case.
    [[ -s $appLog ]] || return 1
    awk '/^FIELD_SHIELD window_covered=1$/ { count++ } END { print count+0 }' "$appLog"
  }
  local coversBefore
  coversBefore=$(countShields) || return 1
  xcrun simctl launch "$device" com.apple.Preferences || return 1
  local coversAfter
  for attempt in {1..24}; do
    coversAfter=$(countShields) || return 1
    if (( coversAfter > coversBefore )); then break; fi
    sleep 0.25
  done
  xcrun simctl terminate "$device" "$bundle" >/dev/null 2>&1 || true
  wait "$console" || true
  if (( coversAfter <= coversBefore )); then
    echo "FAIL $label did not report a full-window shield after leaving the editor"
    return 1
  fi
  echo "PASS $label app deactivation installed the opaque window shield"

  # F3 tool group with a few covers drawn.
  local demoLog="$build/$label-cover-demo.log"
  runConsole "$device" "$bundle" --field-use-layout-fixture --field-cover-demo > "$demoLog" 2>&1 &
  local demo=$!
  for attempt in {1..120}; do
    if grep -q '^FIELD_COVER_DEMO shapes=5$' "$demoLog"; then break; fi
    kill -0 "$demo" 2>/dev/null || break
    sleep 0.25
  done
  if ! grep -q '^FIELD_COVER_DEMO shapes=5$' "$demoLog"; then
    echo "FAIL $label cover demo did not draw its shapes"
    cat "$demoLog"
    xcrun simctl terminate "$device" "$bundle" >/dev/null 2>&1 || true
    return 1
  fi
  sleep 2
  mkdir -p "$shotsF3" || return 1
  xcrun simctl io "$device" screenshot "$shotsF3/$label.png" || return 1
  xcrun simctl terminate "$device" "$bundle" >/dev/null 2>&1 || true
  wait "$demo" || true
  echo "PASS $label cover tools screenshot"

  # F4: right-to-left and long-text languages. The photo and its covers must not mirror.
  local languages=(ar he)
  [[ $label == iPhone ]] && languages+=(de ta my)
  for lang in $languages; do
    local langLog="$build/$label-$lang.log"
    runConsole "$device" "$bundle" --field-use-layout-fixture --field-cover-demo -AppleLanguages "($lang)" > "$langLog" 2>&1 &
    local langRun=$!
    for attempt in {1..120}; do
      if grep -q '^FIELD_COVER_DEMO shapes=5$' "$langLog"; then break; fi
      kill -0 "$langRun" 2>/dev/null || break
      sleep 0.25
    done
    if ! grep -q '^FIELD_COVER_DEMO shapes=5$' "$langLog"; then
      echo "FAIL $label $lang cover demo did not start"
      xcrun simctl terminate "$device" "$bundle" >/dev/null 2>&1 || true
      return 1
    fi
    sleep 2
    mkdir -p "$shotsF4" || return 1
    xcrun simctl io "$device" screenshot "$shotsF4/$label-$lang.png" || return 1
    xcrun simctl terminate "$device" "$bundle" >/dev/null 2>&1 || true
    wait "$langRun" || true
    echo "PASS $label $lang screenshot"
  done

  if [[ $label == iPad ]]; then
    local marker="$scratch/native-screenshot-start" cameraRoll="${container%/Containers/Data/Application/*}/Media/DCIM"
    local nativeShot
    touch "$marker" || return 1
    if ! xcodebuild -project "$project" -scheme TonewellField -configuration Release \
        -destination "platform=iOS Simulator,id=$device" -derivedDataPath "$build/hooks" \
        -parallel-testing-enabled NO -only-testing:TonewellFieldLayoutTests/FieldLayoutTests/testIPadNativeKeyScreenshot \
        test-without-building > "$build/$label-native-screenshot.log" 2>&1; then
      tail -35 "$build/$label-native-screenshot.log"
      return 1
    fi
    for attempt in {1..120}; do
      nativeShot=$(find "$cameraRoll" -type f -name 'IMG_*.PNG' -newer "$marker" -print) || return 1
      if [[ -s $nativeShot ]]; then break; fi
      sleep 0.25
    done
    [[ -s $nativeShot ]] || { echo 'FAIL simulated iPad did not save a system screenshot'; return 1; }
    "$scratch/check-capture" "$nativeShot" || return 1
    cp "$nativeShot" "$build/$label-key-screen-system.png" || return 1
  fi
  xcrun simctl shutdown "$device" || return 1
}

runDevice iPhone iPhone-17-Pro || failed=1
runDevice iPad iPad-Pro-11-inch-M5-12GB || failed=1
if [[ $failed -ne 0 ]]; then
  echo "FAIL Field simulator checks; logs in $build"
  exit 1
fi
echo "PASS Field simulator checks; logs in $build"
