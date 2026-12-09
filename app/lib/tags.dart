import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'app.dart';
import 'store.dart';
import 'theme.dart';

// --- '[Image #n]' / '[File #n: x]' in blue when there really is something behind it.
// '[Image: name]' = a picture stored on central, blue once central said it has it (typed or pasted by hand too)
final _tag = RegExp(r'\[(?:Image #(\d+)|File #(\d+): ([^\]]*)|Image: ([0-9a-f]{10}\.(?:png|jpg|gif|webp)))\]');
TextSpan tagSpans(String text, TextStyle? base, Color hi, bool Function(bool img, int n, String name) has, {GestureRecognizer? Function(String name)? tapImg}) {
  final out = <TextSpan>[];
  var at = 0;
  for (final m in _tag.allMatches(text)) {
    final img = m[1] != null;
    if (m[4] == null ? !has(img, int.parse(m[1] ?? m[2]!), m[3] ?? '') : !imgKnown(m[4]!)) continue;
    if (m.start > at) out.add(TextSpan(text: text.substring(at, m.start)));
    out.add(TextSpan(text: m[0], style: TextStyle(color: hi), recognizer: m[4] == null ? null : tapImg?.call(m[4]!)));
    at = m.end;
  }
  if (at < text.length) out.add(TextSpan(text: text.substring(at)));
  return TextSpan(style: base, children: out);
}

// --- does central have this picture? asked once per name, plain text until the answer is yes
final Map<String, bool> imgOk = {};
final imgChecked = ValueNotifier(0);
bool imgKnown(String name) {
  final k = imgOk[name];
  if (k != null && !_missed(name)) return k;
  imgOk[name] = false;
  thumb(name).then((b) {
    if (b == null) return;
    imgOk[name] = true;
    imgChecked.value++;
  });
  return false;
}

class TagInput extends TextEditingController {
  TagInput(this.has) {
    imgChecked.addListener(notifyListeners);
  }
  final bool Function(bool img, int n, String name) has;
  @override
  void dispose() {
    imgChecked.removeListener(notifyListeners);
    super.dispose();
  }
  @override
  TextSpan buildTextSpan({required BuildContext context, TextStyle? style, required bool withComposing}) {
    // --- no tags: keep flutter's own span with the keyboard's composing underline
    if (!_tag.hasMatch(text)) return super.buildTextSpan(context: context, style: style, withComposing: withComposing);
    return tagSpans(text, style, col(context).accent, has);
  }
}

void showFull(BuildContext context, Uint8List b) => showDialog(
      context: context,
      builder: (_) => Dialog(
        backgroundColor: col(context).panel,
        insetPadding: const EdgeInsets.all(12),
        child: GestureDetector(onTap: () => Navigator.pop(context), child: InteractiveViewer(maxScale: 6, child: Image.memory(b))),
      ),
    );

// --- the pictures that went along with a message, small, in a row. tap = full size
// last used at the end, the oldest go past 100. a miss (offline, not there) is asked again after 30 s
final Map<String, Future<Uint8List?>> _thumbCache = {};
final Map<String, DateTime> _thumbMiss = {};
bool _missed(String name) {
  final at = _thumbMiss[name];
  return at != null && DateTime.now().difference(at).inSeconds >= 30;
}

Future<Uint8List?> thumb(String name) {
  if (_missed(name)) {
    _thumbMiss.remove(name);
    _thumbCache.remove(name);
  }
  final f = _thumbCache.remove(name) ??
      store.req('GET', '/api/images/${seg(name)}').then((v) => v is Map && v['data'] != null ? base64Decode('${v['data']}') : null).catchError((Object e) {
        quiet(e);
        return null;
      }).then((b) {
        if (b == null) _thumbMiss[name] = DateTime.now();
        return b;
      });
  _thumbCache[name] = f;
  if (_thumbCache.length > 100) _thumbCache.remove(_thumbCache.keys.first);
  return f;
}

class Thumbs extends StatelessWidget {
  final List<String> names;
  const Thumbs(this.names, {super.key});
  @override
  Widget build(BuildContext context) {
    final c = col(context);
    return Padding(
      padding: const EdgeInsets.only(top: 6),
      child: Wrap(spacing: 6, runSpacing: 6, children: [
        for (final n in names)
          FutureBuilder<Uint8List?>(
            future: thumb(n),
            builder: (context, snap) {
              final b = snap.data;
              final box = SizedBox(
                width: 72,
                height: 72,
                child: b == null
                    ? Container(color: c.bg, alignment: Alignment.center, child: Icon(Icons.image_outlined, size: 18, color: c.muted))
                    : Image.memory(b, fit: BoxFit.cover, gaplessPlayback: true, errorBuilder: (_, _, _) => Icon(Icons.broken_image_outlined, size: 18, color: c.muted)),
              );
              return GestureDetector(
                onTap: b == null ? null : () => showFull(context, b),
                child: ClipRRect(borderRadius: BorderRadius.circular(4), child: box),
              );
            },
          ),
      ]),
    );
  }
}
