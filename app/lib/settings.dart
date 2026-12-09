import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'app.dart';
import 'fmt.dart';
import 'native.dart' as native;
import 'store.dart';
import 'theme.dart';
import 'ui.dart';
import 'updater_web.dart' if (dart.library.io) 'updater_io.dart' as up;

// --- settings
class SettingsPage extends StatefulWidget {
  const SettingsPage({super.key});
  @override
  State<SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends State<SettingsPage> {
  List devs = [];
  Map upd = {};
  String appVer = '', srvMsg = '', appMsg = '';
  bool checking = false, editTok = false;
  // pairing code for the next device, devices polled until it shows up
  Map? code;
  Timer? codeTick;

  @override
  void dispose() {
    codeTick?.cancel();
    super.dispose();
  }

  Future<void> newCode() async {
    try {
      final r = await store.req('POST', '/api/pair/code', {'role': 'phone'}) as Map;
      final n = devs.length;
      codeTick?.cancel();
      var i = 0;
      codeTick = Timer.periodic(const Duration(seconds: 1), (t) async {
        if (!mounted) return t.cancel();
        if (DateTime.now().millisecondsSinceEpoch > (code?['exp'] as num? ?? 0)) {
          t.cancel();
          setState(() => code = null);
          return;
        }
        if (++i % 3 == 0) {
          await load();
          if (devs.length > n && mounted) {
            t.cancel();
            setState(() => code = null);
            toast(context, 'paired: ${devs.last['name']}');
            return;
          }
        }
        if (mounted) setState(() {});
      });
      setState(() => code = r);
    } catch (e) {
      if (mounted) toast(context, e);
    }
  }

  Widget codeRow(BuildContext context) {
    final c = col(context);
    final left = ((code!['exp'] as num) - DateTime.now().millisecondsSinceEpoch) ~/ 1000;
    final cd = '${code!['code']}';
    return Padding(
      padding: const EdgeInsets.fromLTRB(14, 14, 8, 14),
      child: Row(children: [
        Expanded(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            SelectableText('${cd.substring(0, 3)} ${cd.substring(3)}', style: ts(context, size: 26, w: FontWeight.w700).copyWith(letterSpacing: 3)),
            const SizedBox(height: 4),
            SelectableText(store.base, style: ts(context, color: c.muted, size: 12.5)),
            Text('${left ~/ 60}:${two(left % 60)}', style: ts(context, color: c.muted, size: 12.5)),
          ]),
        ),
        IconButton(
          tooltip: 'Cancel',
          icon: Icon(Icons.close_rounded, size: 19, color: c.muted),
          onPressed: () {
            codeTick?.cancel();
            setState(() => code = null);
          },
        ),
      ]),
    );
  }

  // --- quiet hours live on central (it decides the alerts), times in this phone's clock
  Map quiet = {};
  Future<void> loadQuiet() async {
    try {
      final q = await store.req('GET', '/api/quiet') as Map;
      if (mounted) setState(() => quiet = q);
    } catch (_) {}
  }

  Future<void> saveQuiet(bool on, int from, int to) async {
    final q = await store.req('POST', '/api/quiet', {'on': on, 'from': from, 'to': to, 'tz': DateTime.now().timeZoneOffset.inMinutes}) as Map;
    if (mounted) setState(() => quiet = q);
  }

  Future<void> pickQuiet() async {
    TimeOfDay t(Object? m) {
      final v = m is num ? m.toInt() : 0;
      return TimeOfDay(hour: v ~/ 60, minute: v % 60);
    }
    final had = quiet['from'] != quiet['to'];
    final from = await showTimePicker(context: context, initialTime: had ? t(quiet['from']) : const TimeOfDay(hour: 23, minute: 0), helpText: 'Quiet from');
    if (from == null || !mounted) return;
    final to = await showTimePicker(context: context, initialTime: had ? t(quiet['to']) : const TimeOfDay(hour: 7, minute: 0), helpText: 'Quiet until');
    if (to == null || !mounted) return;
    await run(context, () => saveQuiet(true, from.hour * 60 + from.minute, to.hour * 60 + to.minute));
  }

  static String hm(Object? m) {
    final v = (m as num? ?? 0).toInt();
    return '${two(v ~/ 60)}:${two(v % 60)}';
  }

  // --- guest accounts (name + password, own sandbox on central), only the owner's phone/pc manages them
  List accounts = [];
  Future<void> loadAccounts() async {
    if (store.role != 'phone') return;
    try {
      final r = jmap(await store.req('GET', '/api/accounts'));
      if (mounted) setState(() => accounts = r['accounts'] as List? ?? []);
    } catch (_) {}
  }

  Future<void> addAccount() async {
    final c = col(context);
    final v = await showDialog<List<String>>(
      context: context,
      builder: (_) => Fields(['', ''], (d, t) => AlertDialog(
            title: Text('New account', style: ts(d, size: 15, w: FontWeight.w700)),
            content: Column(mainAxisSize: MainAxisSize.min, children: [
              TextField(controller: t[0], autofocus: true, autocorrect: false, enableSuggestions: false, style: ts(d, size: 13), decoration: const InputDecoration(hintText: 'Name')),
              const SizedBox(height: 10),
              TextField(controller: t[1], obscureText: true, autocorrect: false, enableSuggestions: false, style: ts(d, size: 13), onSubmitted: (_) => Navigator.pop(d, [t[0].text, t[1].text]), decoration: const InputDecoration(hintText: 'Password')),
            ]),
            actions: [
              TextButton(onPressed: () => Navigator.pop(d), child: Text('Cancel', style: ts(d, color: c.muted))),
              TextButton(onPressed: () => Navigator.pop(d, [t[0].text, t[1].text]), child: Text('Create', style: ts(d, w: FontWeight.w700))),
            ],
          )),
    );
    if (v == null || !mounted) return;
    await run(context, () => store.req('POST', '/api/accounts', {'name': v[0].trim(), 'password': v[1]}));
    loadAccounts();
  }

  Future<void> removeAccount(Map a) async {
    if (!await uiConfirm(context, 'Delete account ${a['name']} with its sessions and files?', 'Delete')) return;
    if (!mounted) return;
    await run(context, () => store.req('DELETE', '/api/accounts/${seg(a['name'])}'));
    loadAccounts();
    load();
  }

  @override
  void initState() {
    super.initState();
    load();
    loadAccounts();
    if (!store.guest) loadQuiet();
    up.appVersion().then((v) {
      if (mounted) setState(() => appVer = v);
    });
  }

  Future<void> load() async {
    try {
      await store.pushUpdateToken();
      final r = await store.req('GET', '/api/devices') as List;
      final u = store.guest ? <String, dynamic>{} : await store.req('GET', '/api/update') as Map;
      if (mounted) {
        setState(() {
          devs = r;
          upd = u;
        });
      }
    } catch (_) {}
  }

  // --- one read-only github token for server and app
  Future<void> saveToken(String t) async {
    await store.setUpdateToken(t);
    await store.pushUpdateToken(quiet: false);
    await load();
    if (mounted) setState(() => editTok = false);
  }

  Future<void> guestUpdate() async {
    setState(() => checking = true);
    String m;
    try {
      m = await up.guestUpdate((p) => store.req('GET', p), store.bytes);
    } catch (e) {
      m = '$e';
    }
    if (mounted) {
      setState(() {
        checking = false;
        appMsg = m;
      });
    }
  }

  Future<void> clearToken() async {
    if (!await uiConfirm(context, 'Remove GitHub token?', 'Remove')) return;
    await store.setUpdateToken('');
    if (store.role == 'phone') await store.req('POST', '/api/update', {'token': ''});
    await load();
  }

  // --- one button: server first, then this app
  Future<void> updateAll() async {
    setState(() => checking = true);
    if (store.role == 'phone') await updateServer();
    if (up.canSelfUpdate) await updateApp();
    if (mounted) setState(() => checking = false);
  }

  Future<void> updateServer() async {
    try {
      final r = await store.req('POST', '/api/update/check');
      if (mounted) setState(() => srvMsg = '${r['message']}');
    } catch (e) {
      if (mounted) setState(() => srvMsg = '$e');
    }
  }

  Future<void> updateApp() async {
    String m;
    try {
      m = await up.selfUpdate('${upd['repo'] ?? ''}', store.updateToken);
    } catch (e) {
      m = '$e';
    }
    if (mounted) setState(() => appMsg = m);
  }

  Future<void> removeDevice(Map d) async {
    if (!await uiConfirm(context, 'Remove ${d['name']}?', 'Remove')) return;
    if (!mounted) return;
    await run(context, () => store.req('DELETE', '/api/devices/${seg(d['id'])}'));
    load();
  }

  Future<void> unpair() async {
    if (!await uiConfirm(context, store.guest ? 'Log out?' : 'Unpair this device?', store.guest ? 'Log out' : 'Unpair')) return;
    final nav = navKey.currentState ?? (mounted ? Navigator.of(context) : null);
    await store.unpair();
    nav?.popUntil((r) => r.isFirst);
  }

  // --- a version fits on the right, a whole message (update failed: …) goes below in full
  Widget version(BuildContext context, String k, String v, {bool spin = false}) {
    if (v.length <= 20) return uiKv(context, k, v, lead: spin ? Padding(padding: const EdgeInsets.only(right: 10), child: uiSpin(context)) : null);
    return uiRow(context, minH: 46, title: Text(k, style: ts(context)), sub: SelectableText(v, style: ts(context, color: col(context).muted, size: 12.5)), trail: spin ? uiSpin(context) : null);
  }

  Widget themeSwitch(BuildContext context) {
    final c = col(context);
    const opts = [(ThemeMode.system, Icons.brightness_auto_outlined, 'System'), (ThemeMode.light, Icons.light_mode_outlined, 'Light'), (ThemeMode.dark, Icons.dark_mode_outlined, 'Dark')];
    return Container(
      padding: const EdgeInsets.all(4),
      decoration: BoxDecoration(color: c.panel, border: Border.all(color: c.border), borderRadius: BorderRadius.circular(12)),
      child: Row(children: [
        for (final (m, i, l) in opts)
          Expanded(
            child: Semantics(
              selected: store.theme == m,
              button: true,
              // circle grows from the button's center, not from where the finger landed
              child: Builder(
                builder: (b) => InkWell(
                  borderRadius: BorderRadius.circular(9),
                  onTap: () {
                    final box = b.findRenderObject() as RenderBox;
                    switchTheme(m, box.localToGlobal(box.size.center(Offset.zero)));
                  },
                  child: AnimatedContainer(
                    duration: const Duration(milliseconds: 150),
                    height: 44,
                    decoration: BoxDecoration(color: store.theme == m ? c.text : null, borderRadius: BorderRadius.circular(9)),
                    child: Row(mainAxisAlignment: MainAxisAlignment.center, children: [
                      Icon(i, size: 17, color: store.theme == m ? c.bg : c.muted),
                      const SizedBox(width: 7),
                      Text(l, style: ts(context, color: store.theme == m ? c.bg : c.muted, w: store.theme == m ? FontWeight.w700 : null)),
                    ]),
                  ),
                ),
              ),
            ),
          ),
      ]),
    );
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: store,
        builder: (context, _) {
          final c = col(context);
          // --- phone: its own copy decides (self-update needs it), browser: the server's
          final hasTok = up.canSelfUpdate ? store.updateToken.isNotEmpty : upd['token_set'] == true || store.updateToken.isNotEmpty;
          final local = store.updateToken;
          final masked = local.length > 8 ? '${local.substring(0, local.startsWith('github_pat_') ? 11 : 4)}…${local.substring(local.length - 4)}' : 'set';
          final srv = srvMsg.isNotEmpty ? srvMsg : ('${upd['last'] ?? ''}'.isNotEmpty ? '${upd['last']}' : '${upd['version'] ?? ''}');
          final st = store.status;
          return Scaffold(
            appBar: AppBar(titleSpacing: barSpacing(context), title: const Text('Settings')),
            body: narrow(ListView(padding: const EdgeInsets.fromLTRB(16, 0, 16, 32), children: [
              uiLabel(context, 'Central'),
              uiCard(context, [
                uiKv(context, 'Connection', store.online ? 'online' : 'offline', lead: uiDot(store.online ? c.ok : c.danger)),
                uiKv(context, 'Address', store.base),
                if (!store.guest) ...[
                  uiKv(context, 'Host', '${st?['host'] ?? ''}'),
                  uiKv(context, 'Plan', '${st?['plan'] ?? ''}'),
                ] else
                  uiKv(context, 'Account', '${st?['account'] ?? ''}'),
                if (store.pin.isNotEmpty)
                  uiKv(context, 'Certificate', '${store.pin.substring(0, 12)}…', action: Icons.copy_rounded, onTap: () {
                    Clipboard.setData(ClipboardData(text: store.pin));
                    toast(context, 'Copied');
                  }),
              ]),
              uiLabel(context, 'Appearance'),
              themeSwitch(context),
              if (store.guest && up.canSelfUpdate && up.guestApp) ...[
                uiLabel(context, 'Updates'),
                uiCard(context, [version(context, 'App', appMsg.isNotEmpty ? appMsg : appVer)]),
                const SizedBox(height: 10),
                _ActionButton(
                  icon: Icons.system_update_alt_rounded,
                  label: checking ? 'Checking…' : 'Check for updates',
                  busy: checking,
                  onTap: checking ? null : guestUpdate,
                ),
              ],
              if (!store.guest) ...[
              uiLabel(context, 'Updates'),
              uiCard(context, [
                version(context, 'Server', srv, spin: checking && store.role == 'phone'),
                if (up.canSelfUpdate) version(context, 'App', appMsg.isNotEmpty ? appMsg : appVer),
                if (hasTok && !editTok)
                  uiRow(
                    context,
                    icon: Icons.key_rounded,
                    iconColor: c.ok,
                    title: Text('GitHub token', style: ts(context)),
                    sub: Text(local.isNotEmpty ? masked : 'saved on central', style: ts(context, color: c.muted, size: 12)),
                    trail: Row(mainAxisSize: MainAxisSize.min, children: [
                      IconButton(tooltip: 'Replace', icon: Icon(Icons.edit_outlined, size: 19, color: c.muted), onPressed: () => setState(() => editTok = true)),
                      IconButton(tooltip: 'Remove', icon: Icon(Icons.delete_outline, size: 20, color: c.danger), onPressed: () => run(context, clearToken)),
                    ]),
                  )
                else
                  Padding(
                    padding: const EdgeInsets.all(14),
                    child: _TokenField(onSave: saveToken, onCancel: hasTok ? () => setState(() => editTok = false) : null),
                  ),
              ]),
              const SizedBox(height: 10),
              _ActionButton(
                icon: Icons.system_update_alt_rounded,
                label: checking ? 'Checking…' : 'Check for updates',
                busy: checking,
                onTap: hasTok && !checking && !editTok ? updateAll : null,
              ),
              ],
              if (native.hasNative) ...[
                uiLabel(context, 'Phone'),
                uiCard(context, [
                  uiRow(
                    context,
                    icon: Icons.notifications_none_rounded,
                    iconColor: store.notify ? c.text : c.muted,
                    title: Text('Notifications', style: ts(context)),
                    onTap: () => store.setNotify(!store.notify),
                    trail: Switch(
                      value: store.notify,
                      onChanged: store.setNotify,
                      activeTrackColor: c.text,
                      activeThumbColor: c.bg,
                      inactiveTrackColor: c.bg,
                      inactiveThumbColor: c.muted,
                      trackOutlineColor: WidgetStatePropertyAll(store.notify ? c.text : c.border),
                    ),
                  ),
                  if (!store.guest) ...[uiRow(
                    context,
                    icon: Icons.bedtime_outlined,
                    iconColor: quiet['on'] == true ? c.text : c.muted,
                    title: Text('Quiet hours', style: ts(context)),
                    sub: quiet['on'] == true ? Text('${hm(quiet['from'])} – ${hm(quiet['to'])}', style: ts(context, color: c.muted, size: 12)) : null,
                    onTap: pickQuiet,
                    trail: Switch(
                      value: quiet['on'] == true,
                      onChanged: (v) => v && quiet['from'] == quiet['to'] ? pickQuiet() : run(context, () => saveQuiet(v, (quiet['from'] as num? ?? 0).toInt(), (quiet['to'] as num? ?? 0).toInt())),
                      activeTrackColor: c.text,
                      activeThumbColor: c.bg,
                      inactiveTrackColor: c.bg,
                      inactiveThumbColor: c.muted,
                      trackOutlineColor: WidgetStatePropertyAll(quiet['on'] == true ? c.text : c.border),
                    ),
                  ),
                  uiRow(
                    context,
                    icon: Icons.vpn_lock_outlined,
                    iconColor: store.vpnId.isNotEmpty ? c.text : c.muted,
                    title: Text('OpenVPN profile', style: ts(context)),
                    sub: store.vpnId.isEmpty ? null : Text(store.vpnId, style: ts(context, color: c.muted, size: 12), overflow: TextOverflow.ellipsis),
                    onTap: () => vpnDialog(context),
                    trail: store.vpnId.isEmpty
                        ? Icon(Icons.chevron_right_rounded, size: 20, color: c.muted)
                        : TextButton(
                            onPressed: () async {
                              if (!await native.vpn(store.vpnId) && context.mounted) toast(context, 'OpenVPN Connect not found');
                            },
                            child: Text('Connect', style: ts(context, w: FontWeight.w700)),
                          ),
                  ),],
                ]),
              ],
              uiLabel(context, 'Devices'),
              uiCard(context, [
                for (final d in devs)
                  uiRow(
                    context,
                    minH: 60,
                    pad: 12,
                    icon: d['role'] == 'bridge' ? Icons.terminal_rounded : d['role'] == 'guest' ? Icons.person_outline_rounded : deviceIcon('${d['form'] ?? d['kind'] ?? ''}'),
                    iconColor: d['me'] == true ? c.text : c.muted,
                    title: Row(children: [
                      Flexible(child: Text('${d['name']}', style: ts(context, w: FontWeight.w600), overflow: TextOverflow.ellipsis)),
                      if (d['me'] == true)
                        Container(
                          margin: const EdgeInsets.only(left: 8),
                          padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 1),
                          decoration: BoxDecoration(border: Border.all(color: c.border), borderRadius: BorderRadius.circular(20)),
                          child: Text('this device', style: ts(context, size: 11, color: c.muted)),
                        ),
                    ]),
                    sub: Text(d['role'] == 'bridge' ? 'bridge' : d['role'] == 'guest' ? '${d['account']}' : '${d['form'] ?? d['kind'] ?? ''}', style: ts(context, color: c.muted, size: 12)),
                    trail: d['me'] != true && store.role == 'phone'
                        ? IconButton(tooltip: 'Remove', icon: Icon(Icons.close_rounded, size: 19, color: c.muted), onPressed: () => removeDevice(d))
                        : null,
                  ),
                if (devs.isEmpty) uiRow(context, title: Text('–', style: ts(context, color: c.muted))),
                if (store.role == 'phone')
                  code == null ? uiRow(context, icon: Icons.add_link_rounded, iconColor: c.text, title: Text('Pair new device', style: ts(context)), onTap: newCode) : codeRow(context),
              ]),
              if (store.role == 'phone') ...[
                uiLabel(context, 'Accounts'),
                uiCard(context, [
                  for (final a in accounts)
                    uiRow(
                      context,
                      icon: Icons.person_outline_rounded,
                      iconColor: c.muted,
                      title: Text('${a['name']}', style: ts(context, w: FontWeight.w600)),
                      trail: Row(mainAxisSize: MainAxisSize.min, children: [
                        IconButton(
                          tooltip: a['code'] == true ? 'May change code' : 'Allow code changes',
                          icon: Icon(Icons.code_rounded, size: 19, color: a['code'] == true ? c.ok : c.muted),
                          onPressed: () => run(context, () async {
                            await store.req('PATCH', '/api/accounts/${seg(a['name'])}', {'code': a['code'] != true});
                            await loadAccounts();
                          }),
                        ),
                        IconButton(tooltip: 'Delete', icon: Icon(Icons.close_rounded, size: 19, color: c.muted), onPressed: () => removeAccount(a)),
                      ]),
                    ),
                  uiRow(context, icon: Icons.add_rounded, iconColor: c.text, title: Text('New account', style: ts(context)), onTap: addAccount),
                ]),
              ],
              const SizedBox(height: 28),
              uiCard(context, [
                uiRow(context, icon: Icons.logout_rounded, iconColor: c.danger, title: Text(store.guest ? 'Log out' : 'Unpair this device', style: ts(context, color: c.danger)), onTap: unpair),
              ]),
            ])),
          );
        },
      );
}

