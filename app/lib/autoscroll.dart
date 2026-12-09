import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';

// --- middle click scrolls like in a browser: hold + drag, or click once and move, next click stops.
// flutter web draws on a canvas, so the browser can't do it. scrolls whatever is under the click
class AutoScroll extends StatefulWidget {
  const AutoScroll({super.key, required this.child});
  final Widget child;
  @override
  State<AutoScroll> createState() => _AutoScrollState();
}

class _AutoScrollState extends State<AutoScroll> {
  Offset? anchor;
  Offset at = Offset.zero;
  bool held = false, moved = false, own = false;
  Timer? tick;

  void start(PointerDownEvent e) {
    anchor = e.position;
    at = e.position;
    held = true;
    moved = false;
    tick = Timer.periodic(const Duration(milliseconds: 16), (_) => step(e.viewId));
    setState(() {});
  }

  void stop() {
    tick?.cancel();
    tick = null;
    if (anchor != null) setState(() => anchor = null);
  }

  // --- speed grows with the distance from where it was clicked, small dead zone around it
  void step(int view) {
    final a = anchor;
    if (a == null) return;
    final d = at.dy - a.dy;
    if (d.abs() < 12) return;
    final v = (d.abs() - 12) * 0.2;
    own = true;
    GestureBinding.instance.handlePointerEvent(PointerScrollEvent(viewId: view, kind: PointerDeviceKind.mouse, position: a, scrollDelta: Offset(0, d.sign * v)));
    own = false;
  }

  @override
  void dispose() {
    tick?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Listener(
        onPointerDown: (e) {
          if (e.kind != PointerDeviceKind.mouse) return;
          if (anchor != null) return stop();
          if (e.buttons == kMiddleMouseButton) start(e);
        },
        onPointerMove: (e) {
          if (anchor == null) return;
          at = e.position;
          if ((at - anchor!).distance > 8) moved = true;
        },
        onPointerHover: (e) {
          if (anchor != null) at = e.position;
        },
        onPointerUp: (e) {
          if (anchor == null || !held) return;
          held = false;
          // dragged while holding: done on release. just clicked: keeps going until the next click
          if (moved) stop();
        },
        onPointerSignal: (e) {
          if (!own && anchor != null) stop();
        },
        child: MouseRegion(cursor: anchor == null ? MouseCursor.defer : SystemMouseCursors.allScroll, child: widget.child),
      );
}
