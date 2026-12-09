import 'dart:async';
import 'dart:math';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart';

import 'app.dart';

// --- colors, monochrome, dark + light
class C extends ThemeExtension<C> {
  final Color bg, panel, border, text, muted, accent, danger, ok, warn, add, del;
  const C(this.bg, this.panel, this.border, this.text, this.muted, this.accent, this.danger, this.ok, this.warn, this.add, this.del);
  static const dark = C(Color(0xFF121212), Color(0xFF1B1B1B), Color(0xFF333333), Color(0xFFE8E8E8), Color(0xFF9A9A9A), Color(0xFF6B9BD1),
      Color(0xFFE05656), Color(0xFF5FB37A), Color(0xFFD9A441), Color(0x335FB37A), Color(0x33E05656));
  static const light = C(Color(0xFFF4F4F5), Color(0xFFFFFFFF), Color(0xFFDCDCDC), Color(0xFF1A1A1A), Color(0xFF6A6A6A), Color(0xFF3F77B8),
      Color(0xFFC23A3A), Color(0xFF2F8A50), Color(0xFFA87410), Color(0x332F8A50), Color(0x33C23A3A));
  @override
  C copyWith() => this;
  @override
  C lerp(ThemeExtension<C>? other, double t) => t < .5 ? this : (other as C? ?? this);
}

// --- up/down/warn of a host, app or link
Color upColor(C c, String s) => switch (s) { 'up' => c.ok, 'down' => c.danger, 'warn' => c.warn, _ => c.muted };

C col(BuildContext c) => Theme.of(c).extension<C>()!;

const mono = 'Mono';
const monoFallback = ['Sym', 'Ui', 'monospace'];

TextStyle ts(BuildContext c, {Color? color, double size = 13.5, FontWeight? w}) =>
    TextStyle(fontFamily: mono, fontFamilyFallback: monoFallback, fontSize: size, height: 1.4, letterSpacing: 0, color: color ?? col(c).text, fontWeight: w);

ThemeData theme(C c, Brightness b) => ThemeData(
      brightness: b,
      useMaterial3: true,
      scaffoldBackgroundColor: c.bg,
      fontFamily: mono,
      fontFamilyFallback: monoFallback,
      extensions: [c],
      colorScheme: ColorScheme.fromSeed(seedColor: c.accent, brightness: b).copyWith(surface: c.bg, primary: c.text, onPrimary: c.bg, error: c.danger),
      dividerColor: c.border,
      splashFactory: NoSplash.splashFactory,
      appBarTheme: AppBarTheme(backgroundColor: c.bg, foregroundColor: c.text, elevation: 0, scrolledUnderElevation: 0, titleSpacing: 0,
          titleTextStyle: TextStyle(fontFamily: mono, fontFamilyFallback: monoFallback, fontSize: 15, fontWeight: FontWeight.w700, color: c.text)),
      inputDecorationTheme: InputDecorationTheme(
        isDense: true,
        filled: true,
        fillColor: c.panel,
        hintStyle: TextStyle(fontFamily: mono, fontFamilyFallback: monoFallback, fontSize: 13.5, height: 1.4, letterSpacing: 0, color: c.muted),
        contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 11),
        border: OutlineInputBorder(borderRadius: BorderRadius.circular(8), borderSide: BorderSide(color: c.border)),
        enabledBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(8), borderSide: BorderSide(color: c.border)),
        focusedBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(8), borderSide: BorderSide(color: c.muted)),
      ),
      drawerTheme: DrawerThemeData(backgroundColor: c.panel, shape: const RoundedRectangleBorder()),
      bottomSheetTheme: BottomSheetThemeData(backgroundColor: c.panel, shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(14)))),
      dialogTheme: DialogThemeData(backgroundColor: c.panel, shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14), side: BorderSide(color: c.border))),
      snackBarTheme: SnackBarThemeData(backgroundColor: c.panel, contentTextStyle: TextStyle(fontFamily: mono, color: c.text), behavior: SnackBarBehavior.floating),
    );

