import 'package:central/main.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

// --- theme circle: must take ~400 ms and pass through in-between radii, also with reduced motion on
void main() {
  Future<List<double>> run(WidgetTester t, {required bool reduced, int frame = 16}) async {
    if (reduced) t.platformDispatcher.accessibilityFeaturesTestValue = const FakeAccessibilityFeatures(disableAnimations: true);
    addTearDown(t.platformDispatcher.clearAccessibilityFeaturesTestValue);
    SharedPreferences.setMockInitialValues({'theme': ThemeMode.dark.index});
    await t.runAsync(() => store.load());
    t.view.physicalSize = const Size(412, 800) * 2;
    t.view.devicePixelRatio = 2;
    addTearDown(t.view.reset);
    await t.pumpWidget(ListenableBuilder(
        listenable: store,
        builder: (_, _) => MaterialApp(
              themeMode: store.theme,
              theme: theme(C.light, Brightness.light),
              darkTheme: theme(C.dark, Brightness.dark),
              themeAnimationDuration: Duration.zero,
              builder: (ctx, child) => ThemeReveal(child: ColoredBox(color: Theme.of(ctx).scaffoldBackgroundColor, child: child)),
              home: const Scaffold(body: Center(child: Text('x'))),
            )));
    late Future<void> f;
    // snapshot (toImage) needs real async
    await t.runAsync(() async {
      f = switchTheme(ThemeMode.light, const Offset(200, 400));
      await Future.delayed(const Duration(milliseconds: 200));
    });
    final ts = <double>[];
    var seen = false;
    for (var i = 0; i < 120; i++) {
      await t.pump(Duration(milliseconds: frame));
      final p = find.byWidgetPredicate((w) => w is CustomPaint && w.painter is RevealPainter);
      if (p.evaluate().isEmpty) {
        if (seen) break;
        // snapshot not taken yet
        await t.runAsync(() => Future.delayed(const Duration(milliseconds: 20)));
        continue;
      }
      seen = true;
      ts.add((t.widget<CustomPaint>(p).painter as RevealPainter).t);
      if (ts.last >= 1) break;
    }
    await t.runAsync(() => f.timeout(const Duration(seconds: 5)));
    await t.pump(const Duration(milliseconds: 16));
    expect(find.byWidgetPredicate((w) => w is CustomPaint && w.painter is RevealPainter), findsNothing);
    expect(store.theme, ThemeMode.light);
    return ts;
  }

  void check(List<double> ts, {int steps = 15}) {
    // 16 ms frames: ~400 ms = ~25 frames, at least 15 with a circle between empty and full
    final mid = ts.where((v) => v > .02 && v < .98).length;
    expect(mid, greaterThanOrEqualTo(steps), reason: '$ts');
    expect(ts.length, lessThanOrEqualTo(32), reason: '$ts');
    for (var i = 1; i < ts.length; i++) {
      expect(ts[i], greaterThanOrEqualTo(ts[i - 1]));
    }
  }

  testWidgets('reveal runs ~400 ms', (t) async => check(await run(t, reduced: false)));
  testWidgets('reveal with reduced motion', (t) async => check(await run(t, reduced: true)));
  // slow device / web snapshot: 250 ms frames must not end it after two steps
  testWidgets('reveal with slow frames', (t) async => check(await run(t, reduced: false, frame: 250), steps: 9));
}
