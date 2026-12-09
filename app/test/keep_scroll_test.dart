import 'package:central/main.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

// --- reading further up while the bottom changes: the row on screen stays where it is
class _Rows extends StatefulWidget {
  final KeepController c;
  const _Rows(this.c, {super.key});
  @override
  State<_Rows> createState() => RowsState();
}

class RowsState extends State<_Rows> {
  // index 0 = bottom (list is reversed), value = row height
  List<(String, double)> rows = [for (var i = 0; i < 400; i++) ('r$i', 20.0 + (i * 37) % 90)];
  double live = 30;
  String last = '';

  void change(void Function() f) => setState(f);

  @override
  Widget build(BuildContext context) {
    final sig = '${rows.length}:$live:${rows.first.$1}';
    if (sig != last && widget.c.hasClients && widget.c.position.pixels > 24) (widget.c.position as KeepPosition).stay();
    last = sig;
    final at = {for (final (i, r) in rows.indexed) r.$1: i};
    return ListView.builder(
      controller: widget.c,
      reverse: true,
      padding: const EdgeInsets.fromLTRB(12, 12, 12, 8),
      itemCount: rows.length + 1,
      itemBuilder: (_, i) => i == 0
          ? SizedBox(height: live)
          : SizedBox(key: ValueKey(rows[i - 1].$1), height: rows[i - 1].$2, child: Text(rows[i - 1].$1)),
      findChildIndexCallback: (k) {
        final i = k is ValueKey ? at[k.value] : null;
        return i == null ? null : i + 1;
      },
    );
  }
}

void main() {
  Future<(KeepController, RowsState)> setup(WidgetTester t) async {
    final c = KeepController();
    final k = GlobalKey<RowsState>();
    await t.pumpWidget(MaterialApp(home: Scaffold(body: SizedBox(height: 600, child: _Rows(c, key: k)))));
    c.jumpTo(6000);
    await t.pump();
    return (c, k.currentState!);
  }

  double y(String key) => tester_.getTopLeft(find.byKey(ValueKey(key))).dy;

  testWidgets('streamed text at the bottom grows', (t) async {
    tester_ = t;
    final (_, s) = await setup(t);
    final row = find.byType(Text).evaluate().map((e) => ((e.widget as Text).data!)).first;
    final before = y(row);
    for (var i = 0; i < 20; i++) {
      s.change(() => s.live += 40);
      await t.pump();
    }
    expect(y(row), closeTo(before, 0.5));
  });

  testWidgets('new rows come in at the bottom', (t) async {
    tester_ = t;
    final (_, s) = await setup(t);
    final row = find.byType(Text).evaluate().map((e) => ((e.widget as Text).data!)).first;
    final before = y(row);
    for (var i = 0; i < 10; i++) {
      s.change(() => s.rows.insert(0, ('n$i', 55)));
      await t.pump();
    }
    expect(y(row), closeTo(before, 0.5));
  });

  testWidgets('finished turn folds rows into one', (t) async {
    tester_ = t;
    final (_, s) = await setup(t);
    final row = find.byType(Text).evaluate().map((e) => ((e.widget as Text).data!)).first;
    final before = y(row);
    s.change(() => s.rows.replaceRange(0, 8, [('g1', 24)]));
    await t.pump();
    expect(y(row), closeTo(before, 0.5));
  });

  testWidgets('just above the bottom while text streams', (t) async {
    tester_ = t;
    final (c, s) = await setup(t);
    c.jumpTo(150);
    await t.pump();
    final row = find.byType(Text).evaluate().map((e) => ((e.widget as Text).data!)).last;
    final before = y(row);
    for (var i = 0; i < 20; i++) {
      s.change(() => s.live += 13);
      await t.pump();
    }
    expect(y(row), closeTo(before, 0.5));
  });

  testWidgets('at the bottom it still follows', (t) async {
    tester_ = t;
    final c = KeepController();
    final k = GlobalKey<RowsState>();
    await t.pumpWidget(MaterialApp(home: Scaffold(body: SizedBox(height: 600, child: _Rows(c, key: k)))));
    k.currentState!.change(() => k.currentState!.rows.insert(0, ('n', 55)));
    await t.pump();
    expect(c.position.pixels, 0);
    expect(find.text('n'), findsOneWidget);
  });
}

late WidgetTester tester_;
