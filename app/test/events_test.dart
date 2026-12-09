import 'dart:convert';
import 'dart:io';

import 'package:central/store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  // --- fake central: a session with events [lo, total), answers like centrald
  Future<(HttpServer, List<String>, void Function(int, int))> serve() async {
    HttpOverrides.global = null;
    var lo = 0, total = 0;
    final asked = <String>[];
    final srv = await HttpServer.bind('127.0.0.1', 0);
    srv.listen((r) async {
      final q = r.uri.queryParameters;
      asked.add(r.uri.query);
      int from;
      if (q['after'] != null) {
        from = int.parse(q['after']!) + 1;
      } else {
        from = total - int.parse(q['limit'] ?? '300');
      }
      from = from.clamp(lo, total);
      r.response.headers.contentType = ContentType.json;
      r.response.write(jsonEncode({
        'events': [for (var n = from; n < total; n++) {'n': n, 't': 'text', 'text': 'e$n'}],
        'total': total,
        'from': from,
        'pending': [],
        'session': {'id': 's1'},
      }));
      await r.response.close();
    });
    return (srv, asked, (int a, int b) {
      lo = a;
      total = b;
    });
  }

  test('long session keeps only the tail, no placeholder per old event', () async {
    final (srv, asked, set) = await serve();
    SharedPreferences.setMockInitialValues({'base': 'http://127.0.0.1:${srv.port}'});
    final s = Store();
    await s.load();
    set(0, 150000);
    await s.loadEvents('s1');
    expect(s.events['s1']!.length, 400);
    expect(s.evBase['s1'], 149600);
    expect(s.events['s1']!.first['n'], 149600);

    // more came in: paged on after the last n
    set(0, 150010);
    await s.loadEvents('s1');
    expect(asked.last, 'after=149999');
    expect(s.events['s1']!.length, 410);
    expect(s.events['s1']!.last['n'], 150009);

    // away for long: server no longer has what follows on -> start over from what it has
    set(160000, 160300);
    await s.loadEvents('s1');
    expect(s.evBase['s1'], 160000);
    expect(s.events['s1']!.length, 300);
    expect(s.events['s1']!.map((e) => e['n']), List.generate(300, (i) => 160000 + i));
    await srv.close(force: true);
  });

  test('short session starts at 0', () async {
    final (srv, _, set) = await serve();
    SharedPreferences.setMockInitialValues({'base': 'http://127.0.0.1:${srv.port}'});
    final s = Store();
    await s.load();
    set(0, 5);
    await s.loadEvents('s1');
    expect(s.evBase['s1'], 0);
    expect(s.events['s1']!.length, 5);
    await srv.close(force: true);
  });
}
