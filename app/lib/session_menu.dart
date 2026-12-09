import 'dart:async';

import 'package:flutter/material.dart';

import 'app.dart';
import 'guest_hosts.dart';
import 'hosts.dart';
import 'netmap.dart';
import 'reports.dart';
import 'routes.dart';
import 'settings.dart';
import 'store.dart';
import 'theme.dart';
import 'ui.dart';
import 'usage.dart';
import 'webpage.dart';

// --- session menu, opens from the top left, or docked on wide screens (onPage set)
// --- sessions central started to fix an app, kept in their own folder at the end
// old ones (before the autofix flag) only by their name 'fix <app> hh:mm'
bool autofixed(J s) => s['autofix'] == true || s['folder'] == 'auto-fixes' || (s['origin'] == 'central' && '${s['name']}'.startsWith('fix '));

// --- folders that central's own jobs write into, in this order under "Automatik"; ids stay what the jobs send
const autoFolders = ['auto-fixes', 'waechter', 'chores', 'notizen', 'mc reviews'];

String folderLabel(String f) => switch (f) { 'auto-fixes' => 'Autofixes', 'waechter' => 'Wächter', 'chores' => 'Chores', 'notizen' => 'Notizen', 'mc reviews' => 'MC-Reviews', _ => f };

IconData folderIcon(String f) => switch (f) {
      'auto-fixes' => Icons.healing_outlined,
      'waechter' => Icons.shield_outlined,
      'chores' => Icons.cleaning_services_outlined,
      'notizen' => Icons.sticky_note_2_outlined,
      'mc reviews' => Icons.videogame_asset_outlined,
      _ => Icons.folder_outlined,
    };

// --- folder of a session in the list: auto-fixes, chores (warning fixes, app reviews) or none.
// jobs from before folders existed are placed by their name
String folderOf(J s) {
  if (autofixed(s)) return 'auto-fixes';
  final f = '${s['folder'] ?? ''}';
  if (f == 'mc-reviews') return 'mc reviews';
  if (f.isNotEmpty) return f;
  if (s['origin'] != 'auto-resume' && s['origin'] != 'central') return '';
  final n = '${s['name']}';
  if (['waechter ', 'Wächter ', 'netzausfall ', 'pve '].any(n.startsWith)) return 'waechter';
  if (n.startsWith('notizen ')) return 'notizen';
  if (n.startsWith('mc review ')) return 'mc reviews';
  return '';
}

// --- rename / delete: menu at the pointer on right click, sheet on long press
void sessionActions(BuildContext context, J s, [Offset? at]) => uiMenu(context, at, [
      (
        'Rename',
        () async {
          final n = await showDialog<String>(
            context: context,
            builder: (_) => Fields(['${s['name']}'], (d, t) => AlertDialog(
              content: TextField(controller: t[0], autofocus: true, style: ts(d), onSubmitted: (v) => Navigator.pop(d, v)),
              actions: [TextButton(onPressed: () => Navigator.pop(d, t[0].text), child: Text('Rename', style: ts(d)))],
            )),
          );
          if (n != null && n.trim().isNotEmpty && context.mounted) run(context, () => store.patch(s['id'], {'name': n}));
        },
        false
      ),
      ('Delete', () => run(context, () => store.remove(s['id'])), true),
    ]);

// folders open, gone after a restart
final fixesOpen = ValueNotifier(<String>{});

class SessionMenu extends StatelessWidget {
  final Widget? page;
  final void Function(Widget?)? onPage;
  const SessionMenu({super.key, this.page, this.onPage});

  bool get docked => onPage != null;

  void _actions(BuildContext context, J s, [Offset? at]) => sessionActions(context, s, at);

  @override
  Widget build(BuildContext context) => ListenableBuilder(listenable: Listenable.merge([store, fixesOpen]), builder: (context, _) => _build(context));

