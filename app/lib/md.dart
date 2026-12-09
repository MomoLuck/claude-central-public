import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';

import 'theme.dart';

// --- markdown like claude code draws it in the terminal: mono, bold headings, • lists, boxed code + tables
enum _K { p, h, li, code, pre, quote, rule, table, gap }

final _box = RegExp(r'[─-▟]');
final _task = RegExp(r'^\[([ xX])\](?:\s+(.*)|$)', dotAll: true);

class _B {
  final _K k;
  final String text;
  final int level;
  final String mark;
  final List<List<String>> rows;
  // source line (code: the fence), task item: 0 open, 1 done, -1 none; src = that line as written
  final int line, check;
  final String src;
  const _B(this.k, {this.text = '', this.level = 0, this.mark = '', this.rows = const [], this.line = 0, this.check = -1, this.src = ''});
}

final _cache = <String, List<_B>>{};

List<_B> _parse(String src) {
  final hit = _cache[src];
  if (hit != null) return hit;
  final out = <_B>[];
  final lines = src.replaceAll('\r\n', '\n').split('\n');
  final para = <String>[];
  // indents of the open list items: depth follows the parent, not spaces / 2
  final ind = <int>[];
  void flush() {
    if (para.isNotEmpty) {
      out.add(_B(_K.p, text: para.join('\n')));
      ind.clear();
    }
    para.clear();
  }

  final li = RegExp(r'^(\s*)([-*+]|\d+[.)])\s+(.*)$');
  final sep = RegExp(r'^\s*\|?\s*:?-{2,}:?\s*(\|\s*:?-{2,}:?\s*)*\|?\s*$');
  List<String> cells(String l) {
    var t = l.trim();
    if (t.startsWith('|')) t = t.substring(1);
    if (t.endsWith('|') && !t.endsWith('\\|')) t = t.substring(0, t.length - 1);
    return t.split(RegExp(r'(?<!\\)\|')).map((c) => c.trim().replaceAll('\\|', '|')).toList();
  }

  for (var i = 0; i < lines.length; i++) {
    final l = lines[i];
    final t = l.trim();
    if (t.startsWith('```') || t.startsWith('~~~')) {
      flush();
      final fence = t.substring(0, 3), start = i;
      final body = <String>[];
      i++;
      while (i < lines.length && !lines[i].trim().startsWith(fence)) {
        body.add(lines[i]);
        i++;
      }
      out.add(_B(_K.code, text: body.join('\n'), mark: t.substring(3).trim(), line: start));
      continue;
    }
    if (t.isEmpty) {
      flush();
      if (out.isNotEmpty && out.last.k != _K.gap) out.add(const _B(_K.gap));
      continue;
    }
    // --- box drawing (┌─┐ │ ███░░) stays as drawn: tight lines, no wrap
    if (_box.hasMatch(l)) {
      flush();
      final body = <String>[];
      while (i < lines.length && _box.hasMatch(lines[i])) {
        body.add(lines[i]);
        i++;
      }
      i--;
      out.add(_B(_K.pre, text: body.join('\n')));
      continue;
    }
    final h = RegExp(r'^(#{1,6})\s+(.*?)\s*#*$').firstMatch(t);
    if (h != null) {
      flush();
      out.add(_B(_K.h, text: h[2]!, level: h[1]!.length));
      continue;
    }
    if (RegExp(r'^([-*_])(\s*\1){2,}$').hasMatch(t)) {
      flush();
      out.add(const _B(_K.rule));
      continue;
    }
    if (t.contains('|') && i + 1 < lines.length && sep.hasMatch(lines[i + 1]) && lines[i + 1].contains('-')) {
      flush();
      final rows = [cells(l)];
      i += 2;
      while (i < lines.length && lines[i].trim().contains('|') && lines[i].trim().isNotEmpty) {
        rows.add(cells(lines[i]));
        i++;
      }
      i--;
      out.add(_B(_K.table, rows: rows));
      continue;
    }
    if (t.startsWith('>')) {
      flush();
      final q = <String>[];
      while (i < lines.length && lines[i].trim().startsWith('>')) {
        q.add(lines[i].trim().replaceFirst(RegExp(r'^>\s?'), ''));
        i++;
      }
      i--;
      out.add(_B(_K.quote, text: q.join('\n')));
      continue;
    }
    final m = li.firstMatch(l);
    if (m != null) {
      flush();
      final num = RegExp(r'^\d').hasMatch(m[2]!);
      final n = m[1]!.replaceAll('\t', '    ').length;
      while (ind.isNotEmpty && ind.last > n) {
        ind.removeLast();
      }
      if (ind.isEmpty || ind.last < n) ind.add(n);
      final task = _task.firstMatch(m[3]!);
      out.add(_B(_K.li, text: task == null ? m[3]! : task[2] ?? '', level: ind.length - 1, mark: num ? m[2]! : '', line: i, check: task == null ? -1 : (task[1] == ' ' ? 0 : 1), src: l));
      continue;
    }
    // --- indented line right after a list item continues it
    if (para.isEmpty && out.isNotEmpty && out.last.k == _K.li && l.startsWith('  ')) {
      final b = out.removeLast();
      out.add(_B(_K.li, text: '${b.text}\n$t', level: b.level, mark: b.mark, line: b.line, check: b.check, src: b.src));
      continue;
    }
    para.add(l);
  }
  flush();
  while (out.isNotEmpty && out.last.k == _K.gap) {
    out.removeLast();
  }
  if (_cache.length > 300) _cache.remove(_cache.keys.first);
  _cache[src] = out;
  return out;
}

