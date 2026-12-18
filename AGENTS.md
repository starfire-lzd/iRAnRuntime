# Repository Guidelines

## Project Structure & Module Organization

AndroidRuntime runs iOS guest programs on an Android host through ikernel. Gradle contains one module, `:app`.

- `app/src/main/java/` contains Android activities and service bridges. `app/src/main/cpp/kernel/` contains ikernel.
- `guest/` contains native guest services for lifecycle, scenes, rendering, location, DNS, and trust. Consult each component’s README before changing its interfaces.
- `tools/` contains firmware preparation, IPA staging, and GPU integration tools. `scripts/` provides build and device entry points.
- `tests/` contains Python host tests, C/Objective-C guest probes, and ABI comparisons.
- `local/` holds private firmware, IPAs, and GPU binaries. `build/` holds generated artifacts and device evidence.

## Build, Test, and Development Commands

Build on macOS with JDK 17, Android SDK 35, NDK `30.0.16248370`, and Xcode with the iPhoneOS SDK. Set `sdk.dir` in `local.properties` or export `ANDROID_HOME`.

```sh
./gradlew :app:assembleDebug
scripts/build-fwprep.sh host
scripts/build-fwprep.sh android
python3 -m unittest discover -s tests/ikernel -p 'test_*.py'
tests/abi/check.sh xnu
tests/abi/check.sh build
```

Gradle builds the APK, kernel, and bundled guest services. Firmware tools require Go and cgo. ABI commands compare macOS observations and build signed guest probes respectively.

Install `app/build/outputs/apk/debug/app-debug.apk`, then run `ANDROID_SERIAL=DEVICE scripts/run-amap.sh` with the local inputs documented in README.md. Run only one instance of this entry point at a time.

## Coding Style & Naming Conventions

Follow surrounding code for indentation and brace placement. Java and Python generally use four spaces. Preserve existing SPDX headers. Use Java class names in PascalCase, Python tests named `test_*.py`, and descriptive hyphenated shell script names. Keep Android, kernel, and guest responsibilities in their existing directories. No repository-wide formatter is configured.

## Testing Guidelines

Host tests use Python `unittest`. Add focused regression coverage for changed behavior. Use ABI comparisons for kernel semantics and device probes for guest integration. Before running a check, identify the failure it can detect and the action a failure would require. Report compilation, installation, rendering, and touch validation separately. No numeric coverage threshold is defined.

## Commit & Pull Request Guidelines

Existing commits use concise Chinese summaries describing the delivered change. Keep commits focused and stage explicit paths. Pull requests should explain behavior, validation, and known limitations. Include screenshots or log excerpts for visible device changes and link relevant issues when available. Never commit firmware, Apple libraries, keys, local configuration, or generated device artifacts.
