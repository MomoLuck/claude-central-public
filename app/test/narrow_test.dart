import 'package:central/main.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

// --- wide window: the wheel in the empty margin scrolls the centered list
void main() {
  testWidgets('wheel in the margin scrolls', (t) async {
    t.view.physicalSize = const Size(1400, 800);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    final c = ScrollController();
    await t.pumpWidget(MaterialApp(home: Scaffold(body: narrow(ListView(controller: c, children: [for (var i = 0; i < 100; i++) SizedBox(height: 40, child: Text('$i'))])))));
    final g = TestPointer(1, PointerDeviceKind.mouse);
    await t.sendEventToBinding(g.hover(const Offset(1380, 400)));
    await t.sendEventToBinding(g.scroll(const Offset(0, 120)));
    await t.pump();
    expect(c.offset, 120);
    // over the list: scrolled once, not twice
    await t.sendEventToBinding(g.hover(const Offset(700, 400)));
    await t.sendEventToBinding(g.scroll(const Offset(0, 80)));
    await t.pump();
    expect(c.offset, 200);
    // reversed list (session view) goes the same way as the list itself
    final r = ScrollController();
    await t.pumpWidget(MaterialApp(home: Scaffold(body: narrow(max: 920, Column(children: [Expanded(child: ListView(reverse: true, controller: r, children: [for (var i = 0; i < 100; i++) SizedBox(height: 40, child: Text('$i'))]))])))));
    await t.sendEventToBinding(g.hover(const Offset(1380, 400)));
    await t.sendEventToBinding(g.scroll(const Offset(0, -120)));
    await t.pump();
    expect(r.offset, 120);
  });
}
