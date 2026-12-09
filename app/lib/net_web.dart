import 'dart:js_interop';
import 'dart:js_interop_unsafe';

import 'package:http/http.dart' as http;
import 'package:web/web.dart' as web;
import 'package:web_socket_channel/web_socket_channel.dart';

String seenFp = '';

http.Client makeClient(String pin, {bool tofu = false}) => http.Client();

// --- browsers can't set headers on a websocket, token goes in the query
WebSocketChannel makeSocket(Uri u, String pin, String token) => WebSocketChannel.connect(u.replace(queryParameters: {...u.queryParameters, 'token': token}));

String defaultBase() => Uri.base.origin;

// the browser checks certs itself and says nothing about why
bool certError(Object e) => false;

// --- phone by user agent; a battery that isn't full on the cable = laptop (a desktop reports full + charging)
Future<String> deviceForm() async {
  final nav = web.window.navigator;
  if (RegExp('Android|iPhone|iPad|Mobile').hasMatch(nav.userAgent)) return 'phone';
  try {
    if ((nav as JSObject).has('getBattery')) {
      final b = await nav.getBattery().toDart;
      if (!b.charging || b.level < 1) return 'laptop';
    }
  } catch (_) {}
  return 'pc';
}
