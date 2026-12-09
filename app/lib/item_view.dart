import 'dart:async';
import 'dart:convert';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';

import 'agents.dart';
import 'fileopen_web.dart' if (dart.library.io) 'fileopen_io.dart' as fo;
import 'app.dart';
import 'ask.dart';
import 'md.dart';
import 'session_view.dart';
import 'store.dart';
import 'tags.dart';
import 'theme.dart';
import 'transcript.dart';
import 'ui.dart';

// --- tap a path in the transcript -> the file from the session folder, read-only
void openFile(BuildContext context, String path, {Future<J>? data, String? session}) {
  final sid = session ?? store.current;
  if (sid == null) return;
  final body = FileView(sid, path, data: data);
  if (wide(context)) {
    showDialog<void>(
      context: context,
      builder: (ctx) => Dialog(child: ConstrainedBox(constraints: BoxConstraints(maxWidth: 900, maxHeight: MediaQuery.sizeOf(ctx).height * .85), child: body)),
    );
  } else {
    showModalBottomSheet<void>(context: context, isScrollControlled: true, builder: (ctx) => SizedBox(height: MediaQuery.sizeOf(ctx).height * .85, child: SafeArea(child: body)));
  }
}

class FileView extends StatefulWidget {
  final String sid, path;
  final Future<J>? data;
  const FileView(this.sid, this.path, {super.key, this.data});
  @override
  State<FileView> createState() => _FileViewState();
}

class _FileViewState extends State<FileView> {
  late final Future<J> f = widget.data ?? store.file(widget.sid, widget.path);

  bool busy = false;

  Future<void> open(String path) async {
    setState(() => busy = true);
    String? err;
    try {
      err = await fo.openBytes(path.split('/').last, await store.fileBytes(widget.sid, path));
    } catch (e) {
      err = e is ApiError ? e.msg : '$e';
    }
    if (!mounted) return;
    setState(() => busy = false);
    if (err != null) toast(context, err);
  }

  String size(num b) => b < 1024 ? '$b B' : (b < 1 << 20 ? '${(b / 1024).toStringAsFixed(1)} KB' : '${(b / (1 << 20)).toStringAsFixed(1)} MB');

  @override
  Widget build(BuildContext context) {
    final c = col(context);
    return FutureBuilder<J>(
      future: f,
      builder: (context, snap) {
        final v = snap.data;
        final head = Padding(
          padding: const EdgeInsets.fromLTRB(14, 12, 6, 8),
          child: Row(children: [
            Expanded(child: Text('${v?['path'] ?? widget.path}', style: ts(context, w: FontWeight.w700), maxLines: 2, overflow: TextOverflow.ellipsis)),
            if (v != null) Text(size(v['size'] as num? ?? 0), style: ts(context, color: c.muted, size: 12.5)),
            IconButton(icon: Icon(Icons.close, size: 18, color: c.muted), onPressed: () => Navigator.pop(context)),
          ]),
        );
        final Widget content;
        if (snap.hasError) {
          content = Padding(padding: const EdgeInsets.all(14), child: Text(snap.error is ApiError ? (snap.error as ApiError).msg : '${snap.error}', style: ts(context, color: c.danger)));
        } else if (v == null) {
          content = Padding(padding: const EdgeInsets.all(14), child: SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2, color: c.muted)));
        } else if (v['binary'] == true) {
          content = Padding(
            padding: const EdgeInsets.all(14),
            child: Align(
              alignment: Alignment.centerLeft,
              child: TextButton(
                onPressed: busy ? null : () => open('${v['path']}'),
                child: Text(busy ? 'loading…' : 'open', style: ts(context, color: busy ? c.muted : c.accent)),
              ),
            ),
          );
        } else if (v['image'] != null) {
          content = Expanded(child: InteractiveViewer(maxScale: 6, child: Center(child: Image.memory(base64Decode('${v['data']}'), errorBuilder: (_, _, _) => Text('cannot show this image', style: ts(context, color: c.danger))))));
        } else {
          final text = '${v['text']}';
          final md = RegExp(r'\.(md|markdown)$', caseSensitive: false).hasMatch(widget.path);
          content = Expanded(
            child: SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(14, 0, 14, 14),
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                if (v['diff'] == true)
                  for (final l in text.split('\n'))
                    Container(
                      width: double.infinity,
                      color: l.startsWith('+') && !l.startsWith('+++') ? c.add : (l.startsWith('-') && !l.startsWith('---') ? c.del : null),
                      child: Text(l, style: ts(context, size: 12.5, color: l.startsWith('diff ') || l.startsWith('@@') || l.startsWith('index ') ? c.muted : null)),
                    )
                else
                  md ? Md(text) : SelectableText(text, style: ts(context, size: 12.5)),
                if (v['cut'] == true) Padding(padding: const EdgeInsets.only(top: 6), child: Text('… first 512 KB', style: ts(context, color: c.muted, size: 12.5))),
              ]),
            ),
          );
        }
        return Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [head, Divider(height: 1, color: c.border), content]);
      },
    );
  }
}

