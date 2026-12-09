import 'dart:async';

import 'package:flutter/material.dart';

import 'app.dart';
import 'fmt.dart';
import 'item_view.dart';
import 'md.dart';
import 'routes.dart';
import 'session_menu.dart';
import 'store.dart';
import 'theme.dart';
import 'ui.dart';

// --- hosts central can ssh into
// --- morning card: per session what happened during the quiet hours
class MorningPage extends StatefulWidget {
  const MorningPage({super.key});
  @override
  State<MorningPage> createState() => _MorningPageState();
}

class _MorningPageState extends State<MorningPage> {
  @override
  void initState() {
    super.initState();
    store.fetchMorning();
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(listenable: Listenable.merge([store, fixesOpen]), builder: (context, _) => _build(context));

  Widget _build(BuildContext context) {
    final c = col(context);
    void session(String id) => urls.openFrom('/morning', id);
    Text line(String t, {Color? color}) => Text(t, style: ts(context, color: color), maxLines: 3, overflow: TextOverflow.ellipsis);
    return Scaffold(
      appBar: AppBar(titleSpacing: barSpacing(context), title: const Text('Last night')),
      body: narrow(ListView(padding: const EdgeInsets.fromLTRB(16, 0, 16, 32), children: [
        for (final s in store.morning) ...[
          uiLabel(context, '${s['name']}', trail: '${s['turns']} ${s['turns'] == 1 ? 'turn' : 'turns'}'),
          uiCard(context, [
            uiRow(
              context,
              title: Row(children: [uiDot(statusColor(context, store.sessions.firstWhere((x) => x['id'] == s['id'], orElse: () => s))), Text('${s['status']}', style: ts(context))]),
              trail: Icon(Icons.chevron_right_rounded, size: 20, color: c.muted),
              onTap: () => session('${s['id']}'),
            ),
            if (s['diff'] is Map)
              uiRow(
                context,
                icon: Icons.difference_outlined,
                title: Text('${s['diff']['files']} ${s['diff']['files'] == 1 ? 'file' : 'files'} +${s['diff']['add']} −${s['diff']['del']}', style: ts(context)),
                onTap: () => openFile(context, 'changes', session: '${s['id']}', data: store.diff('${s['id']}', (s['diff']['from'] as num).toInt(), to: (s['diff']['to'] as num).toInt())),
              ),
            if (s['handoff'] != null)
              uiRow(context, icon: Icons.description_outlined, title: Text('HANDOFF.md', style: ts(context)), onTap: () => openFile(context, '${s['handoff']}', session: '${s['id']}')),
            for (final p in s['perms'] as List? ?? const []) uiRow(context, icon: Icons.lock_outline_rounded, iconColor: c.warn, title: line('Allow $p?'), onTap: () => session('${s['id']}')),
            for (final q in s['asks'] as List? ?? const []) uiRow(context, icon: Icons.help_outline_rounded, iconColor: c.warn, title: line('$q'), onTap: () => session('${s['id']}')),
          ]),
        ],
      ])),
    );
  }
}

// --- reports of one job folder: newest first, each session's last message as a card
class ReportPage extends StatefulWidget {
  final String folder;
  const ReportPage(this.folder, {super.key});
  @override
  State<ReportPage> createState() => _ReportPageState();
}

class _ReportPageState extends State<ReportPage> {
  String sig = '';
  bool loading = false, again = false;

  List<J> get list => store.sessions.where((s) => folderOf(s) == widget.folder).toList()..sort((a, b) => ((b['updated'] ?? 0) as num).compareTo((a['updated'] ?? 0) as num));

  @override
  void initState() {
    super.initState();
    store.addListener(changed);
    changed();
  }

  @override
  void dispose() {
    store.removeListener(changed);
    // everything shown counts as read once the page is left
    final l = list;
    Future.microtask(() => store.markReports(l));
    super.dispose();
  }

  // --- a session in the folder changed: fetch the texts again, a running one at most once a second
  void changed() {
    final g = list.map((s) => '${s['id']}:${s['updated']}').join(',');
    if (g == sig) return;
    sig = g;
    if (loading) {
      again = true;
      return;
    }
    load();
  }

  Future<void> load() async {
    loading = true;
    try {
      await store.fetchReports(list.map((s) => '${s['id']}').toList());
    } catch (_) {}
    await Future.delayed(const Duration(seconds: 1));
    loading = false;
    if (again && mounted) {
      again = false;
      load();
    }
  }

  static String when(int ms) => stamp(ms);

  @override
  Widget build(BuildContext context) => ListenableBuilder(listenable: store, builder: (context, _) => _build(context));

  Widget _build(BuildContext context) {
    final c = col(context);
    Widget card(J s) {
      final text = '${store.reportTexts['${s['id']}']?['text'] ?? ''}';
      final busy = s['status'] == 'running' || s['status'] == 'waiting' || (s['pending'] ?? 0) > 0 ? stateColor(context, s) : null;
      final dot = busy ?? (store.reportUnread(s) ? (s['end'] == 'error' ? c.danger : c.ok) : null);
      return Padding(
        padding: const EdgeInsets.only(top: 12),
        child: Material(
          color: c.panel,
          shape: RoundedRectangleBorder(side: BorderSide(color: c.border), borderRadius: BorderRadius.circular(12)),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: () {
              store.markReports([s]);
              urls.openFrom('/reports/${Uri.encodeComponent(widget.folder)}', '${s['id']}');
            },
            onLongPress: () => sessionActions(context, s),
            onSecondaryTapUp: (d) => sessionActions(context, s, d.globalPosition),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(14, 12, 14, 14),
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Row(children: [
                  if (dot != null) uiDot(dot),
                  Expanded(child: Text('${s['name']}', style: ts(context, w: FontWeight.w700), overflow: TextOverflow.ellipsis)),
                  Text(when(((s['updated'] ?? 0) as num).toInt()), style: ts(context, color: c.muted, size: 11.5)),
                ]),
                if (text.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(top: 8),
                    child: Md(text, onCheck: (line, src, done) => store.checkReport('${s['id']}', line, src, done).catchError((Object e) {
                      if (context.mounted) toast(context, e);
                    })),
                  ),
              ]),
            ),
          ),
        ),
      );
    }
    return Scaffold(
      appBar: AppBar(titleSpacing: barSpacing(context), title: Text(folderLabel(widget.folder))),
      body: narrow(ListView(padding: const EdgeInsets.fromLTRB(16, 4, 16, 32), children: [for (final s in list) card(s)])),
    );
  }
}
