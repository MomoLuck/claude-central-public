import 'dart:convert';
import 'dart:io';

import 'package:central/store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  // --- fake central: answers each message with the next status code
  Future<(HttpServer, List<String>)> serve(int port, List<int> codes) async {
    final got = <String>[];
    final srv = await HttpServer.bind('127.0.0.1', port);
    srv.listen((r) async {
      if (r.uri.path.endsWith('/message')) {
        got.add(jsonDecode(await utf8.decodeStream(r))['text']);
        r.response.statusCode = codes.isEmpty ? 200 : codes.removeAt(0);
      }
      r.response.headers.contentType = ContentType.json;
      r.response.write(r.response.statusCode == 200 ? '{"ok":true}' : 'nope');
      await r.response.close();
    });
    return (srv, got);
  }

  Future<(Store, int)> offline() async {
    HttpOverrides.global = null;
    final probe = await ServerSocket.bind('127.0.0.1', 0);
    final port = probe.port;
    await probe.close();
    SharedPreferences.setMockInitialValues({'base': 'http://127.0.0.1:$port'});
    final s = Store();
    await s.load();
    s.current = 's1';
    await s.send('s1', 'eins');
    await s.send('s1', 'zwei');
    return (s, port);
  }

  test('offline messages wait and go out in order', () async {
    final (s, port) = await offline();
    expect(s.outbox.map((m) => m['text']), ['eins', 'zwei']);
    final p = await SharedPreferences.getInstance();
    expect(jsonDecode(p.getString('outbox')!).length, 2);
    final (srv, got) = await serve(port, []);
    await s.flush();
    expect(got, ['eins', 'zwei']);
    expect(s.outbox, isEmpty);
    await srv.close(force: true);
  });

  test('5xx keeps the message, 4xx drops it', () async {
    final (s, port) = await offline();
    final (srv, got) = await serve(port, [502]);
    await s.flush();
    expect(s.outbox.map((m) => m['text']), ['eins', 'zwei']);
    got.clear();
    await srv.close(force: true);
    final (srv2, got2) = await serve(port, [404]);
    await s.flush();
    expect(got2, ['eins', 'zwei']);
    expect(s.outbox, isEmpty);
    await srv2.close(force: true);
  });

  test('401 keeps unsent text as draft', () async {
    final (s, port) = await offline();
    s.saveDraft('s1', 'angefangen');
    s.token = 'x';
    final (srv, _) = await serve(port, [401]);
    await s.flush();
    expect(s.outbox, isEmpty);
    expect(s.paired, isFalse);
    expect(s.draft('s1'), 'angefangen\neins\nzwei');
    final p = await SharedPreferences.getInstance();
    expect(p.getString('outbox'), isNull);
    await srv.close(force: true);
  });
}
