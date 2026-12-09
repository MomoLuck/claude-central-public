import 'dart:async';
import 'dart:math';

import 'package:flutter/material.dart';

import 'app.dart';
import 'fmt.dart';
import 'routes.dart';
import 'session_menu.dart';
import 'store.dart';
import 'theme.dart';
import 'ui.dart';
import 'usage.dart';

Color appStateColor(BuildContext context, String s) => upColor(col(context), s);

// --- response time over 24h, gaps where nothing was measured
class _Spark extends CustomPainter {
  final List<num?> v;
  final Color line;
  _Spark(this.v, this.line);

  @override
  void paint(Canvas canvas, Size s) {
    final top = v.whereType<num>().fold<num>(1, max).toDouble();
    final p = Paint()
      ..color = line
      ..strokeWidth = 1.5
      ..style = PaintingStyle.stroke
      ..strokeJoin = StrokeJoin.round;
    final path = Path();
    var open = false;
    for (final (i, x) in v.indexed) {
      if (x == null) {
        open = false;
        continue;
      }
      final o = Offset(v.length < 2 ? 0 : s.width * i / (v.length - 1), s.height - 1 - (s.height - 2) * x / top);
      open ? path.lineTo(o.dx, o.dy) : path.moveTo(o.dx, o.dy);
      open = true;
    }
    canvas.drawPath(path, p);
  }

  @override
  bool shouldRepaint(_Spark o) => o.v != v || o.line != line;
}

class AppPage extends StatefulWidget {
  final String id;
  const AppPage(this.id, {super.key});
  @override
  State<AppPage> createState() => _AppPageState();
}

class _AppPageState extends State<AppPage> {
  J? a;
  // central's history of this app, newest first
  List<J> events = [];
  Timer? t;
  bool refreshing = false, week = false;
  int? slot;
  final scroll = ScrollController();

  @override
  void initState() {
    super.initState();
    load();
  }

  @override
  void dispose() {
    t?.cancel();
    scroll.dispose();
    super.dispose();
  }

  bool get jobRunning => a?['job'] is Map && (a!['job'] as Map)['done'] == null;

  // --- every 5s, every 1.5s while an action runs
  Future<void> load() async {
    t?.cancel();
    try {
      final r = jmap(await store.req('GET', '/api/apps/${seg(widget.id)}'));
      if (mounted) setState(() => a = r);
    } catch (e) {
      if (mounted && a == null) toast(context, e);
    }
    try {
      final l = jmap(await store.req('GET', '/api/apps/${seg(widget.id)}/log'));
      if (mounted) setState(() => events = jlist(l['events']));
    } catch (_) {}
    if (mounted) t = Timer(Duration(milliseconds: jobRunning ? 1500 : 5000), load);
  }

  Future<void> refresh() async {
    setState(() => refreshing = true);
    try {
      final r = jmap(await store.req('POST', '/api/apps/${seg(widget.id)}/refresh'));
      if (mounted) setState(() => a = r);
    } catch (e) {
      if (mounted) toast(context, e);
    }
    if (mounted) setState(() => refreshing = false);
  }

  // --- visible plan-mode session, prefilled with status + log; starts only on the sheet's Start
  bool diagnosing = false;
  // --- stopped on purpose: no alert, no autofix until it runs again
  Future<void> planned(bool on) async {
    await run(context, () async {
      final r = jmap(await store.req('POST', '/api/apps/${seg(widget.id)}/planned', {'on': on}));
      if (mounted) setState(() => a = r);
    });
  }

  Future<void> diagnose() async {
    setState(() => diagnosing = true);
    try {
      final r = jmap(await store.req('POST', '/api/apps/${seg(widget.id)}/diagnose'));
      if (mounted) await newSession(context, name: '${r['name']}', mode: 'plan', model: 'haiku', prompt: '${r['prompt']}');
    } catch (e) {
      if (mounted) toast(context, e);
    } finally {
      if (mounted) setState(() => diagnosing = false);
    }
  }

  // --- autonomous session in 'chores' that looks at the warnings
  Future<void> chores(String level) async {
    try {
      await store.startJob('/api/apps/${seg(widget.id)}/chore?level=$level');
      urls.apply('/s/${store.current}');
    } catch (e) {
      if (mounted) toast(context, e);
    }
  }