  Widget _build(BuildContext context) {
    final c = col(context);
    void go(Widget p) {
      if (docked) {
        onPage!(p);
        return;
      }
      Navigator.pop(context);
      navKey.currentState!.push(pageRoute(p));
    }
    Widget nav(IconData i, String t, Widget p) => ListTile(
          dense: true,
          leading: Icon(i, size: 20, color: c.text),
          title: Text(t, style: ts(context)),
          tileColor: docked && page.runtimeType == p.runtimeType && (p is! WebPage || (page as WebPage).id == p.id) ? c.accent.withValues(alpha: .18) : null,
          onTap: () => go(p),
        );
    final head = Row(children: [
      Expanded(child: Text('✻ claude-central', style: ts(context, size: 15, w: FontWeight.w700))),
      IconButton(
        icon: const Icon(Icons.add, size: 22),
        color: c.text,
        onPressed: () {
          if (docked) {
            newSession(context);
            return;
          }
          Navigator.pop(context);
          newSession(navKey.currentState!.overlay!.context);
        },
      ),
    ]);
    Widget tile(J s) => InkWell(
        onTap: () {
          docked ? onPage!(null) : Navigator.pop(context);
          store.open(s['id']);
        },
        onLongPress: () => _actions(context, s),
        onSecondaryTapUp: (d) => _actions(context, s, d.globalPosition),
        child: () {
          final st = stateColor(context, s);
          final sel = s['id'] == store.current && (!docked || page == null);
          final dark = Theme.of(context).brightness == Brightness.dark;
          // state tint over the whole row, selection only lightens / darkens it
          var bg = st?.withValues(alpha: dark ? .14 : .12);
          if (sel) bg = Color.alphaBlend(c.text.withValues(alpha: dark ? .10 : .08), bg ?? c.panel);
          return Container(
          decoration: BoxDecoration(color: bg, border: Border(left: BorderSide(color: st ?? Colors.transparent, width: 3))),
          padding: const EdgeInsets.fromLTRB(13, 10, 12, 10),
          child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Expanded(
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Row(children: [
                  Expanded(child: Text('${s['name']}', style: ts(context, w: FontWeight.w700, color: st == null && !sel ? c.text.withValues(alpha: .78) : null), overflow: TextOverflow.ellipsis)),
                  Text(ago(s['updated']), style: ts(context, color: c.muted, size: 11.5)),
                ]),
                Text('${s['last']}'.isEmpty ? '${s['cwd']}' : '${s['last']}', style: ts(context, color: c.muted, size: 12), maxLines: 1, overflow: TextOverflow.ellipsis),
              ]),
            ),
          ]),
        );
        }(),
      );
    final folders = <String>{...store.sessions.map(folderOf).where((f) => f.isNotEmpty && !autoFolders.contains(f))}.toList();
    // --- one row per job folder, opens its reports
    Widget auto(String f) {
      final list = store.sessions.where((s) => folderOf(s) == f).toList();
      final busy = list.map((s) => s['status'] == 'running' || s['status'] == 'waiting' || (s['pending'] ?? 0) > 0 ? stateColor(context, s) : null).nonNulls.firstOrNull;
      final unread = list.where(store.reportUnread).toList();
      final dot = busy ?? (unread.isEmpty ? null : (unread.any((s) => s['end'] == 'error') ? c.danger : c.ok));
      final sel = docked && page is ReportPage && (page as ReportPage).folder == f;
      return InkWell(
        onTap: () => go(ReportPage(f)),
        child: Container(
          color: sel ? c.accent.withValues(alpha: .18) : null,
          padding: const EdgeInsets.fromLTRB(16, 10, 12, 10),
          child: Row(children: [
            Padding(padding: const EdgeInsets.only(right: 10), child: Icon(folderIcon(f), size: 16, color: c.muted)),
            Expanded(child: Text(folderLabel(f), style: ts(context, w: FontWeight.w700))),
            if (dot != null) uiDot(dot),
            Text('${list.length}', style: ts(context, color: c.muted, size: 11.5)),
          ]),
        ),
      );
    }
    final autos = autoFolders.where((f) => store.sessions.any((s) => folderOf(s) == f)).toList();
    // --- one folder row + its sessions when open
    List<Widget> folder(String f) {
      final list = store.sessions.where((s) => folderOf(s) == f).toList();
      if (list.isEmpty) return const [];
      final busy = list.where((s) => stateColor(context, s) != null).toList();
      final open = fixesOpen.value.contains(f);
      return [
        InkWell(
          onTap: () => fixesOpen.value = open ? ({...fixesOpen.value}..remove(f)) : {...fixesOpen.value, f},
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 10, 12, 10),
            child: Row(children: [
              Padding(
                padding: const EdgeInsets.only(right: 10),
                child: Icon(open ? Icons.folder_open_outlined : Icons.folder_outlined, size: 16, color: busy.isEmpty ? c.muted : statusColor(context, busy.first)),
              ),
              Expanded(child: Text(f, style: ts(context, w: FontWeight.w700))),
              Text('${list.length}', style: ts(context, color: c.muted, size: 11.5)),
            ]),
          ),
        ),
        if (open) for (final s in list) Padding(padding: const EdgeInsets.only(left: 14), child: tile(s)),
      ];
    }
    final menu = SafeArea(
        child: Column(children: [
          // docked: same height as the app bar next to it, so the lines meet
          docked
              ? SizedBox(height: kToolbarHeight, child: Padding(padding: const EdgeInsets.fromLTRB(16, 0, 6, 0), child: head))
              : Padding(padding: const EdgeInsets.fromLTRB(16, 12, 6, 8), child: head),
          Divider(height: 1, color: c.border),
          Expanded(
            child: ListView(padding: EdgeInsets.zero, children: [
              for (final s in store.sessions.where((s) => folderOf(s).isEmpty)) tile(s),
              for (final f in folders) ...folder(f),
              if (autos.isNotEmpty) ...[
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 18, 12, 4),
                  child: Text('AUTOMATIK', style: ts(context, size: 11.5, w: FontWeight.w700, color: c.muted).copyWith(letterSpacing: .8)),
                ),
                for (final f in autos) auto(f),
              ],
            ]),
          ),
          Divider(height: 1, color: c.border),
          nav(Icons.bar_chart, 'Usage', const UsagePage()),
          if (store.guest) nav(Icons.dns_outlined, 'Hosts', const GuestHostsPage()),
          if (!store.guest) ...[
            if (store.morning.isNotEmpty) nav(Icons.wb_twilight_outlined, 'Last night', const MorningPage()),
            nav(Icons.dns_outlined, 'Hosts', const HostsPage()),
            nav(Icons.hub_outlined, 'Network', const NetMapPage()),
          ],
          if (!store.guest) for (final p in store.webPages) nav(webPageIcon('${p['icon']}'), '${p['name']}', WebPage('${p['id']}', '${p['name']}')),
          nav(Icons.settings_outlined, 'Settings', const SettingsPage()),
        ]),
      );
    return docked ? Material(color: c.panel, child: menu) : Drawer(width: 310, child: menu);
  }
}

