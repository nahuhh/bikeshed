# Building

Needs the [Flutter SDK](https://flutter.dev/docs/get-started/install), in the
version `pubspec.yaml` names, with the Android toolchain (`flutter doctor`
should be clean).

The build also compiles Tor from the submodules under `android/tor/` (Tor,
OpenSSL, libevent), which needs autotools, Perl and pkg-config:

```bash
sudo apt install autoconf automake libtool make perl pkg-config
```

Fetch the Tor sources:

```bash
git submodule update --init android/tor
```

Gradle recompiles Tor only when a submodule pin, `android/tor/build.sh`, the
NDK, `minSdk` or the ABIs change, or after `flutter clean`.

Fetch the dependencies:

```bash
flutter pub get
```

Build the release APK for both ARM ABIs:

```bash
flutter build apk --release
```

Or for arm64 only, which is quicker:

```bash
flutter build apk --release --target-platform android-arm64
```

The APK lands in `build/app/outputs/flutter-apk/app-release.apk`, signed with
the debug key. To install it on a connected device:

```bash
flutter install
```

Don't regenerate `android/` with `flutter create`: the scaffold is committed
with edits a fresh template would drop. The APK is built for ARM only
(`arm64-v8a`, `armeabi-v7a`), so it won't install on x86 emulators.
`--target-platform android-arm64` narrows it, and the native builds, to arm64.

## Icons

The launcher and status bar icons are generated from `assets/icon/`.

Launcher icon:

```bash
rsvg-convert -w 1024 -h 1024 assets/icon/app_icon.svg -o assets/icon/app_icon.png
dart run flutter_launcher_icons
```

Status bar icon, one PNG per density:

```bash
for d in "mdpi 24" "hdpi 36" "xhdpi 48" "xxhdpi 72" "xxxhdpi 96"; do
  set -- $d
  rsvg-convert -w "$2" -h "$2" assets/icon/notification_icon.svg \
    -o "android/app/src/main/res/drawable-$1/ic_stat_swap.png"
done
```

## Desktop

Linux and macOS run the same code; `flutter create` adds the missing platform
directory.

Dependencies on Debian / Ubuntu:

```bash
sudo apt-get install -y clang cmake ninja-build pkg-config libgtk-3-dev \
                        liblzma-dev libstdc++-12-dev libsecret-1-dev
```

Or on Arch:

```bash
sudo pacman -S --needed clang cmake ninja pkgconf gtk3 libsecret
```

Then add the platform directory and run:

```bash
flutter create --platforms=linux .
flutter run -d linux
```

On macOS, add `keychain-access-groups` to both entitlements files, allow
`com.apple.security.network.client` in the release entitlements, and add an
`NSAppTransportSecurity` exception to `Info.plist` for plain-HTTP nodes.