// --- openvpn connect profile id, from the profile's edit screen in the openvpn app
Future<void> vpnDialog(BuildContext context) async {
  final c = col(context);
  final v = await showDialog<String>(
    context: context,
    builder: (_) => Fields([store.vpnId], (d, l) {
      final t = l[0];
      Future<void> paste() async {
        final clip = await Clipboard.getData(Clipboard.kTextPlain);
        if ((clip?.text ?? '').trim().isNotEmpty) t.text = clip!.text!.trim();
      }

      return AlertDialog(
        title: Text('OpenVPN profile ID', style: ts(d, size: 15, w: FontWeight.w700)),
        content: TextField(
          controller: t,
          autofocus: true,
          autocorrect: false,
          enableSuggestions: false,
          style: ts(d, size: 13),
          onSubmitted: (x) => Navigator.pop(d, x),
          decoration: InputDecoration(
            hintText: 'Profile ID',
            fillColor: c.bg,
            suffixIcon: IconButton(tooltip: 'Paste', icon: Icon(Icons.content_paste_rounded, size: 18, color: c.muted), onPressed: paste),
          ),
        ),
        actionsPadding: const EdgeInsets.fromLTRB(16, 0, 16, 14),
        actions: [
          if (store.vpnId.isNotEmpty) TextButton(onPressed: () => Navigator.pop(d, ''), child: Text('Remove', style: ts(d, color: c.danger))),
          TextButton(onPressed: () => Navigator.pop(d), child: Text('Cancel', style: ts(d, color: c.muted))),
          TextButton(onPressed: () => Navigator.pop(d, t.text), child: Text('Save', style: ts(d, w: FontWeight.w700))),
        ],
      );
    }),
  );
  if (v != null) await store.setVpn(v);
}