// --- long press on a turn's end: files back to before that turn (central made a snapshot)
void undoMenu(BuildContext context, J done) {
  final sid = store.current;
  final dn = (done['n'] as num?)?.toInt();
  if (sid == null || dn == null) return;
  final log = store.log;
  int? turn;
  for (final e in log) {
    if ((e['n'] as num? ?? 0) >= dn) break;
    if (e['t'] == 'user' && e['queued'] != true) turn = (e['n'] as num?)?.toInt();
  }
  if (turn == null || !log.any((e) => e['t'] == 'ckpt' && e['turn'] == turn)) return;
  final idle = store.session?['status'] == 'idle';
  sheet(
    context,
    (ctx) => SafeArea(
      child: Column(mainAxisSize: MainAxisSize.min, children: [
        ListTile(
          dense: true,
          enabled: idle,
          title: Text('undo files', style: ts(ctx, color: idle ? col(ctx).danger : col(ctx).muted)),
          onTap: () async {
            Navigator.pop(ctx);
            final ok = await showDialog<bool>(
              context: context,
              builder: (d) => AlertDialog(
                content: Text('Restore the files to before this turn? Changes made since then are lost.', style: ts(d)),
                actions: [
                  TextButton(onPressed: () => Navigator.pop(d, false), child: Text('Cancel', style: ts(d, color: col(d).muted))),
                  TextButton(onPressed: () => Navigator.pop(d, true), child: Text('Undo', style: ts(d, color: col(d).danger))),
                ],
              ),
            );
            if (ok == true && context.mounted) run(context, () => store.req('POST', '/api/sessions/${seg(sid)}/undo', {'n': turn}));
          },
        ),
      ]),
    ),
  );
}

String toolArg(J input) {
  if (input['questions'] is List) return (input['questions'] as List).map((q) => q['header'] ?? q['question']).join(', ');
  if (input['plan'] is String) return '';
  for (final k in const ['command', 'file_path', 'pattern', 'url', 'query', 'description', 'prompt', 'skill']) {
    if (input[k] is String) return input[k];
  }
  return input.isEmpty ? '' : jsonEncode(input);
}

class ItemView extends StatefulWidget {
  final Item it;
  const ItemView(this.it, {super.key});
  @override
  State<ItemView> createState() => _ItemViewState();
}

class _ItemViewState extends State<ItemView> {
  bool open = false;
  final tap = TapGestureRecognizer();
  final imgTaps = <String, TapGestureRecognizer>{};