  Future<void> act(J x) async {
    if ('${x['confirm'] ?? ''}'.isNotEmpty && !await uiConfirm(context, '${x['confirm']}', '${x['label']}')) return;
    if (!mounted) return;
    await run(context, () => store.req('POST', '/api/apps/${seg(widget.id)}/run', {'action': x['id']}));
    await load();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (scroll.hasClients) scroll.animateTo(scroll.position.maxScrollExtent, duration: const Duration(milliseconds: 300), curve: Curves.easeOut);
    });
  }

  @override
  Widget build(BuildContext context) {
    final c = col(context);
    final a = this.a;
    final st = '${a?['state'] ?? 'unknown'}';
    final s = jmap(a?['status']);
    final job = a?['job'] is Map ? jmap(a!['job']) : null;
    final acts = jlist(a?['actions']);
    final ms = (a?['ms'] as List? ?? const []).map((x) => x is num ? x : null).toList();
    final known = ms.whereType<num>().toList();
    final can = store.role == 'phone' && !jobRunning;
    final off = st == 'off';
    final trouble = !off && (st == 'down' || '${a?['error'] ?? ''}'.isNotEmpty || jlist(s['notes']).any((n) => n['level'] == 'error'));
    final warns = !off && jlist(s['notes']).any((n) => n['level'] == 'warn');
    final errs = !off && jlist(s['notes']).any((n) => n['level'] == 'error');
    return Scaffold(
      appBar: AppBar(
        titleSpacing: barSpacing(context),
        title: Text('${a?['name'] ?? widget.id}'),
        actions: [IconButton(tooltip: 'Check now', onPressed: refreshing ? null : refresh, icon: refreshing ? uiSpin(context) : const Icon(Icons.refresh, size: 20))],
      ),
      body: a == null
          ? Center(child: uiSpin(context))
          : narrow(ListView(controller: scroll, padding: const EdgeInsets.fromLTRB(16, 0, 16, 32), children: [
              const SizedBox(height: 16),
              uiCard(context, [
                // --- the address is the headline row, its state on the right
                uiKv(context, '${a['subtitle'] ?? a['name'] ?? ''}', st, lead: uiDot(appStateColor(context, st))),
                // problems right under the state, before the plain values
                if ('${a['error'] ?? ''}'.isNotEmpty) uiRow(context, icon: Icons.error_outline_rounded, iconColor: c.danger, title: Text('${a['error']}', style: ts(context, color: c.danger, size: 12.5))),
                for (final n in jlist(s['notes']))
                  uiRow(
                    context,
                    minH: 44,
                    icon: switch (off ? 'info' : n['level']) { 'error' => Icons.error_outline_rounded, 'warn' => Icons.warning_amber_rounded, _ => Icons.info_outline_rounded },
                    iconColor: switch (off ? 'info' : n['level']) { 'error' => c.danger, 'warn' => c.warn, _ => c.muted },
                    title: Text('${n['text']}', style: ts(context, size: 12.5)),
                  ),
                if (a['version'] != null) uiKv(context, 'Version', '${a['version']}'),
                for (final m in jlist(s['metrics']))
                  uiRow(
                    context,
                    minH: 46,
                    title: Text('${m['label']}', style: ts(context)),
                    // long values wrap in their half instead of squeezing the label
                    trail: ConstrainedBox(
                      constraints: BoxConstraints(maxWidth: min(300, MediaQuery.sizeOf(context).width * .5)),
                      // --- value red/amber only when the adapter says so, pct as a small usage bar next to it
                      child: Row(mainAxisSize: MainAxisSize.min, children: [
                        Flexible(
                          child: Text('${m['value']}', textAlign: TextAlign.right, style: ts(context, color: switch (m['level']) { 'error' => c.danger, 'warn' => c.warn, _ => c.muted })),
                        ),
                        if (m['pct'] is num) ...[
                          const SizedBox(width: 10),
                          Container(
                            width: 44,
                            height: 5,
                            decoration: BoxDecoration(color: c.bg, borderRadius: BorderRadius.circular(3)),
                            alignment: Alignment.centerLeft,
                            child: FractionallySizedBox(
                              widthFactor: ((m['pct'] as num) / 100).clamp(0, 1).toDouble(),
                              heightFactor: 1,
                              child: DecoratedBox(
                                decoration: BoxDecoration(
                                  color: m['level'] == 'error' || (m['pct'] as num) >= 95 ? c.danger : ((m['pct'] as num) >= 85 ? c.warn : c.muted),
                                  borderRadius: BorderRadius.circular(3),
                                ),
                              ),
                            ),
                          ),
                        ],
                      ]),
                    ),
                  ),
              ]),
              uiLabel(context, 'Uptime'),
              uiCard(context, [
                Padding(
                  padding: const EdgeInsets.fromLTRB(14, 4, 6, 14),
                  child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                    Row(children: [
                      Expanded(
                        child: Builder(builder: (context) {
                          final bars = (week ? a['bars7'] : a['bars']) as List? ?? const [];
                          if (slot == null || slot! >= bars.length) return Text('${pctText(week ? a['up7'] : a['up24'])} up', style: ts(context, w: FontWeight.w700));
                          final v = bars[slot!];
                          return Text('${usageSlot(slot!, bars.length, week ? 7 * 86400000 : 86400000)}  ${v is num ? pctText((v * 1000).round() / 10) : 'no data'}', style: ts(context, size: 12.5, w: FontWeight.w700));
                        }),
                      ),
                      for (final (w, l) in const [(false, '24h'), (true, '7d')])
                        InkWell(
                          borderRadius: BorderRadius.circular(8),
                          onTap: () => setState(() {
                            week = w;
                            slot = null;
                          }),
                          child: Padding(padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 10), child: Text(l, style: ts(context, size: 12.5, color: week == w ? c.text : c.muted, w: week == w ? FontWeight.w700 : null))),
                        ),
                    ]),
                    Padding(
                      padding: const EdgeInsets.only(right: 8),
                      child: upBar(context, (week ? a['bars7'] : a['bars']) as List? ?? const [], h: 22, sel: slot, onPick: (i) => setState(() => slot = slot == i ? null : i)),
                    ),
                  ]),
                ),
                if (known.isNotEmpty && st == 'up')
                  Padding(
                    padding: const EdgeInsets.fromLTRB(14, 10, 14, 12),
                    child: Row(children: [
                      Text('Response time', style: ts(context)),
                      const SizedBox(width: 16),
                      // --- a curve only says something with a few points, before that just the number
                      Expanded(child: known.length >= 6 ? SizedBox(height: 22, child: CustomPaint(painter: _Spark(ms, c.accent))) : const SizedBox()),
                      const SizedBox(width: 12),
                      Text('${known.last} ms', style: ts(context, color: c.muted)),
                    ]),
                  ),
              ]),
              if (acts.isNotEmpty || trouble || warns || off) ...[
                uiLabel(context, 'Actions'),
                uiCard(context, [
                  if (st == 'down' || off)
                    uiRow(
                      context,
                      minH: 48,
                      title: Text(off ? 'Watch again' : 'Stopped on purpose', style: ts(context, color: store.role == 'phone' ? c.text : c.muted)),
                      onTap: store.role == 'phone' ? () => planned(!off) : null,
                    ),
                  if (trouble)
                    uiRow(
                      context,
                      minH: 48,
                      title: Text('Diagnose', style: ts(context, color: store.role == 'phone' ? c.text : c.muted)),
                      trail: diagnosing ? uiSpin(context) : null,
                      onTap: store.role == 'phone' && !diagnosing ? diagnose : null,
                    ),
                  if (errs)
                    uiRow(
                      context,
                      minH: 48,
                      title: Text('Fix errors', style: ts(context, color: store.role == 'phone' ? c.text : c.muted)),
                      onTap: store.role == 'phone' ? () => chores('error') : null,
                    ),
                  if (warns)
                    uiRow(
                      context,
                      minH: 48,
                      title: Text('Fix warnings', style: ts(context, color: store.role == 'phone' ? c.text : c.muted)),
                      onTap: store.role == 'phone' ? () => chores('warn') : null,
                    ),
                  for (final x in acts)
                    uiRow(
                      context,
                      minH: 48,
                      title: Text('${x['label']}', style: ts(context, color: x['danger'] == true ? c.danger : (can ? c.text : c.muted))),
                      trail: jobRunning && job?['action'] == x['id'] ? uiSpin(context) : null,
                      onTap: can ? () => act(x) : null,
                    ),
                ]),
              ],
              if (job != null) ...[
                const SizedBox(height: 10),
                uiCard(context, [
                  uiRow(
                    context,
                    minH: 44,
                    title: Text('${acts.where((x) => x['id'] == job['action']).firstOrNull?['label'] ?? job['action']}', style: ts(context, size: 12.5)),
                    trail: Text(job['done'] == null ? 'running' : '${job['ok'] == true ? 'done' : 'failed'} ${ago((job['done'] as num).toInt()) == 'now' ? 'just now' : '${ago((job['done'] as num).toInt())} ago'}', style: ts(context, size: 12, color: job['done'] == null || job['ok'] == true ? c.muted : c.danger)),
                  ),
                  if ('${job['output'] ?? ''}'.isNotEmpty)
                    Container(
                      width: double.infinity,
                      constraints: const BoxConstraints(maxHeight: 320),
                      color: c.bg,
                      padding: const EdgeInsets.all(12),
                      child: SingleChildScrollView(
                        child: SingleChildScrollView(scrollDirection: Axis.horizontal, child: SelectableText('${job['output']}', style: ts(context, size: 12))),
                      ),
                    ),
                ]),
              ],
              if (events.isNotEmpty) ...[
                uiLabel(context, 'Log'),
                uiCard(context, [
                  for (final e in events.take(6)) _evRow(context, e),
                  if (events.length > 6)
                    uiRow(
                      context,
                      minH: 44,
                      title: Text('All ${events.length}', style: ts(context, size: 12.5)),
                      trail: Icon(Icons.chevron_right_rounded, size: 20, color: c.muted),
                      onTap: () => Navigator.of(context).push(pageRoute(_AppLogPage('${a['name'] ?? widget.id}', events))),
                    ),
                ]),
              ],
            ])),
    );
  }
}

