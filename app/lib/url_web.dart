import 'dart:js_interop';
import 'dart:ui_web' as ui_web;

import 'package:web/web.dart' as web;

const bool urlRouting = true;

// --- the app keeps the browser history itself, flutter's single entry can't go forward
void urlInit(void Function(int? i, String h) onPop) {
  ui_web.urlStrategy = null;
  web.window.addEventListener(
      'popstate',
      ((web.PopStateEvent e) {
        final st = e.state?.dartify();
        onPop(st is Map ? (st['i'] as num?)?.toInt() : null, urlNow());
      }).toJS);
}

String urlNow() {
  final h = web.window.location.hash;
  return h.startsWith('#') ? h.substring(1) : h;
}

void urlPush(String h, int i) => web.window.history.pushState({'i': i}.jsify(), '', '#$h');
void urlReplace(String h, int i) => web.window.history.replaceState({'i': i}.jsify(), '', '#$h');
void urlBack() => web.window.history.back();
