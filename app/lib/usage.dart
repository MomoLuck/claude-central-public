import 'dart:async';
import 'dart:math';

import 'package:flutter/material.dart';

import 'app.dart';
import 'fmt.dart';
import 'store.dart';
import 'theme.dart';
import 'ui.dart';

// --- usage, same numbers as /usage, polled every 5s
class UsagePage extends StatefulWidget {
  const UsagePage({super.key});
  @override
  State<UsagePage> createState() => _UsagePageState();
}

class _UsagePageState extends State<UsagePage> {
  late final Timer t;
  int? pickDay;

  static String big(num n) => n >= 1e9 ? '${(n / 1e9).toStringAsFixed(1)}B' : n >= 1e6 ? '${(n / 1e6).toStringAsFixed(1)}M' : n >= 1e3 ? '${(n / 1e3).toStringAsFixed(1)}k' : '$n';

  // --- 24h / 7d side by side, tokens per day below (tap a bar = that day)
  // --- one quiet line per window: in / out / cache (read + write)
  Widget tokens(BuildContext context, J t) {
    final c = col(context);
    num v(String k) => t[k] as num? ?? 0;
    return Text.rich(TextSpan(style: ts(context, size: 12, color: c.muted), children: [
      for (final (k, n) in [('in', v('input')), ('out', v('output')), ('cache', v('cache_read') + v('cache_write'))]) ...[
        TextSpan(text: '$k '),
        TextSpan(text: big(n), style: ts(context, size: 12)),
        if (k != 'cache') const TextSpan(text: '   '),
      ],
    ]));
  }