// --- new session: name, folder, mode, model
Future<void> newSession(BuildContext context, {String name = '', String mode = 'default', String model = '', String prompt = ''}) =>
    sheet(context, (_) => _NewSession(name: name, mode: mode, model: model, prompt: prompt), scroll: true);

class _NewSession extends StatefulWidget {
  final String name, mode, model, prompt;
  const _NewSession({this.name = '', this.mode = 'default', this.model = '', this.prompt = ''});
  @override
  State<_NewSession> createState() => _NewSessionState();
}

class _NewSessionState extends State<_NewSession> {
  late final name = TextEditingController(text: widget.name);
  late String mode = widget.mode, model = widget.model;
  String path = '';
  String? parent;
  List<String> dirs = [];

  @override
  void initState() {
    super.initState();
    go('');
  }

  @override
  void dispose() {
    name.dispose();
    super.dispose();
  }

  Future<void> go(String p) async {
    try {
      final r = await store.req('GET', '/api/dirs?path=${Uri.encodeQueryComponent(p)}');
      if (!mounted) return;
      setState(() {
        path = r['path'];
        parent = r['parent'];
        dirs = (r['dirs'] as List).cast<String>();
      });
    } catch (e) {
      if (mounted) toast(context, e);
    }
  }

  // --- sheet stays open with its inputs when it fails, a second tap can't start a second session
  bool starting = false;
  Future<void> start() async {
    if (starting) return;
    starting = true;
    final nav = Navigator.of(context);
    try {
      await store.create(name: name.text, cwd: path, model: model, mode: mode, prompt: widget.prompt);
      // --- prefilled (diagnose): back to the new session, not to the page it came from
      if (widget.prompt.isNotEmpty) {
        navKey.currentState?.popUntil((r) => r.isFirst);
      } else if (mounted) {
        nav.pop();
      }
    } catch (e) {
      if (mounted) toast(context, e);
    } finally {
      starting = false;
    }
  }

