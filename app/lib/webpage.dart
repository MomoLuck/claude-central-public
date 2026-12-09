import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'app.dart';
import 'embed_web.dart' if (dart.library.io) 'embed_io.dart';
import 'theme.dart';
import 'ui.dart';

// --- menu icon by name from page.json
IconData webPageIcon(String name) => switch (name) {
      'rocket' => Icons.rocket_launch_outlined,
      'map' => Icons.map_outlined,
      'game' => Icons.sports_esports_outlined,
      'chart' => Icons.insights_outlined,
      _ => Icons.web_asset_outlined,
    };

// --- a page from /etc/claude-central/pages: own web app, shown inside the app
class WebPage extends StatefulWidget {
  final String id, name;
  const WebPage(this.id, this.name, {super.key});
  @override
  State<WebPage> createState() => _WebPageState();
}

class _WebPageState extends State<WebPage> {
  String? url, error;
  // the page itself asked for the whole screen (phone: no bars, no app bar)
  bool full = false;

  void _flags(Map<String, dynamic> v) {
    // the page lost its ticket (it ran out): fetch a new one and load it again
    if (v['reload'] == true) {
      _open();
      return;
    }
    // someone tapped a crew member's sign: open that session
    if (v['open'] is String) {
      openSession(v['open'] as String);
      return;
    }
    if (v['fullscreen'] is! bool) return;
    final f = [if (v['fullscreen'] == true) 'fs', if (v['crt'] == true) 'crt'].join('&');
    // web: embed_web keeps them in localStorage itself
    if (!kIsWeb) store.setPageFlags(widget.id, f);
    final on = v['fullscreen'] == true;
    if (on == full || !mounted) return;
    setState(() => full = on);
    SystemChrome.setEnabledSystemUIMode(on ? SystemUiMode.immersiveSticky : SystemUiMode.edgeToEdge);
  }

  @override
  void dispose() {
    if (full) SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    super.dispose();
  }

  @override
  void initState() {
    super.initState();
    _open();
  }

  @override
  void didUpdateWidget(WebPage old) {
    super.didUpdateWidget(old);
    if (old.id != widget.id) _open();
  }

  Future<void> _open() async {
    setState(() => url = error = null);
    try {
      final r = await store.req('POST', '/api/pages/${Uri.encodeComponent(widget.id)}/open');
      // the page's own switches from last time go along in the address (#fs&crt)
      final f = kIsWeb ? '' : store.pageFlags(widget.id);
      if (mounted) setState(() => url = '${store.base}${r['path']}${f.isEmpty ? '' : '#$f'}');
    } catch (e) {
      if (mounted) setState(() => error = '$e');
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = col(context);
    final Widget body;
    if (error != null) {
      body = Center(child: Padding(padding: const EdgeInsets.all(24), child: Text(error!, style: ts(context, color: c.danger), textAlign: TextAlign.center)));
    } else if (url == null) {
      body = const SizedBox.shrink();
    } else {
      body = embedView(url!, store.pin, (e) {
        if (mounted) setState(() => error = e);
      }, onFlags: _flags);
    }
    return Scaffold(appBar: full ? null : AppBar(titleSpacing: barSpacing(context), title: Text(widget.name)), body: body);
  }
}
