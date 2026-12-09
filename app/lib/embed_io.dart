import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:webview_flutter/webview_flutter.dart';
import 'package:webview_flutter_android/webview_flutter_android.dart';

// onFlags: the page reports its display switches (full screen, monitor look) through the HavenApp channel
Widget embedView(String url, String pin, void Function(String) onError, {void Function(Map<String, dynamic>)? onFlags}) => _Embed(url, pin, onError, onFlags);

class _Embed extends StatefulWidget {
  final String url, pin;
  final void Function(String) onError;
  final void Function(Map<String, dynamic>)? onFlags;
  const _Embed(this.url, this.pin, this.onError, this.onFlags);
  @override
  State<_Embed> createState() => _EmbedState();
}

class _EmbedState extends State<_Embed> {
  late final WebViewController c;

  @override
  void initState() {
    super.initState();
    // everything of the page lives under its ticket folder, nothing else may load in here
    final home = widget.url.substring(0, widget.url.lastIndexOf('/') + 1);
    c = WebViewController()
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..setBackgroundColor(const Color(0xFF05060A))
      ..enableZoom(false)
      ..addJavaScriptChannel('HavenApp', onMessageReceived: (m) {
        try {
          final v = jsonDecode(m.message);
          if (v is Map<String, dynamic>) widget.onFlags?.call(v);
        } catch (_) {}
      })
      ..setNavigationDelegate(NavigationDelegate(
        onNavigationRequest: (r) => r.url.startsWith(home) ? NavigationDecision.navigate : NavigationDecision.prevent,
        // self-signed cert: same pin as the rest of the app, anything else stays blocked
        onSslAuthError: (e) {
          final der = e.certificate?.data;
          if (widget.pin.isNotEmpty && der != null && sha256.convert(der).toString() == widget.pin) {
            e.proceed();
          } else {
            e.cancel();
            widget.onError('certificate does not match tthe owner's central');
          }
        },
        onWebResourceError: (e) {
          if (e.isForMainFrame ?? false) widget.onError(e.description);
        },
      ))
      ..loadRequest(Uri.parse(widget.url));
    // sound without a tap inside the page first (e.g. a sound when a session is deleted)
    final p = c.platform;
    if (p is AndroidWebViewController) p.setMediaPlaybackRequiresUserGesture(false);
  }

  // eager: pan and pinch go to the page, not to the app around it
  @override
  Widget build(BuildContext context) => WebViewWidget(controller: c, gestureRecognizers: {Factory<EagerGestureRecognizer>(() => EagerGestureRecognizer())});
}
