import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

// --- android only: background watcher, openvpn connect, notification taps
const _ch = MethodChannel('central/native');

bool get hasNative => !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

Future<T?> _call<T>(String m, [Object? args]) async {
  if (!hasNative) return null;
  try {
    return await _ch.invokeMethod<T>(m, args);
  } catch (_) {
    return null;
  }
}

Future<void> watch(String base, String token, String pin) => _call('watch', {'base': base, 'token': token, 'pin': pin});
Future<void> unwatch() => _call('unwatch');
Future<void> permit() => _call('permit');
Future<bool> vpn(String id) async => await _call<bool>('vpn', {'id': id}) ?? false;
Future<String?> takeSid() => _call<String>('takeSid');
Future<bool> clipHasImage() async => await _call<bool>('clipHasImage') ?? false;
Future<(String, Uint8List)?> clipImage() async {
  final m = await _call<Map>('clipImage');
  return m == null ? null : ('${m['mime']}', m['data'] as Uint8List);
}

void onOpen(void Function(String sid) f) {
  if (!hasNative) return;
  _ch.setMethodCallHandler((c) async {
    if (c.method == 'open' && c.arguments is String) f(c.arguments as String);
  });
}
