import 'dart:js_interop';

import 'package:flutter/widgets.dart';
import 'package:web/web.dart' as web;

import 'routes.dart';

// --- what a page asked us to remember for it (it has no storage of its own in the sandbox):
// whether it runs full screen and with its monitor look. handed back in the address on the next open
String _page = '';
web.HTMLIFrameElement? _frame;
void Function(Map<String, dynamic>)? _onFlags;
bool _listening = false;
void _listen() {
  if (_listening) return;
  _listening = true;
  web.window.addEventListener(
    'message',
    ((web.Event e) {
      // only the page's own frame, not some other window or opener
      final m = e as web.MessageEvent;
      if (_frame == null || !m.source.strictEquals(_frame!.contentWindow).toDart) return;
      final d = m.data.dartify();
      if (d is! Map || d['haven'] == null || _page.isEmpty) return;
      _onFlags?.call(d.map((k, v) => MapEntry('$k', v)));
      if (d['fullscreen'] is! bool) return;
      final flags = [if (d['fullscreen'] == true) 'fs', if (d['crt'] == true) 'crt'].join('&');
      web.window.localStorage.setItem('page-flags-$_page', flags);
    }).toJS,
  );
}

// --- a page of its own inside the app. sandbox without allow-same-origin = the page gets a throwaway
// origin: it can't read this app's storage (the device token lives there) or call the api as us.
// it may take the whole screen when the user taps its own full-screen button
Widget embedView(String url, String pin, void Function(String) onError, {void Function(Map<String, dynamic>)? onFlags}) => HtmlElementView.fromTagName(
      tagName: 'iframe',
      onElementCreated: (el) {
        final f = el as web.HTMLIFrameElement;
        _frame = f;
        _page = RegExp(r'/pages/([^/]+)/').firstMatch(url)?[1] ?? '';
        _onFlags = onFlags;
        _listen();
        final flags = web.window.localStorage.getItem('page-flags-$_page') ?? '';
        f.setAttribute('sandbox', 'allow-scripts');
        // autoplay: a page may play sound without a tap of its own in there (e.g. a sound when a session is deleted)
        // "fullscreen *", not just "fullscreen": the sandboxed page has an opaque origin, and firefox reads the
        // bare word as "the frame's own origin only", which an opaque origin never matches (tested 02.12.)
        f.setAttribute('allow', 'fullscreen *; autoplay');
        f.referrerPolicy = 'no-referrer';
        f.style.border = '0';
        f.style.width = '100%';
        f.style.height = '100%';
        // a dialog over the page gets the clicks, not the page under it
        // (the page closed = the frame left the document: stop listening)
        late void Function() block;
        block = () {
          if (f.src.isNotEmpty && !f.isConnected) return popupOpen.removeListener(block);
          f.style.pointerEvents = popupOpen.value ? 'none' : 'auto';
        };
        prunePopups();
        block();
        popupOpen.addListener(block);
        f.src = flags.isEmpty ? url : '$url#$flags';
      },
    );
