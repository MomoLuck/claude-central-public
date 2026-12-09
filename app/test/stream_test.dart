import 'package:central/main.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

// --- streamed text no longer goes through the whole app, the open session must still show it
void main() {
  testWidgets('streamed text shows in the open session', (t) async {
    SharedPreferences.setMockInitialValues({});
    await t.runAsync(() => store.load());
    store.sessions = [
      {'id': 's1', 'name': 'demo', 'status': 'running', 'mode': 'default', 'model': 'claude-opus-5-5', 'ctx': 12, 'pending': 0},
    ];
    store.current = 's1';
    store.events['s1'] = [
      {'n': 0, 't': 'user', 'text': 'hallo', 'ts': 0},
    ];
    await t.pumpWidget(MaterialApp(theme: theme(C.dark, Brightness.dark), home: const Scaffold(body: SessionView())));
    await t.pump();
    expect(find.textContaining('KAKTUS', findRichText: true), findsNothing);
    store.deltas['s1'] = 'KAKTUS kommt';
    store.streamed.value++;
    await t.pump();
    expect(find.textContaining('KAKTUS', findRichText: true), findsOneWidget);
    await t.pumpWidget(const SizedBox());
  });
}