  @override
  void dispose() {
    tap.dispose();
    for (final t in imgTaps.values) {
      t.dispose();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = col(context);
    final e = widget.it.ev;
    switch (e['t']) {
      case 'user':
        return Container(
          margin: const EdgeInsets.symmetric(vertical: 6),
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
          color: c.panel,
          width: double.infinity,
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            ListenableBuilder(listenable: imgChecked, builder: (context, _) => Text.rich(tagSpans('> ${agentNamed(e)}', ts(context, color: c.muted), c.accent, (img, n, name) {
              if (img) return ((e['images'] as num?) ?? 0) > 0;
              final at = '${e['text']}'.indexOf('\nAttached files:\n');
              return at >= 0 && name.isNotEmpty && '${e['text']}'.substring(at).contains(name.split(RegExp(r'[/\\]')).last.replaceAll(RegExp(r'[^\p{L}\p{N}._\- ()]', unicode: true), '_'));
            }, tapImg: (n) => imgTaps[n] ??= (TapGestureRecognizer()..onTap = () async {
                  final b = await thumb(n);
                  if (b != null && context.mounted) showFull(context, b);
                })))),
            if (e['imgs'] is List && (e['imgs'] as List).isNotEmpty) Thumbs([for (final n in e['imgs'] as List) '$n']),
          ]),
        );
      case 'text':
        return Bullet(color: c.text, child: Md('${e['text']}', onPath: (p) => openFile(context, p)));
      case 'tool':
        return _tool(context);
      case 'ask':
        return widget.it.done == null ? AskBox(e) : _askDone(context);
      case 'mode':
        return Padding(padding: const EdgeInsets.symmetric(vertical: 3), child: Text('  ${modeLabel(e['mode'])}', style: ts(context, color: modeColor(context, e['mode']), size: 12.5)));
      case 'diff':
        return InkWell(
          onTap: () {
            final sid = store.current;
            if (sid != null) openFile(context, 'changes', data: store.diff(sid, (e['turn'] as num).toInt()));
          },
          child: Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Text('  ${e['files']} ${e['files'] == 1 ? 'file' : 'files'} +${e['add']} −${e['del']}', style: ts(context, color: c.muted, size: 12.5)),
          ),
        );
      case 'undo':
        return Padding(
          padding: const EdgeInsets.only(bottom: 8),
          child: Text('✻ files restored (${e['changed']} changed, ${e['deleted']} removed)', style: ts(context, color: c.muted, size: 12.5)),
        );
      case 'done':
        final ms = (e['ms'] as num? ?? 0).toInt();
        return GestureDetector(
          onLongPress: () => undoMenu(context, e),
          onSecondaryTap: () => undoMenu(context, e),
          child: Padding(
            padding: const EdgeInsets.only(top: 2, bottom: 8),
            child: Text(e['ok'] == false ? '✻ ${e['text'] ?? 'failed'}' : '✻ ${ms < 60000 ? '${(ms / 1000).toStringAsFixed(1)}s' : '${ms ~/ 60000}m ${(ms % 60000) ~/ 1000}s'}',
                style: ts(context, color: e['ok'] == false ? c.danger : c.muted, size: 12.5)),
          ),
        );
      case 'aq_done':
        final qs = jlist(e['questions']);
        final a = e['answers'] is Map ? (e['answers'] as Map) : null;
        return Bullet(
          color: a == null ? c.muted : c.ok,
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(a == null ? 'Question skipped' : 'User answered', style: ts(context, w: FontWeight.w700)),
            for (final q in qs)
              Padding(
                padding: const EdgeInsets.only(top: 2),
                child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text('└ ', style: ts(context, color: c.muted)),
                  Expanded(
                    child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                      Text('${q['question']}', style: ts(context, color: c.muted, size: 12.5)),
                      if (a != null) Text('> ${a[q['question']] ?? ''}', style: ts(context, size: 12.5, w: FontWeight.w700)),
                    ]),
                  ),
                ]),
              ),
          ]),
        );
      case 'clear':
        return Padding(padding: const EdgeInsets.only(bottom: 8), child: Text('✻ conversation cleared', style: ts(context, color: c.muted, size: 12.5)));
      case 'error':
        return Bullet(color: c.danger, child: Text('${e['text']}', style: ts(context, color: c.danger)));
    }
    return const SizedBox.shrink();
  }

  Widget _askDone(BuildContext context) {
    final c = col(context);
    final d = widget.it.done!;
    if (d['allow'] == true && d['always'] != true) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.only(left: 18, bottom: 4),
      child: Text(d['allow'] == true ? '└ allowed for this session' : '└ ${d['why'] ?? 'denied'}', style: ts(context, color: d['allow'] == true ? c.muted : c.danger, size: 12.5)),
    );
  }

  Widget _tool(BuildContext context) {
    final c = col(context);
    final e = widget.it.ev, r = widget.it.result;
    final input = jmap(e['input']);
    final name = '${e['name']}';
    final color = r == null ? c.muted : (r['ok'] == true ? c.ok : c.danger);
    var out = '${r?['text'] ?? ''}'.trimRight();
    if (name == 'AskUserQuestion' && r?['ok'] == true) return _answered(context, input, out);
    // --- an agent row shows its own line, claude's launch/handback boilerplate stays hidden
    final ag = agentOf('${e['id']}');
    if ((name == 'Agent' || name == 'Task') && ag != null) out = '';
    final lines = out.isEmpty ? <String>[] : out.split('\n');
    return InkWell(
      onTap: () => setState(() => open = !open),
      child: Bullet(
        color: ag != null && ag['status'] == 'running' ? c.accent : color,
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text.rich(
            TextSpan(children: [
              TextSpan(text: ag != null ? '${ag['kind']}' : name, style: ts(context, w: FontWeight.w700, color: ag != null ? c.accent : null)),
              TextSpan(text: '(', style: ts(context)),
              TextSpan(
                text: toolArg(input),
                style: ts(context),
                recognizer: input['file_path'] is String ? (tap..onTap = () => openFile(context, input['file_path'])) : null,
                mouseCursor: input['file_path'] is String ? SystemMouseCursors.click : null,
              ),
              TextSpan(text: ')', style: ts(context)),
            ]),
            maxLines: open ? null : 3,
            overflow: open ? TextOverflow.visible : TextOverflow.ellipsis,
          ),
          if (name == 'Edit' || name == 'Write' || name == 'MultiEdit') _diff(context, input),
          if (agentOf('${e['id']}') case final a?)
            Padding(
              padding: const EdgeInsets.only(top: 2),
              child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text('└ ', style: ts(context, color: c.muted)),
                Expanded(child: Text(agentLine(a), style: ts(context, color: a['status'] == 'failed' ? c.danger : c.muted, size: 12.5))),
              ]),
            ),
          if (lines.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 2),
              child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text('└ ', style: ts(context, color: c.muted)),
                Expanded(
                  child: Text(
                    open || lines.length <= 3 ? out : '${lines.take(3).join('\n')}\n… +${lines.length - 3} lines',
                    style: ts(context, color: r?['ok'] == false ? c.danger : c.muted, size: 12.5),
                  ),
                ),
              ]),
            ),
        ]),
      ),
    );
  }

  // --- picked answers stay in the log: question -> answer, like claude code
  Widget _answered(BuildContext context, J input, String out) {
    final c = col(context);
    final qs = jlist(input['questions']);
    String pick(String q) {
      final at = out.indexOf('"$q"="');
      if (at < 0) return '';
      final from = at + q.length + 4;
      final end = RegExp(r'"(?:, "|\. |\.?$)').firstMatch(out.substring(from));
      return out.substring(from, end == null ? out.length : from + end.start);
    }

    return InkWell(
      onTap: () => setState(() => open = !open),
      child: Bullet(
      color: c.ok,
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text('User answered', style: ts(context, w: FontWeight.w700)),
        for (final q in qs)
          Padding(
            padding: const EdgeInsets.only(top: 2),
            child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text('└ ', style: ts(context, color: c.muted)),
              Expanded(
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text('${q['question']}', style: ts(context, color: c.muted, size: 12.5), maxLines: open ? null : 2, overflow: open ? TextOverflow.visible : TextOverflow.ellipsis),
                  Text('> ${pick('${q['question']}')}', style: ts(context, size: 12.5, w: FontWeight.w700)),
                ]),
              ),
            ]),
          ),
      ]),
    ),
    );
  }

  Widget _diff(BuildContext context, J input) {
    final c = col(context);
    final del = '${input['old_string'] ?? ''}', add = '${input['new_string'] ?? input['content'] ?? ''}';
    final rows = <(String, Color)>[
      if (del.isNotEmpty) for (final l in del.split('\n')) ('- $l', c.del),
      if (add.isNotEmpty) for (final l in add.split('\n')) ('+ $l', c.add),
    ];
    final show = open ? rows : rows.take(8).toList();
    return Padding(
      padding: const EdgeInsets.only(top: 4),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        for (final (t, bg) in show) Container(color: bg, padding: const EdgeInsets.symmetric(horizontal: 4), child: Text(t, style: ts(context, size: 12.5), maxLines: open ? null : 1, overflow: open ? TextOverflow.visible : TextOverflow.ellipsis)),
        if (rows.length > show.length) Text('… +${rows.length - show.length} lines', style: ts(context, color: c.muted, size: 12.5)),
      ]),
    );
  }
}