// --- full width secondary action with spinner
class _ActionButton extends StatelessWidget {
  final IconData icon;
  final String label;
  final bool busy;
  final VoidCallback? onTap;
  const _ActionButton({required this.icon, required this.label, this.busy = false, this.onTap});

  @override
  Widget build(BuildContext context) {
    final c = col(context);
    final on = onTap != null;
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(12),
      child: Container(
        height: 48,
        decoration: BoxDecoration(color: c.panel, border: Border.all(color: c.border), borderRadius: BorderRadius.circular(12)),
        child: Row(mainAxisAlignment: MainAxisAlignment.center, children: [
          busy ? uiSpin(context) : Icon(icon, size: 18, color: on ? c.text : c.muted.withValues(alpha: .6)),
          const SizedBox(width: 10),
          Text(label, style: ts(context, w: FontWeight.w600, color: on ? c.text : c.muted.withValues(alpha: .6))),
        ]),
      ),
    );
  }
}

// --- token input: paste, show/hide, format check, enter saves
class _TokenField extends StatefulWidget {
  final Future<void> Function(String) onSave;
  final VoidCallback? onCancel;
  const _TokenField({required this.onSave, this.onCancel});
  @override
  State<_TokenField> createState() => _TokenFieldState();
}

class _TokenFieldState extends State<_TokenField> {
  final ctl = TextEditingController();
  final focus = FocusNode();
  bool show = false, busy = false;
  String err = '';