// built once, the app rebuilds on every streamed token
final lightTheme = theme(C.light, Brightness.light), darkTheme = theme(C.dark, Brightness.dark);

// --- theme switch: snapshot of the old look, new one grows out of a circle from the tapped button
final _revealKey = GlobalKey<_ThemeRevealState>();

Brightness _bright(ThemeMode m) => m == ThemeMode.system ? WidgetsBinding.instance.platformDispatcher.platformBrightness : (m == ThemeMode.light ? Brightness.light : Brightness.dark);

Future<void> switchTheme(ThemeMode m, Offset from) async {
  final r = _revealKey.currentState;
  if (r == null || _bright(m) == _bright(store.theme)) return store.setTheme(m);
  await r.reveal(from, () => store.setTheme(m));
}

class ThemeReveal extends StatefulWidget {
  final Widget child;
  ThemeReveal({required this.child}) : super(key: _revealKey);
  @override
  State<ThemeReveal> createState() => _ThemeRevealState();
}

class _ThemeRevealState extends State<ThemeReveal> with SingleTickerProviderStateMixin {
  static const _len = Duration(milliseconds: 420);
  final _shot = GlobalKey();
  // --- own clock instead of an AnimationController: a controller runs at 5 % with reduced motion (android 'remove animations',
  // browser prefers-reduced-motion) and jumps to the end after one slow frame (snapshot + rebuild in the new theme); here a frame
  // counts at most 33 ms, so the circle always gets its ~13+ steps
  late final Ticker _tick = createTicker(_step);
  final _t = ValueNotifier<double>(0);
  Duration _prev = Duration.zero;
  ui.Image? _old;
  Offset _from = Offset.zero;

  Future<void> reveal(Offset from, VoidCallback swap) async {
    final b = _shot.currentContext?.findRenderObject() as RenderRepaintBoundary?;
    if (b == null || _old != null) return swap();
    final img = await b.toImage(pixelRatio: MediaQuery.devicePixelRatioOf(context));
    if (!mounted) return swap();
    _t.value = 0;
    setState(() {
      _old?.dispose();
      _old = img;
      _from = b.globalToLocal(from);
    });
    swap();
    // clock starts after the heavy rebuild in the new theme is on screen
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _prev = Duration.zero;
      _tick.start();
    });
  }

  void _step(Duration at) {
    final dt = min((at - _prev).inMicroseconds, 33000);
    _prev = at;
    _t.value = min(1.0, _t.value + dt / _len.inMicroseconds);
    if (_t.value < 1) return;
    _tick.stop();
    setState(() {
      _old?.dispose();
      _old = null;
    });
  }

  @override
  void dispose() {
    _tick.dispose();
    _t.dispose();
    _old?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Stack(textDirection: TextDirection.ltr, fit: StackFit.expand, children: [
        RepaintBoundary(key: _shot, child: widget.child),
        if (_old != null)
          IgnorePointer(
            child: ValueListenableBuilder<double>(
              valueListenable: _t,
              builder: (_, t, _) => CustomPaint(painter: RevealPainter(_old!, _from, Curves.easeInOutCubic.transform(t))),
            ),
          ),
      ]);
}

class RevealPainter extends CustomPainter {
  final ui.Image img;
  final Offset at;
  final double t;
  RevealPainter(this.img, this.at, this.t);
  @override
  void paint(Canvas c, Size s) {
    final far = [Offset.zero, Offset(s.width, 0), Offset(0, s.height), Offset(s.width, s.height)].map((p) => (p - at).distance).reduce(max);
    final hole = Path()
      ..fillType = PathFillType.evenOdd
      ..addRect(Offset.zero & s)
      ..addOval(Rect.fromCircle(center: at, radius: far * t));
    c.clipPath(hole);
    paintImage(canvas: c, rect: Offset.zero & s, image: img, fit: BoxFit.fill, filterQuality: FilterQuality.medium);
  }

  @override
  bool shouldRepaint(RevealPainter o) => o.t != t || o.img != img;
}
