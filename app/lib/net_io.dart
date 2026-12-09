import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';
import 'package:web_socket_channel/io.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

String seenFp = '';

// --- self-signed cert: pinned, trust on first use only while pairing.
// no pin = central had a normal valid cert, then only valid ones pass
HttpClient _hc(String pin, {bool tofu = false}) {
  final c = HttpClient()..connectionTimeout = const Duration(seconds: 6);
  c.badCertificateCallback = (cert, host, port) {
    final fp = sha256.convert(cert.der).toString();
    if (tofu) seenFp = fp;
    return tofu || (pin.isNotEmpty && fp == pin);
  };
  return c;
}

http.Client makeClient(String pin, {bool tofu = false}) {
  if (tofu) seenFp = '';
  return IOClient(_hc(pin, tofu: tofu));
}

// --- token as header, so it never shows up in urls, errors or logs
WebSocketChannel makeSocket(Uri u, String pin, String token) =>
    IOWebSocketChannel.connect(u, headers: {'authorization': 'Bearer $token'}, customClient: _hc(pin), pingInterval: const Duration(seconds: 20));

String defaultBase() => '';

// --- pin didn't match (or no valid cert): not the same as central being away
bool certError(Object e) => e is TlsException;

// --- phone by platform, a linux box with a battery = laptop
Future<String> deviceForm() async {
  if (Platform.isAndroid || Platform.isIOS) return 'phone';
  try {
    if (Platform.isLinux && Directory('/sys/class/power_supply').listSync().any((e) => e.path.split('/').last.startsWith('BAT'))) return 'laptop';
  } catch (_) {}
  return 'pc';
}
