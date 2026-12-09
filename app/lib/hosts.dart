import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'app.dart';
import 'app_page.dart';
import 'routes.dart';
import 'store.dart';
import 'theme.dart';
import 'ui.dart';
import 'usage.dart';

class HostsPage extends StatefulWidget {
  const HostsPage({super.key});
  @override
  State<HostsPage> createState() => _HostsPageState();
}

class _HostsPageState extends State<HostsPage> {
  J? data;
  // last load failed: shown in the card, the list alone looked like 'no hosts'
  String err = '';
  List<J> apps = [];
  Timer? t;

  @override
  void initState() {
    super.initState();
    load();
    t = Timer.periodic(const Duration(seconds: 15), (_) => load());
  }

  @override
  void dispose() {
    t?.cancel();
    super.dispose();
  }

  Future<void> loadApps() async {
    try {
      final r = jlist(await store.req('GET', '/api/apps'));
      if (mounted) setState(() => apps = r);
    } catch (_) {}
  }

  // --- check: centrald runs a fresh ssh round first (refresh button), otherwise its cache
  Future<void> load({bool check = false}) async {
    loadApps();
    try {
      final r = jmap(await store.req('GET', check ? '/api/hosts?check=1' : '/api/hosts'));
      if (mounted) {
        setState(() {
          data = r;
          err = '';
        });
      }
    } catch (e) {
      if (mounted) setState(() => err = '$e');
    }
  }

  // --- add, or edit when h is given (name, user@host:port)
  Future<void> add([J? h]) async {
    final v = await showDialog<(String, String)>(
      context: context,
      builder: (_) => Fields([h == null ? '' : '${h['name']}', h == null ? '' : '${h['user']}@${h['host']}${h['port'] == 22 ? '' : ':${h['port']}'}'], (d, t) {
        final [name, target] = t;
        return AlertDialog(
          title: Text(h == null ? 'Add host' : 'Edit host', style: ts(d, size: 15, w: FontWeight.w700)),
          content: Column(mainAxisSize: MainAxisSize.min, children: [
            TextField(controller: name, autofocus: true, style: ts(d), autocorrect: false, decoration: const InputDecoration(hintText: 'Name')),
            const SizedBox(height: 10),
            TextField(controller: target, style: ts(d), autocorrect: false, keyboardType: TextInputType.url, decoration: const InputDecoration(hintText: 'user@host:22')),
          ]),
          actionsPadding: const EdgeInsets.fromLTRB(16, 0, 16, 14),
          actions: [
            TextButton(onPressed: () => Navigator.pop(d), child: Text('Cancel', style: ts(d, color: col(d).muted))),
            TextButton(onPressed: () => Navigator.pop(d, (name.text, target.text)), child: Text(h == null ? 'Add' : 'Save', style: ts(d, w: FontWeight.w700))),
          ],
        );
      }),
    );
    if (v == null || !mounted) return;
    final m = RegExp(r'^([^@\s]+)@([^:\s]+)(?::(\d+))?$').firstMatch(v.$2.trim());
    if (m == null) return toast(context, 'expected user@host');
    final body = {'name': v.$1.trim(), 'user': m[1], 'host': m[2], 'port': int.tryParse(m[3] ?? '') ?? 22};
    await run(context, () => h == null ? store.req('POST', '/api/hosts', body) : store.req('PUT', '/api/hosts/${Uri.encodeComponent('${h['name']}')}', body));
    load();
  }

  // --- central starts the session on its own and it opens right away
  Future<void> job(String path) async {
    try {
      await store.startJob(path);
      urls.apply('/s/${store.current}');
    } catch (e) {
      if (mounted) toast(context, e);
    }
  }

  Future<void> removeHost(J h) async {
    if (!await uiConfirm(context, 'Remove ${h['name']}?', 'Remove') || !mounted) return;
    await run(context, () => store.req('DELETE', '/api/hosts/${Uri.encodeComponent('${h['name']}')}'));
    load();
  }

  Future<void> deleteApp(J a) async {
    if (!await uiConfirm(context, 'Delete ${a['name']}?', 'Delete') || !mounted) return;
    await run(context, () => store.req('DELETE', '/api/apps/${Uri.encodeComponent('${a['id']}')}'));
    loadApps();
  }

  // --- right click / long press on a row: review or delete its apps, a machine without one gets 'Create app'
  void Function(Offset?)? menu(J? h, List<J> mine) {
    if (store.role != 'phone') return null;
    final one = mine.length == 1;
    return (at) => uiMenu(context, at, [
          if (h != null) ('Edit host', () => add(h), false),
          if (h != null && mine.isEmpty) ('Create app', () => job('/api/hosts/${Uri.encodeComponent('${h['name']}')}/create-app'), false),
          for (final a in mine.where((a) => (a['errs'] as num? ?? 0) > 0)) (one ? 'Fix errors' : 'Fix errors ${a['name']}', () => job('/api/apps/${Uri.encodeComponent('${a['id']}')}/chore?level=error'), false),
          for (final a in mine.where((a) => (a['warns'] as num? ?? 0) > 0)) (one ? 'Fix warnings' : 'Fix warnings ${a['name']}', () => job('/api/apps/${Uri.encodeComponent('${a['id']}')}/chore'), false),
          for (final a in mine) (one ? 'Review app' : 'Review ${a['name']}', () => job('/api/apps/${Uri.encodeComponent('${a['id']}')}/review'), false),
          for (final a in mine) (one ? 'Delete app' : 'Delete ${a['name']}', () => deleteApp(a), true),
          if (h != null) ('Remove host', () => removeHost(h), true),
        ]);
  }