  Widget activity(BuildContext context, J? day, J? week, J? tk) {
    final c = col(context);
    final days = jlist(tk?['days']);
    final top = days.fold<num>(1, (a, d) => max(a, d['total'] as num? ?? 0));
    const wd = ['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'];
    String label(J d) => wd[DateTime.fromMillisecondsSinceEpoch((d['start'] as num).toInt() + 86400000 - 1).weekday - 1];
    final sel = pickDay != null && pickDay! < days.length ? days[pickDay!] : null;
    Widget col2(String k, J? v, J? t) => Expanded(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(k, style: ts(context, color: c.muted, size: 12)),
            Text.rich(TextSpan(children: [
              TextSpan(text: '${v?['requests'] ?? '–'}', style: ts(context, size: 20, w: FontWeight.w700)),
              TextSpan(text: ' req', style: ts(context, color: c.muted, size: 12)),
            ])),
            if (v?['sessions'] != null) Text('${v!['sessions']} sessions', style: ts(context, color: c.muted, size: 12)),
            if (t?['total'] is num) Text('${big(t!['total'])} tokens', style: ts(context, color: c.muted, size: 12)),
            if (t?['input'] is num) Padding(padding: const EdgeInsets.only(top: 2), child: tokens(context, t!)),
          ]),
        );
    return Padding(
      padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Row(children: [col2('Last 24h', day, jmap(tk?['day'])), const SizedBox(width: 12), col2('Last 7d', week, jmap(tk?['week']))]),
        if (days.isNotEmpty) ...[
          const SizedBox(height: 16),
          Row(children: [
            Text('Tokens per day', style: ts(context, color: c.muted, size: 12)),
            const Spacer(),
            if (sel != null)
              Text.rich(TextSpan(children: [
                TextSpan(text: '${label(sel)}  ', style: ts(context, color: c.muted, size: 12)),
                TextSpan(text: big(sel['total'] as num? ?? 0), style: ts(context, size: 12, w: FontWeight.w700)),
              ])),
          ]),
          const SizedBox(height: 8),
          SizedBox(
            height: 48,
            child: Row(crossAxisAlignment: CrossAxisAlignment.end, children: [
              for (final (i, d) in days.indexed)
                Expanded(
                  child: GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: () => setState(() => pickDay = pickDay == i ? null : i),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 3),
                      child: Column(mainAxisAlignment: MainAxisAlignment.end, children: [
                        Container(
                          height: max(2, 48 * ((d['total'] as num? ?? 0) / top)).toDouble(),
                          decoration: BoxDecoration(color: pickDay == null || pickDay == i ? c.accent : c.accent.withValues(alpha: .35), borderRadius: const BorderRadius.vertical(top: Radius.circular(4))),
                        ),
                      ]),
                    ),
                  ),
                ),
            ]),
          ),
          Container(height: 1, color: c.border),
          const SizedBox(height: 4),
          Row(children: [for (final (i, d) in days.indexed) Expanded(child: Text(label(d), textAlign: TextAlign.center, style: ts(context, size: 11, color: pickDay == i ? c.text : c.muted)))]),
        ],
      ]),
    );
  }

  @override
  void initState() {
    super.initState();
    store.fetchUsage();
    // rebuild too, a failed poll doesn't notify but the 'as of' time must show up
    t = Timer.periodic(const Duration(seconds: 5), (_) {
      store.fetchUsage();
      if (mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    t.cancel();
    super.dispose();
  }

  static String title(J l) => switch (l['kind']) {
        'session' => 'Current session',
        'weekly_all' => 'This week',
        'weekly_scoped' => '${l['scope']} this week',
        _ => '${l['kind']}',
      };

  // --- numbers older than a few polls (offline, central busy): 'as of 14:02'
  static String? stale() {
    final at = store.usageAt;
    if (store.usage == null || at == null || DateTime.now().difference(at).inSeconds < 30) return null;
    return 'as of ${hm(at)}';
  }

  // --- "resets 01:29 (in 59m)", weekly "resets Mon 03:00 (in 2d 3h)"
  static String resets(String? iso) {
    final d = DateTime.tryParse(iso ?? '')?.toLocal();
    if (d == null) return '';
    final left = d.difference(DateTime.now());
    if (left.inMinutes < 1) return 'resetting';
    final t = hm(d);
    if (left.inHours < 1) return 'resets $t (in ${left.inMinutes}m)';
    if (left.inHours < 24) return 'resets $t (in ${left.inHours}h ${left.inMinutes % 60}m)';
    const wd = ['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'];
    return 'resets ${wd[d.weekday - 1]} $t (in ${left.inDays}d ${left.inHours % 24}h)';
  }

  // --- central's projection: runs out before the reset at the pace of the last hour (week: last two days)
  static String? pace(J l) {
    final at = (l['pace'] as num?)?.toInt();
    if (at == null) return null;
    final d = DateTime.fromMillisecondsSinceEpoch(at);
    final n = DateTime.now();
    const wd = ['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'];
    final day = d.year == n.year && d.month == n.month && d.day == n.day ? '' : '${wd[d.weekday - 1]} ';
    return 'at this pace ~$day${hm(d)}';
  }

  static Color level(BuildContext context, J l) {
    final c = col(context);
    final sev = '${l['severity'] ?? ''}';
    final p = l['percent'] as num? ?? 0;
    // --- red only when it is (almost) out
    if (sev.contains('crit') || sev.contains('exceed') || p >= 95) return c.danger;
    if (sev.contains('warn') || sev == 'high' || p >= 80) return c.warn;
    return c.accent;
  }

  Widget bar(BuildContext context, num pct, Color color) {
    final c = col(context);
    return ClipRRect(
      borderRadius: BorderRadius.circular(4),
      child: Container(
        height: 8,
        color: c.bg,
        alignment: Alignment.centerLeft,
        child: FractionallySizedBox(
          widthFactor: (pct / 100).clamp(0, 1).toDouble(),
          heightFactor: 1,
          child: DecoratedBox(decoration: BoxDecoration(color: color, borderRadius: BorderRadius.circular(4))),
        ),
      ),
    );
  }

  Widget limit(BuildContext context, J l) {
    final c = col(context);
    final p = l['percent'] as num? ?? 0;
    return Padding(
      padding: const EdgeInsets.fromLTRB(14, 13, 14, 13),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Row(children: [
          Expanded(child: Text(title(l), style: ts(context), overflow: TextOverflow.ellipsis)),
          Text('${p.round()}%', style: ts(context, w: FontWeight.w700)),
        ]),
        const SizedBox(height: 9),
        bar(context, p, level(context, l)),
        const SizedBox(height: 7),
        Text(resets(l['resets_at']), style: ts(context, color: c.muted, size: 12)),
        if (pace(l) case final p?) Text(p, style: ts(context, color: c.muted, size: 12)),
      ]),
    );
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: store,
        builder: (context, _) {
          final c = col(context);
          final u = store.usage;
          List<J> list(String k) => jlist(u?[k]);
          // per-model limits left out, the owner watches the 5h window, the week and Fable (24.11.)
          final limits = list('limits').where((l) => l['kind'] != 'weekly_scoped' || '${l['scope']}'.toLowerCase() == 'fable').toList();
          J? span(String k) => u?[k] is Map && (u![k] as Map)['requests'] != null ? jmap(u[k]) : null;
          final day = span('day'), week = span('week');
          return Scaffold(
            appBar: AppBar(
              titleSpacing: barSpacing(context),
              title: const Text('Usage'),
            ),
            body: narrow(RefreshIndicator(
              onRefresh: store.fetchUsage,
              color: c.text,
              backgroundColor: c.panel,
              child: ListView(physics: const AlwaysScrollableScrollPhysics(), padding: const EdgeInsets.fromLTRB(16, 0, 16, 32), children: [
                uiLabel(context, 'Limits', trail: stale()),
                uiCard(context, [
                  if (u?['error'] != null)
                    uiRow(context, icon: Icons.error_outline_rounded, iconColor: c.danger, title: Text('${u!['error']}', style: ts(context, color: c.danger))),
                  if (u == null && !store.online) uiRow(context, icon: Icons.cloud_off_rounded, iconColor: c.danger, title: Text('central is not reachable', style: ts(context, color: c.danger))),
                  if (u == null && store.online) SizedBox(height: 80, child: Center(child: uiSpin(context))),
                  for (final l in limits) limit(context, l),
                  if (u != null && u['error'] == null && limits.isEmpty) uiRow(context, title: Text('–', style: ts(context, color: c.muted))),
                ]),
                if (day != null || week != null || u?['tokens'] is Map) ...[
                  uiLabel(context, 'Activity'),
                  uiCard(context, [activity(context, day, week, u?['tokens'] is Map ? jmap(u!['tokens']) : null)]),
                ],
              ]),
            )),
          );
        },
      );
}

