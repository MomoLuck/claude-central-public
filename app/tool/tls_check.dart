// checks pairing + pinned http + pinned websocket against a tls centrald
// ignore_for_file: avoid_print
import 'dart:convert';

import 'package:central/net_io.dart' as net;

Future<void> main(List<String> a) async {
  final base = a[0], code = a[1];
  var c = net.makeClient('', tofu: true);
  final r = await c.post(Uri.parse('$base/api/pair'), headers: {'content-type': 'application/json'}, body: jsonEncode({'code': code, 'name': 'dart-check'}));
  final token = jsonDecode(r.body)['token'] as String;
  final pin = net.seenFp;
  print('paired ${r.statusCode}, pin ${pin.substring(0, 16)}');
  c = net.makeClient(pin);
  final s = await c.get(Uri.parse('$base/api/sessions'), headers: {'authorization': 'Bearer $token'});
  print('pinned http ${s.statusCode}');
  final ws = net.makeSocket(Uri.parse('${base.replaceFirst('http', 'ws')}/api/ws'), pin, token);
  await ws.ready;
  print('pinned ws open');
  await ws.sink.close();
  try {
    await net.makeClient('00${pin.substring(2)}').get(Uri.parse('$base/api/sessions'), headers: {'authorization': 'Bearer $token'});
    print('WRONG PIN ACCEPTED');
  } catch (e) {
    print('wrong pin refused: ${e.runtimeType}');
  }
  try {
    final w = net.makeSocket(Uri.parse('${base.replaceFirst('http', 'ws')}/api/ws'), '00${pin.substring(2)}', token);
    await w.ready;
    print('WRONG PIN WS ACCEPTED');
  } catch (e) {
    print('wrong pin ws refused: ${e.runtimeType}');
  }
  // --- the check device goes again, no 'dart-check' left in the device list
  final me = (jsonDecode((await c.get(Uri.parse('$base/api/devices'), headers: {'authorization': 'Bearer $token'})).body) as List).firstWhere((d) => d['me'] == true, orElse: () => null);
  if (me != null) await c.delete(Uri.parse('$base/api/devices/${Uri.encodeComponent('${me['id']}')}'), headers: {'authorization': 'Bearer $token'});
  print('check device removed');
}
