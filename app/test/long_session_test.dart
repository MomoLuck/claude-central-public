import 'package:central/main.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

// --- a long session only holds its tail (evBase), the transcript still shows it
void main() {
  testWidgets('tail of a long session renders', (t) async {
    SharedPreferences.setMockInitialValues({});
    await t.runAsync(() => store.load());
    store.sessions = [
      {'id': 's1', 'name': 'demo', 'status': 'idle', 'mode': 'default', 'model': 'claude-opus-5-5', 'ctx': 12, 'pending': 0},
    ];
    store.current = 's1';
    store.evBase['s1'] = 149600;
    store.events['s1'] = [
      {'n': 149600, 't': 'user', 'text': 'alte frage', 'ts': 0},
      {'n': 149601, 't': 'tool', 'id': 'x', 'name': 'Bash', 'input': {'command': 'ls'}, 'ts': 0},
      {'n': 149602, 't': 'result', 'id': 'x', 'ok': true, 'text': 'a b', 'ts': 0},
      {'n': 149603, 't': 'user', 'text': 'nachgereicht', 'queued': true, 'ts': 0},
      {'n': 149604, 't': 'dequeue', 'q': 149603, 'ts': 0},
      {'n': 149605, 't': 'text', 'text': 'antwort am ende', 'ts': 0},
      {'n': 149606, 't': 'done', 'ok': true, 'ts': 0},
    ];
    await t.pumpWidget(MaterialApp(theme: theme(C.dark, Brightness.dark), home: const Scaffold(body: SessionView())));
    await t.pump(const Duration(milliseconds: 300));
    expect(find.textContaining('alte frage', findRichText: true), findsWidgets);
    expect(find.textContaining('nachgereicht', findRichText: true), findsWidgets);
    expect(find.textContaining('antwort am ende', findRichText: true), findsWidgets);
    expect(queued(store.log), isEmpty);
    await t.pumpWidget(const SizedBox());
  });
}
