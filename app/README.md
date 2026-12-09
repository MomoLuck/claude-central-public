# central (app)

Flutter app for claude-central: Android APK and web (centrald serves `build/web` from `<data>/web`).

- build: `flutter build web --release` or `flutter build apk --release --target-platform android-arm64`
  (CI sets the version from `Cargo.toml` via `--build-name`)
- check: `flutter analyze --fatal-infos && flutter test` (CI runs this before every build too)
- certificate: pairing remembers the SHA-256 of the server's self-signed certificate (TOFU), after that only
  this pin is accepted (Dart client, WebView, Android watcher)
- `dart run tool/tls_check.dart https://<central>:7878 <pair-code>`: pairs a test device, checks the pin for
  http + websocket, removes the test device again