  Widget chips(List<String> all, String cur, String Function(String) label, void Function(String) set) => Wrap(spacing: 6, runSpacing: 6, children: [
        for (final m in all)
          InkWell(
            onTap: () => setState(() => set(m)),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
              decoration: BoxDecoration(color: m == cur ? col(context).text : null, border: Border.all(color: m == cur ? col(context).text : col(context).border), borderRadius: BorderRadius.circular(7)),
              child: Text(label(m), style: ts(context, size: 12.5, color: m == cur ? col(context).bg : col(context).text)),
            ),
          ),
      ]);

  @override
  Widget build(BuildContext context) {
    final c = col(context);
    return Padding(
      padding: EdgeInsets.fromLTRB(16, 16, 16, 16 + MediaQuery.of(context).viewInsets.bottom),
      child: SafeArea(
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          TextField(controller: name, autofocus: deviceKind == 'pc', style: ts(context), decoration: const InputDecoration(hintText: 'Name')),
          const SizedBox(height: 12),
          if (widget.prompt.isNotEmpty) ...[
            Container(
              constraints: const BoxConstraints(maxHeight: 120),
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
              decoration: BoxDecoration(border: Border.all(color: c.border), borderRadius: BorderRadius.circular(8)),
              child: SingleChildScrollView(child: Text('> ${widget.prompt}', style: ts(context, color: c.muted, size: 12))),
            ),
            const SizedBox(height: 12),
          ],
          Row(children: [
            if (parent != null) InkWell(onTap: () => go(parent!), child: Padding(padding: const EdgeInsets.only(right: 8), child: Icon(Icons.arrow_upward, size: 18, color: c.text))),
            Expanded(child: Text(path, style: ts(context, color: c.muted, size: 12.5), overflow: TextOverflow.ellipsis)),
          ]),
          const SizedBox(height: 6),
          Container(
            constraints: const BoxConstraints(maxHeight: 170),
            decoration: BoxDecoration(border: Border.all(color: c.border), borderRadius: BorderRadius.circular(8)),
            child: ListView(shrinkWrap: true, padding: EdgeInsets.zero, children: [
              for (final d in dirs)
                InkWell(
                  onTap: () => go('$path/$d'),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 9),
                    child: Row(children: [Icon(Icons.folder_outlined, size: 17, color: c.muted), const SizedBox(width: 8), Expanded(child: Text(d, style: ts(context), overflow: TextOverflow.ellipsis))]),
                  ),
                ),
              if (dirs.isEmpty) Padding(padding: const EdgeInsets.all(10), child: Text('empty', style: ts(context, color: c.muted))),
            ]),
          ),
          const SizedBox(height: 12),
          chips(modes, mode, (m) => modeLabel(m), (m) => mode = m),
          const SizedBox(height: 8),
          chips(models, model, (m) => m.isEmpty ? 'default' : m, (m) => model = m),
          const SizedBox(height: 14),
          uiBtn(context, 'Start', start, primary: true),
        ]),
      ),
    );
  }
}
