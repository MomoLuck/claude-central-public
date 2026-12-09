# central (app)

Flutter-App fuer claude-central: Android-APK und Web (centrald liefert `build/web` unter `<data>/web` aus).

- bauen: `flutter build web --release` bzw. `flutter build apk --release --target-platform android-arm64`
  (Version setzt die CI aus Cargo.toml per `--build-name`)
- pruefen: `flutter analyze --fatal-infos && flutter test` (laeuft auch in der CI vor dem Build)
- Zertifikat: beim Koppeln wird der SHA-256 des selbstsignierten Zertifikats gemerkt (TOFU), danach nur noch
  dieser Pin (Dart-Client, WebView, Android-Watcher)
- `dart run tool/tls_check.dart https://<central>:7878 <pair-code>`: koppelt testweise, prueft Pin fuer
  http + websocket, entfernt das Testgeraet wieder