// --- connected apps: up/down per slot, green = all up, amber = some down, red = mostly down, grey = no data
Color _upColor(BuildContext context, Object? v) {
  final c = col(context);
  if (v is! num) return c.border;
  if (v >= .999) return c.ok;
  return v >= .75 ? c.warn : c.danger;
}

Widget upBar(BuildContext context, List bars, {double h = 8, int? sel, void Function(int)? onPick}) => SizedBox(
      height: h,
      child: Row(children: [
        for (final (i, v) in bars.indexed)
          Expanded(
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: onPick == null ? null : () => onPick(i),
              child: Container(
                margin: EdgeInsets.only(left: i == 0 ? 0 : 1.5),
                decoration: BoxDecoration(
                  color: _upColor(context, v).withValues(alpha: sel == null || sel == i ? 1 : .45),
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
            ),
          ),
      ]),
    );

// --- label for slot i of n over the last span ms, e.g. 'Sat 14:00-14:30'
String usageSlot(int i, int n, int span) {
  final now = DateTime.now().millisecondsSinceEpoch;
  final w = span ~/ n;
  final a = DateTime.fromMillisecondsSinceEpoch(now - span + i * w), b = DateTime.fromMillisecondsSinceEpoch(now - span + (i + 1) * w);
  const wd = ['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'];
  return '${wd[a.weekday - 1]} ${hm(a)}-${hm(b)}';
}

String pctText(Object? v) => v is num ? '${v % 1 == 0 ? v.toInt() : v}%' : '–';
