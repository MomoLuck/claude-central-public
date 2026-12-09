import 'dart:async';
import 'dart:math';

import 'package:flutter/material.dart';

import 'app.dart';
import 'store.dart';
import 'theme.dart';
import 'ui.dart';

// --- subagents + background shells of the open session, from centrald's task events
J? agentOf(String toolId) {
  for (final a in jlist(store.session?['agents'])) {
    if (a['tool'] == toolId) return a;
  }
  return null;
}

String _dur(num ms) {
  final s = ms ~/ 1000;
  return s < 60 ? '${s}s' : '${s ~/ 60}m ${s % 60}s';
}

String agentLine(J a) {
  final run = a['status'] == 'running';
  final parts = <String>[
    if (!run) '${a['status'] == 'completed' ? 'done' : a['status']}',
    if ((a['tools'] as num? ?? 0) > 0) '${a['tools']} ${a['tools'] == 1 ? 'tool' : 'tools'}',
    if ((a['tokens'] as num? ?? 0) > 0) '${((a['tokens'] as num) / 1000).toStringAsFixed((a['tokens'] as num) < 10000 ? 1 : 0)}k tokens',
    if ((a['ms'] as num? ?? 0) > 0) _dur(a['ms'] as num),
  ];
  final last = run && '${a['last'] ?? ''}'.isNotEmpty ? '\n${a['last']}' : '';
  return '${parts.isEmpty ? 'starting' : parts.join(', ')}$last';
}

// --- running agents under the status line like claude code, main first, so bash rows can't push them out of sight
String agentTime(J a) {
  final start = a['start'] as num? ?? 0;
  if (a['status'] == 'running' && start > 0) return _dur(max(0, DateTime.now().millisecondsSinceEpoch - start));
  final ms = (a['ms'] as num? ?? 0) > 0 ? (a['ms'] as num) : max(0, DateTime.now().millisecondsSinceEpoch - start);
  return _dur(ms);
}

String agentTokens(J a) {
  final t = a['tokens'] as num? ?? 0;
  return t > 0 ? '↓ ${(t / 1000).toStringAsFixed(1)}k tokens' : '';
}

// --- ticks once a second so the timers of running agents count live, no ticking without agents
bool _agentsRun() => jlist(store.session?['agents']).any((a) => a['status'] == 'running');
Widget agentStrip(BuildContext context) => _agentsRun() ? const _AgentStrip() : const SizedBox.shrink();

class _AgentStrip extends StatefulWidget {
  const _AgentStrip();
  @override
  State<_AgentStrip> createState() => _AgentStripState();
}

class _AgentStripState extends State<_AgentStrip> {
  late final Timer _tick;

  @override
  void initState() {
    super.initState();
    _tick = Timer.periodic(const Duration(seconds: 1), (_) => setState(() {}));
  }

  @override
  void dispose() {
    _tick.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => _agentStrip(context);
}

Widget _agentStrip(BuildContext context) {
  final c = col(context);
  final s = store.session;
  final run = jlist(s?['agents']).where((a) => a['status'] == 'running').toList();
  if (run.isEmpty) return const SizedBox.shrink();
  final show = run.length > 5 ? run.sublist(run.length - 4) : run;
  Widget line(String dot, Color dc, List<InlineSpan> left, String right) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 1),
        child: Row(children: [
          SizedBox(width: 18, child: Text(dot, style: ts(context, color: dc, size: 12.5))),
          Expanded(child: Text.rich(TextSpan(children: left), maxLines: 1, overflow: TextOverflow.ellipsis)),
          if (right.isNotEmpty) Padding(padding: const EdgeInsets.only(left: 10), child: Text(right, style: ts(context, color: c.muted, size: 12))),
        ]),
      );
  return InkWell(
    onTap: () => agentsSheet(context),
    child: Padding(
      padding: const EdgeInsets.fromLTRB(8, 0, 8, 6),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        line('●', s?['status'] == 'running' ? c.text : c.muted, [TextSpan(text: 'main', style: ts(context, w: FontWeight.w700, size: 12.5))], ''),
        for (final a in show)
          line('○', c.muted, [
            TextSpan(text: '${a['kind']}', style: ts(context, size: 12.5)),
            TextSpan(text: '  ${a['desc'] ?? ''}', style: ts(context, color: c.muted, size: 12.5)),
          ], [agentTime(a), agentTokens(a)].where((x) => x.isNotEmpty).join(' · ')),
        if (run.length > show.length) Padding(padding: const EdgeInsets.only(left: 18), child: Text('+${run.length - show.length} more', style: ts(context, color: c.muted, size: 12))),
      ]),
    ),
  );
}

// --- tap a row: its last tool calls fold out underneath
Future<void> agentsSheet(BuildContext context) {
  final open = ValueNotifier<String?>(null);
  return sheet(context, (ctx) => ListenableBuilder(
      listenable: Listenable.merge([store, open]),
      builder: (ctx, _) {
        final c = col(ctx);
        final list = jlist(store.session?['agents']).reversed.toList();
        return SafeArea(
          child: ListView(shrinkWrap: true, padding: const EdgeInsets.fromLTRB(18, 16, 18, 18), children: [
            Text('Agents', style: ts(ctx, w: FontWeight.w700, size: 14.5)),
            const SizedBox(height: 10),
            for (final a in list)
              InkWell(
                onTap: (a['calls'] as List?)?.isNotEmpty ?? false ? () => open.value = open.value == '${a['id']}' ? null : '${a['id']}' : null,
                child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 7),
                child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Padding(
                    padding: const EdgeInsets.only(top: 6, right: 10),
                    child: Container(
                        width: 7,
                        height: 7,
                        decoration: BoxDecoration(
                            shape: BoxShape.circle,
                            color: switch (a['status']) { 'running' => c.accent, 'completed' => c.ok, 'failed' => c.danger, _ => c.muted })),
                  ),
                  Expanded(
                    child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                      Text.rich(TextSpan(children: [
                        TextSpan(text: '${a['kind']}', style: ts(ctx, w: FontWeight.w700, size: 13)),
                        TextSpan(text: '  ${a['desc']}', style: ts(ctx, size: 13)),
                      ])),
                      Text(agentLine(a), style: ts(ctx, color: a['status'] == 'failed' ? c.danger : c.muted, size: 12)),
                      if (a['status'] != 'running' && '${a['summary'] ?? ''}'.isNotEmpty) Text('${a['summary']}', style: ts(ctx, color: c.muted, size: 12), maxLines: 3, overflow: TextOverflow.ellipsis),
                      if (open.value == '${a['id']}')
                        Padding(
                          padding: const EdgeInsets.only(top: 5),
                          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                            for (final t in ((a['calls'] as List?) ?? const []).reversed)
                              Text.rich(TextSpan(children: [TextSpan(text: '●  ', style: ts(ctx, color: c.muted, size: 7)), TextSpan(text: '$t', style: ts(ctx, color: c.muted, size: 12))]), maxLines: 1, overflow: TextOverflow.ellipsis),
                          ]),
                        ),
                    ]),
                  ),
                ]),
              ),
              ),
          ]),
        );
      },
    ));
}

// --- '[Image #k]' in a sent message -> '[Image: name]' of the k-th stored picture, like in the prompt
String agentNamed(J e) {
  final names = e['imgs'] is List ? e['imgs'] as List : const [];
  return '${e['text']}'.replaceAllMapped(RegExp(r'\[Image #(\d+)\]'), (m) {
    final k = int.parse(m[1]!);
    return k >= 1 && k <= names.length ? '[Image: ${names[k - 1]}]' : m[0]!;
  });
}