  // --- older centrald only sent ms
  static String _hostState(J h) => '${h['state'] ?? (h['ms'] == null ? 'down' : 'up')}';

  Future<void> openApp(J a) async {
    await Navigator.of(context).push(pageRoute(AppPage('${a['id']}')));
    loadApps();
  }

  // --- machine with several apps: tapping the row lists them with address, version and uptime
  Future<void> pickApp(List<J> mine) async {
    final a = await sheet<J>(
      context,
      (d) => SafeArea(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          for (final (i, a) in mine.indexed) ...[
            if (i > 0) Divider(height: 1, thickness: 1, color: col(d).border),
            uiRow(
              d,
              minH: 60,
              pad: 12,
              title: Row(children: [
                SizedBox(width: 16, child: Align(alignment: Alignment.centerLeft, child: Icon(Icons.web_asset_rounded, size: 14, color: appStateColor(d, '${a['state']}')))),
                Flexible(child: Text('${a['subtitle'] ?? a['name']}', style: ts(d, w: FontWeight.w600), overflow: TextOverflow.ellipsis)),
              ]),
              sub: Padding(
                padding: const EdgeInsets.only(left: 16),
                child: a['note'] is Map
                    ? Text('${a['note']['text']}', style: ts(d, size: 12, color: a['note']['level'] == 'error' ? col(d).danger : col(d).warn), maxLines: 1, overflow: TextOverflow.ellipsis)
                    : Text(a['version'] != null ? 'v${a['version']}' : '${a['name']}', style: ts(d, size: 12, color: col(d).muted)),
              ),
              trail: Row(mainAxisSize: MainAxisSize.min, children: [Text(pctText(a['up24']), style: ts(d, color: col(d).muted, size: 12.5)), Icon(Icons.chevron_right_rounded, size: 20, color: col(d).muted)]),
              onTap: () => Navigator.pop(d, a),
            ),
          ],
        ]),
      ),
    );
    if (a != null && mounted) openApp(a);
  }

  // --- app marker: window glyph in the app's state colour (the host's ssh state stays a round dot), name only when it differs from the host
  Widget _mark(BuildContext context, J a, String host) {
    final c = col(context), st = '${a['state']}';
    final name = '${a['name']}';
    return Padding(
      padding: const EdgeInsets.only(left: 4),
      child: Tooltip(
        message: '${a['subtitle'] ?? name}',
        child: InkWell(
          borderRadius: BorderRadius.circular(5),
          onTap: () => openApp(a),
          child: Container(
            height: 20,
            padding: const EdgeInsets.symmetric(horizontal: 5),
            decoration: BoxDecoration(border: Border.all(color: st == 'down' ? c.danger : c.border), borderRadius: BorderRadius.circular(5)),
            child: Row(mainAxisSize: MainAxisSize.min, children: [
              Icon(Icons.web_asset_rounded, size: 14, color: appStateColor(context, st)),
              if (name != host) Padding(padding: const EdgeInsets.only(left: 4), child: Text(name, style: ts(context, size: 11.5, color: st == 'down' ? c.danger : c.muted, w: FontWeight.w500))),
            ]),
          ),
        ),
      ),
    );
  }

  // --- one row per machine: ssh state as dot, its apps as markers next to the name, problems as extra lines
  Widget _host(BuildContext context, J h, List<J> mine) {
    final c = col(context), st = _hostState(h);
    final dot = switch (st) { 'up' => c.ok, 'no access' => c.warn, _ => c.muted };
    final sub = ts(context, color: c.muted, size: 12);
    final notes = [for (final a in mine) if (a['note'] is Map) (a, a['note'] as Map)];
    return uiRow(
      context,
      minH: 60,
      pad: 12,
      onTap: mine.isEmpty ? null : () => mine.length == 1 ? openApp(mine.first) : pickApp(mine),
      onMenu: menu(h, mine),
      // many apps wrap onto the next line instead of pushing the ms off the row
      title: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Padding(padding: const EdgeInsets.only(top: 6), child: uiDot(dot)),
        Expanded(
          child: Wrap(crossAxisAlignment: WrapCrossAlignment.center, runSpacing: 4, children: [
            Padding(padding: const EdgeInsets.only(right: 4), child: Text('${h['name']}', style: ts(context, w: FontWeight.w600), overflow: TextOverflow.ellipsis)),
            for (final a in mine) _mark(context, a, '${h['name']}'),
          ]),
        ),
      ]),
      sub: Padding(
        padding: const EdgeInsets.only(left: 16),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text('${h['user']}@${h['host']}${h['port'] == 22 ? '' : ':${h['port']}'}', style: sub, overflow: TextOverflow.ellipsis),
          if (st != 'up' && h['why'] != null) Text('${h['why']}', style: sub, overflow: TextOverflow.ellipsis),
          // which app only matters when there are several
          for (final (a, n) in notes)
            Text.rich(
              TextSpan(children: [
                if (mine.length > 1) TextSpan(text: '${a['name']}  ', style: sub),
                TextSpan(text: '${n['text']}', style: ts(context, size: 12, color: n['level'] == 'error' ? c.danger : c.warn)),
              ]),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
        ]),
      ),
      trail: Row(mainAxisSize: MainAxisSize.min, children: [
        Text(st == 'up' && h['ms'] != null ? '${h['ms']} ms' : (st == 'up' ? '' : st), style: ts(context, color: c.muted, size: 12.5)),
      ]),
    );
  }

  // --- app without a machine: same row, the app glyph instead of the dot
  Widget _app(BuildContext context, J a) {
    final c = col(context), st = '${a['state']}';
    final note = a['note'] is Map ? a['note'] as Map : null;
    return uiRow(
      context,
      minH: 60,
      pad: 12,
      title: Row(children: [
        SizedBox(width: 16, child: Align(alignment: Alignment.centerLeft, child: Icon(Icons.web_asset_rounded, size: 14, color: appStateColor(context, st)))),
        Flexible(child: Text('${a['name']}', style: ts(context, w: FontWeight.w600), overflow: TextOverflow.ellipsis)),
      ]),
      sub: Padding(
        padding: const EdgeInsets.only(left: 16),
        child: note != null
            ? Text('${note['text']}', style: ts(context, size: 12, color: note['level'] == 'error' ? c.danger : c.warn), maxLines: 1, overflow: TextOverflow.ellipsis)
            : Text('${a['subtitle'] ?? ''}', style: ts(context, color: c.muted, size: 12), maxLines: 1, overflow: TextOverflow.ellipsis),
      ),
      trail: Row(mainAxisSize: MainAxisSize.min, children: [Text(pctText(a['up24']), style: ts(context, color: c.muted, size: 12.5)), Icon(Icons.chevron_right_rounded, size: 20, color: c.muted)]),
      onTap: () => openApp(a),
      onMenu: menu(null, [a]),
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = col(context);
    final hosts = jlist(data?['hosts']);
    final names = {for (final h in hosts) '${h['name']}'};
    final loose = apps.where((a) => !names.contains('${a['host']}')).toList();
    return Scaffold(
      appBar: AppBar(titleSpacing: barSpacing(context), title: const Text('Hosts'), actions: [
        IconButton(tooltip: 'Refresh', icon: const Icon(Icons.refresh, size: 20), onPressed: () => load(check: true)),
      ]),
      body: narrow(ListView(padding: const EdgeInsets.fromLTRB(16, 16, 16, 32), children: [
        uiCard(context, [
          for (final h in hosts) _host(context, h, apps.where((a) => '${a['host']}' == '${h['name']}').toList()),
          if (err.isNotEmpty) uiRow(context, icon: Icons.error_outline_rounded, iconColor: c.danger, title: Text(err, style: ts(context, color: c.danger))),
          uiRow(context, icon: Icons.add_rounded, iconColor: c.text, title: Text('Add host', style: ts(context)), onTap: add),
        ]),
        if (loose.isNotEmpty) ...[
          uiLabel(context, 'Apps'),
          uiCard(context, [for (final a in loose) _app(context, a)]),
        ],
        if (data != null) ...[
          uiLabel(context, 'SSH key'),
          uiCard(context, [
            uiKv(context, 'Public key', '${data!['fingerprint']}', action: Icons.copy_rounded, onTap: () {
              Clipboard.setData(ClipboardData(text: '${data!['pubkey']}'));
              toast(context, 'Copied');
            }),
            if ('${data!['pubkey'] ?? ''}'.isNotEmpty) _keyCmd(context, addKeyCmd('${data!['pubkey']}'.trim())),
          ]),
        ],
      ])),
    );
  }
}

// --- paste on a server (as the target user) and central can log in
String addKeyCmd(String key) => "mkdir -p ~/.ssh && chmod 700 ~/.ssh && grep -qxF '$key' ~/.ssh/authorized_keys 2>/dev/null || echo '$key' >> ~/.ssh/authorized_keys && chmod 600 ~/.ssh/authorized_keys";

Widget _keyCmd(BuildContext context, String cmd) {
  final c = col(context);
  return uiRow(
    context,
    title: Text('Add to a server', style: ts(context)),
    sub: Padding(
      padding: const EdgeInsets.only(top: 6),
      child: Container(
        width: double.infinity,
        padding: const EdgeInsets.all(10),
        decoration: BoxDecoration(color: c.bg, borderRadius: BorderRadius.circular(6), border: Border.all(color: c.border)),
        child: SelectableText(cmd, style: ts(context, size: 11.5, color: c.muted)),
      ),
    ),
    trail: Icon(Icons.copy_rounded, size: 18, color: c.muted),
    onTap: () {
      Clipboard.setData(ClipboardData(text: cmd));
      toast(context, 'Copied');
    },
  );
}