  @override
  void initState() {
    super.initState();
    ctl.addListener(() => setState(() => err = ''));
    if (widget.onCancel != null) focus.requestFocus();
  }

  @override
  void dispose() {
    ctl.dispose();
    focus.dispose();
    super.dispose();
  }

  String get t => ctl.text.trim();
  bool get valid => RegExp(r'^(github_pat_|ghp_)[A-Za-z0-9_]{20,}$').hasMatch(t);

  Future<void> paste() async {
    final d = await Clipboard.getData(Clipboard.kTextPlain);
    final v = d?.text?.trim() ?? '';
    if (v.isEmpty) return;
    ctl.text = v;
    ctl.selection = TextSelection.collapsed(offset: v.length);
  }

  Future<void> save() async {
    if (t.isEmpty || busy) return;
    if (!valid) return setState(() => err = 'Not a GitHub token');
    setState(() => busy = true);
    try {
      await widget.onSave(t);
    } catch (e) {
      if (mounted) setState(() => err = '$e');
    }
    if (mounted) setState(() => busy = false);
  }

  @override
  Widget build(BuildContext context) {
    final c = col(context);
    final has = t.isNotEmpty;
    final bad = err.isNotEmpty;
    OutlineInputBorder b(Color x) => OutlineInputBorder(borderRadius: BorderRadius.circular(10), borderSide: BorderSide(color: x));
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      Row(children: [
        Icon(Icons.key_rounded, size: 19, color: c.muted),
        const SizedBox(width: 12),
        Expanded(child: Text('GitHub token', style: ts(context))),
      ]),
      const SizedBox(height: 10),
      TextField(
        controller: ctl,
        focusNode: focus,
        obscureText: !show,
        obscuringCharacter: '•',
        autocorrect: false,
        enableSuggestions: false,
        keyboardType: TextInputType.visiblePassword,
        textInputAction: TextInputAction.done,
        onSubmitted: (_) => save(),
        style: ts(context, size: 13),
        decoration: InputDecoration(
          hintText: 'github_pat_…',
          fillColor: c.bg,
          contentPadding: const EdgeInsets.fromLTRB(12, 13, 4, 13),
          enabledBorder: b(bad ? c.danger : c.border),
          focusedBorder: b(bad ? c.danger : c.muted),
          suffixIconConstraints: const BoxConstraints(minHeight: 44, minWidth: 44),
          suffixIcon: has
              ? IconButton(tooltip: show ? 'Hide' : 'Show', icon: Icon(show ? Icons.visibility_off_outlined : Icons.visibility_outlined, size: 18, color: c.muted), onPressed: () => setState(() => show = !show))
              : IconButton(tooltip: 'Paste', icon: Icon(Icons.content_paste_rounded, size: 18, color: c.muted), onPressed: paste),
        ),
      ),
      if (bad)
        Padding(
          padding: const EdgeInsets.only(top: 8, left: 2),
          child: Row(children: [
            Icon(Icons.error_outline_rounded, size: 15, color: c.danger),
            const SizedBox(width: 6),
            Expanded(child: Text(err, style: ts(context, size: 12.5, color: c.danger))),
          ]),
        ),
      const SizedBox(height: 12),
      Row(children: [
        if (widget.onCancel != null) ...[
          Expanded(child: _pill(context, 'Cancel', widget.onCancel)),
          const SizedBox(width: 8),
        ],
        Expanded(
          child: _pill(context, 'Save', has && !busy ? save : null, primary: true, busy: busy),
        ),
      ]),
    ]);
  }

  Widget _pill(BuildContext context, String label, VoidCallback? onTap, {bool primary = false, bool busy = false}) {
    final c = col(context);
    final on = onTap != null;
    final fg = primary ? (on ? c.bg : c.muted) : c.text;
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(10),
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 150),
        height: 44,
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: primary ? (on || busy ? c.text : c.bg) : null,
          border: Border.all(color: primary && (on || busy) ? c.text : c.border),
          borderRadius: BorderRadius.circular(10),
        ),
        child: busy ? SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2, color: c.bg)) : Text(label, style: ts(context, color: fg, w: FontWeight.w700)),
      ),
    );
  }
}