// --- one line of an app's history: time, what happened; actions open their output
Widget _evRow(BuildContext context, J e) {
  final c = col(context);
  final t = DateTime.fromMillisecondsSinceEpoch((e['t'] as num? ?? 0).toInt());
  final when = '${t.day}.${t.month}. ${hm(t)}';
  final notes = jlist(e['notes']);
  final (String text, Color? color) = switch (e['k']) {
    'state' => (
        [if (e['s'] != 'up' || notes.isEmpty) '${e['s']}', for (final n in notes) '${n['text']}'].join(', '),
        e['s'] == 'down' ? c.danger : (notes.any((n) => n['level'] == 'warn') ? c.warn : null)
      ),
    'action' => ('${e['text']} ${e['ok'] == true ? 'done' : 'failed'} (${e['secs']}s)', e['ok'] == true ? null : c.danger),
    _ => ('${e['text']}', c.muted),
  };
  final out = '${e['out'] ?? ''}';
  return uiRow(
    context,
    minH: 40,
    title: Text(text, style: ts(context, size: 12.5, color: color), maxLines: 3, overflow: TextOverflow.ellipsis),
    trail: Text(when, style: ts(context, size: 11.5, color: c.muted)),
    onTap: out.isEmpty
        ? null
        : () => sheet(
              context,
              (d) => SafeArea(
                child: Container(
                  width: double.infinity,
                  constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(d).height * .7),
                  padding: const EdgeInsets.all(14),
                  child: SingleChildScrollView(child: SingleChildScrollView(scrollDirection: Axis.horizontal, child: SelectableText(out, style: ts(d, size: 12)))),
                ),
              ),
            ),
  );
}

// --- the whole 7 days
class _AppLogPage extends StatelessWidget {
  final String name;
  final List<J> events;
  const _AppLogPage(this.name, this.events);

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(titleSpacing: barSpacing(context), title: Text('$name log')),
        body: narrow(ListView(padding: const EdgeInsets.fromLTRB(16, 16, 16, 32), children: [
          uiCard(context, [for (final e in events) _evRow(context, e)]),
        ])),
      );
}