// --- inline: `code`, **bold**, *italic*, ~~strike~~, [text](url)
final _inl = RegExp(r'`([^`\n]+)`|\*\*(.+?)\*\*|(?<![A-Za-z0-9])__(?!\s)(.+?)__(?![A-Za-z0-9])|(?<![\w*])\*(?!\s)([^*\n]+?)\*(?!\w)|~~(.+?)~~|\[([^\]\n]+)\]\(([^)\s]+)\)');

// --- `src/main.rs`, `REPORT.md`, `lib/x.dart:42` -> tappable, urls and plain words stay text
final _pathy = RegExp(r'^(?!-)[\w.\-/]+(:\d+){0,2}$');
final _ext = RegExp(r'\.[A-Za-z][A-Za-z0-9]{0,4}$');
String? looksLikePath(String t) {
  if (t.contains('://') || !_pathy.hasMatch(t)) return null;
  final p = t.replaceFirst(RegExp(r'(:\d+){1,2}$'), '');
  return (p.contains('/') && p.length > 1) || _ext.hasMatch(p) ? p : null;
}

List<InlineSpan> _spans(BuildContext context, String s, TextStyle base, [void Function(String)? onPath]) {
  final c = col(context);
  final out = <InlineSpan>[];
  var at = 0;
  for (final m in _inl.allMatches(s)) {
    if (m.start > at) out.add(TextSpan(text: s.substring(at, m.start), style: base));
    if (m[1] != null) {
      final p = onPath == null ? null : looksLikePath(m[1]!);
      out.add(TextSpan(
        text: m[1],
        style: base.copyWith(color: c.accent),
        recognizer: p == null ? null : (TapGestureRecognizer()..onTap = () => onPath!(p)),
        mouseCursor: p == null ? null : SystemMouseCursors.click,
      ));
    } else if (m[2] != null || m[3] != null) {
      out.addAll(_spans(context, (m[2] ?? m[3])!, base.copyWith(fontWeight: FontWeight.w700), onPath));
    } else if (m[4] != null) {
      out.addAll(_spans(context, m[4]!, base.copyWith(fontStyle: FontStyle.italic), onPath));
    } else if (m[5] != null) {
      out.addAll(_spans(context, m[5]!, base.copyWith(decoration: TextDecoration.lineThrough)));
    } else {
      final p = onPath == null ? null : looksLikePath(m[7]!);
      out.add(TextSpan(
        text: m[6],
        style: base.copyWith(color: c.accent, decoration: TextDecoration.underline, decorationColor: c.accent),
        recognizer: p == null ? null : (TapGestureRecognizer()..onTap = () => onPath!(p)),
        mouseCursor: p == null ? null : SystemMouseCursors.click,
      ));
      if (m[7] != m[6]) out.add(TextSpan(text: ' (${m[7]})', style: base.copyWith(color: c.muted)));
    }
    at = m.end;
  }
  if (at < s.length) out.add(TextSpan(text: s.substring(at), style: base));
  return out;
}

