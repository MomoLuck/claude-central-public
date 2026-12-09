import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'app.dart';
import 'store.dart';
import 'theme.dart';
import 'ui.dart';

// --- hosts of a guest account: name + address + user, own ssh key, the command that lets the key in.
// no apps, autofixes or network map (those stay with the owner)
class GuestHostsPage extends StatefulWidget {
  const GuestHostsPage({super.key});
  @override
  State<GuestHostsPage> createState() => _GuestHostsPageState();
}

class _GuestHostsPageState extends State<GuestHostsPage> {
  J? data;
  String err = '';

  @override
  void initState() {
    super.initState();
    load();
  }

  Future<void> load() async {
    try {
      final r = jmap(await store.req('GET', '/api/guest-hosts'));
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

  Future<void> add() async {
    final c = col(context);
    final v = await showDialog<List<String>>(
      context: context,
      builder: (_) => Fields(['', '', '', '22'], (d, t) {
        Widget f(int i, String hint, {TextInputType? kb}) => Padding(
              padding: const EdgeInsets.only(bottom: 10),
              child: TextField(controller: t[i], autofocus: i == 0, autocorrect: false, enableSuggestions: false, keyboardType: kb, style: ts(d, size: 13), decoration: InputDecoration(hintText: hint)),
            );
        return AlertDialog(
          title: Text('New host', style: ts(d, size: 15, w: FontWeight.w700)),
          content: Column(mainAxisSize: MainAxisSize.min, children: [
            f(0, 'Name'),
            f(1, 'Address', kb: TextInputType.url),
            f(2, 'User'),
            f(3, 'Port', kb: TextInputType.number),
          ]),
          actions: [
            TextButton(onPressed: () => Navigator.pop(d), child: Text('Cancel', style: ts(d, color: c.muted))),
            TextButton(onPressed: () => Navigator.pop(d, [for (final x in t) x.text]), child: Text('Add', style: ts(d, w: FontWeight.w700))),
          ],
        );
      }),
    );
    if (v == null || !mounted) return;
    await run(context, () async {
      final r = jmap(await store.req('POST', '/api/guest-hosts', {'name': v[0].trim(), 'host': v[1].trim(), 'user': v[2].trim(), 'port': int.tryParse(v[3].trim()) ?? 22}));
      if (mounted) setState(() => data = r);
    });
  }

  Future<void> remove(J h) async {
    if (!await uiConfirm(context, 'Remove ${h['name']}?', 'Remove')) return;
    if (!mounted) return;
    await run(context, () async {
      final r = jmap(await store.req('DELETE', '/api/guest-hosts/${seg(h['name'])}'));
      if (mounted) setState(() => data = r);
    });
  }

  @override
  Widget build(BuildContext context) {
    final c = col(context);
    final hosts = jlist(data?['hosts']);
    final cmd = '${data?['install'] ?? ''}';
    return Scaffold(
      appBar: AppBar(titleSpacing: barSpacing(context), title: const Text('Hosts')),
      body: narrow(RefreshIndicator(
        onRefresh: load,
        child: ListView(padding: const EdgeInsets.fromLTRB(16, 0, 16, 32), children: [
          uiLabel(context, 'Hosts'),
          uiCard(context, [
            for (final h in hosts)
              uiRow(
                context,
                icon: Icons.dns_outlined,
                iconColor: c.text,
                title: Text('${h['name']}', style: ts(context, w: FontWeight.w600)),
                sub: Text('${h['user']}@${h['host']}${h['port'] == 22 ? '' : ':${h['port']}'}', style: ts(context, color: c.muted, size: 12)),
                trail: IconButton(tooltip: 'Remove', icon: Icon(Icons.close_rounded, size: 19, color: c.muted), onPressed: () => remove(h)),
              ),
            if (err.isNotEmpty) uiRow(context, title: Text(err, style: ts(context, color: c.danger, size: 12.5))),
            uiRow(context, icon: Icons.add_rounded, iconColor: c.text, title: Text('New host', style: ts(context)), onTap: data == null ? null : add),
          ]),
          if (cmd.isNotEmpty) ...[
            uiLabel(context, 'SSH key'),
            uiCard(context, [
              Padding(
                padding: const EdgeInsets.fromLTRB(14, 12, 8, 12),
                child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Expanded(child: SelectableText(cmd, style: ts(context, size: 12, color: c.muted))),
                  IconButton(
                    tooltip: 'Copy',
                    icon: Icon(Icons.copy_rounded, size: 18, color: c.muted),
                    onPressed: () {
                      Clipboard.setData(ClipboardData(text: cmd));
                      toast(context, 'Copied');
                    },
                  ),
                ]),
              ),
            ]),
          ],
        ]),
      )),
    );
  }
}