const _boxes = {
  'frage': 'Deine Entscheidung',
  'du': 'Für dich zu tun',
  'ich': 'Mach ich als Nächstes',
  'owner': 'Für dich',
  'next': 'Nächste Schritte',
};

class Md extends StatelessWidget {
  final String text;
  final TextStyle? style;
  final void Function(String path)? onPath;
  // tappable task items (line in text, the line as written, ticked now); null = read only
  final void Function(int line, String src, bool done)? onCheck;
  const Md(this.text, {super.key, this.style, this.onPath, this.onCheck});

  Widget _inline(BuildContext context, String s, TextStyle base) => Text.rich(TextSpan(children: _spans(context, s, base, onPath)));

  // --- off = line of the parsed text inside the whole message (box bodies are parsed on their own)
  Widget _block(BuildContext context, _B b, TextStyle base, [int off = 0]) {
    final c = col(context);
    switch (b.k) {
      case _K.p:
        // --- "**Für dich:** ..." summary: label on its own line, text below
        final fm = RegExp(r'^(\*\*Für dich:\*\*)\s+').firstMatch(b.text);
        if (fm != null) return _inline(context, '${fm[1]}\n${b.text.substring(fm.end)}', base);
        return _inline(context, b.text, base);
      case _K.h:
        final hs = base.copyWith(fontWeight: FontWeight.w700, fontSize: (base.fontSize ?? 13.5) + (b.level == 1 ? 2 : (b.level == 2 ? 1 : 0)));
        return Padding(padding: const EdgeInsets.only(top: 4, bottom: 2), child: _inline(context, b.text, b.level >= 4 ? hs.copyWith(fontStyle: FontStyle.italic) : hs));
      case _K.li:
        if (b.check >= 0) return _taskItem(context, b, base, off);
        return Padding(
          padding: EdgeInsets.only(left: 14.0 * b.level),
          child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(b.mark.isEmpty ? (b.level == 0 ? '• ' : '- ') : '${b.mark} ', style: base.copyWith(color: c.muted)),
            Expanded(child: _inline(context, b.text, base)),
          ]),
        );
      case _K.code:
        // --- ```frage / du / ich / owner / next: blue box with a title saying whose turn it is, content is markdown again
        final title = _boxes[b.mark];
        if (title != null) {
          return Container(
            width: double.infinity,
            margin: const EdgeInsets.symmetric(vertical: 4),
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
            decoration: BoxDecoration(
              color: c.accent.withValues(alpha: 0.18),
              border: Border(left: BorderSide(color: c.accent, width: 3)),
              borderRadius: BorderRadius.circular(6),
            ),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Padding(
                padding: const EdgeInsets.only(bottom: 4),
                child: Text(title, style: base.copyWith(color: c.accent, fontWeight: FontWeight.w700)),
              ),
              for (final x in _parse(b.text)) _block(context, x, base, off + b.line + 1),
            ]),
          );
        }
        return Container(
          width: double.infinity,
          margin: const EdgeInsets.symmetric(vertical: 4),
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
          decoration: BoxDecoration(color: c.panel, border: Border.all(color: c.border), borderRadius: BorderRadius.circular(6)),
          child: SingleChildScrollView(scrollDirection: Axis.horizontal, child: Text(b.text, style: base.copyWith(fontSize: (base.fontSize ?? 13.5) - 1))),
        );
      case _K.pre:
        return SingleChildScrollView(scrollDirection: Axis.horizontal, child: Text(b.text, softWrap: false, style: base.copyWith(height: 1.0)));
      case _K.quote:
        return Container(
          padding: const EdgeInsets.only(left: 10),
          decoration: BoxDecoration(border: Border(left: BorderSide(color: c.border, width: 2))),
          child: _inline(context, b.text, base.copyWith(color: c.muted, fontStyle: FontStyle.italic)),
        );
      case _K.rule:
        return Padding(padding: const EdgeInsets.symmetric(vertical: 6), child: Divider(height: 1, thickness: 1, color: c.border));
      case _K.table:
        final n = b.rows.fold<int>(0, (a, r) => r.length > a ? r.length : a);
        return Padding(
          padding: const EdgeInsets.symmetric(vertical: 4),
          child: SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Table(
              defaultColumnWidth: const IntrinsicColumnWidth(),
              border: TableBorder.all(color: c.border),
              children: [
                for (final (i, r) in b.rows.indexed)
                  TableRow(children: [
                    for (var j = 0; j < n; j++)
                      Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                        child: ConstrainedBox(
                          constraints: const BoxConstraints(maxWidth: 320),
                          child: _inline(context, j < r.length ? r[j] : '', i == 0 ? base.copyWith(fontWeight: FontWeight.w700) : base),
                        ),
                      ),
                  ]),
              ],
            ),
          ),
        );
      case _K.gap:
        return const SizedBox(height: 8);
    }
  }

  // --- "- [ ] x": drawn box instead of the bullet, done = filled + muted text
  Widget _taskItem(BuildContext context, _B b, TextStyle base, int off) {
    final c = col(context), done = b.check == 1;
    final fs = base.fontSize ?? 13.5, size = fs * 0.9;
    final box = Container(
      width: size,
      height: size,
      margin: EdgeInsets.only(top: (fs * (base.height ?? 1.4) - size) / 2, right: fs * 0.6),
      decoration: BoxDecoration(
        color: done ? c.accent : null,
        border: Border.all(color: done ? c.accent : c.muted, width: 1.3),
        borderRadius: BorderRadius.circular(3),
      ),
      child: done ? Icon(Icons.check, size: size * 0.8, color: c.bg) : null,
    );
    final row = Padding(
      padding: EdgeInsets.only(left: 14.0 * b.level),
      child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
        box,
        Expanded(child: _inline(context, b.text, done ? base.copyWith(color: c.muted) : base)),
      ]),
    );
    final cb = onCheck;
    if (cb == null) return row;
    // whole item is the target, the box alone is too small for a finger
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      child: GestureDetector(behavior: HitTestBehavior.opaque, onTap: () => cb(off + b.line, b.src, !done), child: row),
    );
  }

  @override
  Widget build(BuildContext context) {
    final base = style ?? ts(context);
    final bs = _parse(text);
    if (bs.length == 1 && bs.first.k == _K.p) return _inline(context, bs.first.text, base);
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [for (final b in bs) _block(context, b, base)]);
  }
}

// --- tick line [line] of text right away (the server does the same and sends it back), null = line not as expected
String? tickTask(String text, int line, String src, bool done) {
  final l = text.split('\n');
  if (line >= l.length || l[line] != src) return null;
  final m = RegExp(r'^(\s*(?:[-*+]|\d+[.)])\s+\[)[ xX]\]').firstMatch(src);
  if (m == null) return null;
  l[line] = '${m[1]}${done ? 'x' : ' '}${src.substring(m[1]!.length + 1)}';
  return l.join('\n');
}
