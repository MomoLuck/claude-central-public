import 'dart:async';

import 'package:flutter/material.dart';

import 'autoscroll.dart';
import 'native.dart' as native;
import 'notify_web.dart' if (dart.library.io) 'notify_io.dart';
import 'pair.dart';
import 'routes.dart';
import 'session_menu.dart';
import 'session_view.dart';
import 'store.dart';
import 'theme.dart';
import 'ui.dart';
import 'usage.dart';

final store = Store();
final navKey = GlobalKey<NavigatorState>();

// --- tap on a notification: a session id, or a page like /apps/<id>
void openSession(String sid) {
  if (!store.paired) return;
  if (sid.startsWith('/')) {
    // cold start: the navigator may not be built yet
    navKey.currentState == null ? WidgetsBinding.instance.addPostFrameCallback((_) => urls.apply(sid)) : urls.apply(sid);
    return;
  }
  // via the url: also closes a page docked next to the list (wide layout)
  urls.apply('/s/$sid');
  if (store.current != sid) store.open(sid);
}

// --- phone offline: start the openvpn connect profile, at most once a minute
DateTime _vpnTry = DateTime(0);
Future<void> autoVpn() async {
  if (!native.hasNative || store.vpnId.isEmpty || !store.paired) return;
  await Future.delayed(const Duration(seconds: 4));
  if (store.online || DateTime.now().difference(_vpnTry).inSeconds < 60) return;
  _vpnTry = DateTime.now();
  await native.vpn(store.vpnId);
}

class CentralApp extends StatelessWidget {
  const CentralApp({super.key});
  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: store,
        builder: (_, _) => MaterialApp(
          title: 'claude-central',
          navigatorKey: navKey,
          navigatorObservers: [urls.root],
          debugShowCheckedModeBanner: false,
          themeMode: store.theme,
          theme: lightTheme,
          darkTheme: darkTheme,
          themeAnimationDuration: Duration.zero,
          builder: (ctx, child) => Listener(
            onPointerDown: (_) {
              askPermission();
              store.active();
            },
            onPointerHover: (_) => store.active(),
            onPointerSignal: (_) => store.active(),
            child: ThemeReveal(
              child: ColoredBox(
                color: Theme.of(ctx).scaffoldBackgroundColor,
                child: AutoScroll(child: store.paired && store.approvals.isNotEmpty ? Column(children: [ApprovalBar(store.approvals.first), Expanded(child: child ?? const SizedBox())]) : child ?? const SizedBox()),
              ),
            ),
          ),
          home: !store.ready ? const Scaffold() : (store.paired ? const Shell() : const PairPage()),
        ),
      );
}

// --- sign-in request from another app (e.g. a notes app): allow or deny, on top of every page
class ApprovalBar extends StatelessWidget {
  const ApprovalBar(this.a, {super.key});
  final J a;

  @override
  Widget build(BuildContext context) {
    final c = col(context);
    final name = '${a['app']}';
    return Material(
      color: Theme.of(context).scaffoldBackgroundColor,
      child: SafeArea(
        bottom: false,
        child: Container(
          margin: const EdgeInsets.fromLTRB(10, 8, 10, 4),
          padding: const EdgeInsets.fromLTRB(14, 10, 8, 10),
          decoration: BoxDecoration(border: Border.all(color: c.accent), borderRadius: BorderRadius.circular(8)),
          child: Row(children: [
            Expanded(
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
                Text(name.isEmpty ? 'Sign-in' : name[0].toUpperCase() + name.substring(1), style: ts(context, w: FontWeight.w700)),
                Text('${a['text']}', style: ts(context, color: c.muted, size: 13), maxLines: 2, overflow: TextOverflow.ellipsis),
              ]),
            ),
            TextButton(onPressed: () => run(context, () => store.answerApproval('${a['id']}', false)), child: Text('Deny', style: ts(context, color: c.muted))),
            TextButton(onPressed: () => run(context, () => store.answerApproval('${a['id']}', true)), child: Text('Allow', style: ts(context, color: c.accent, w: FontWeight.w700))),
          ]),
        ),
      ),
    );
  }
}

// --- main screen: transcript + prompt, session menu top left (phone) or docked (wide)
class Shell extends StatefulWidget {
  const Shell({super.key});
  @override
  State<Shell> createState() => ShellState();
}

class ShellState extends State<Shell> {
  Widget? pane;
  // new on every menu tap, so the same page again starts fresh
  var paneNav = GlobalKey<NavigatorState>();
  var paneTrack = RouteTrack();

  void setPane(Widget? p) => setState(() {
        pane = p;
        paneNav = GlobalKey<NavigatorState>();
        paneTrack = RouteTrack();
      });

  @override
  void initState() {
    super.initState();
    urls.shell = this;
    // paired just now: the url follows from here on
    WidgetsBinding.instance.addPostFrameCallback((_) => urls.begin());
  }

  @override
  void dispose() {
    if (urls.shell == this) urls.shell = null;
    super.dispose();
  }

  int seenOpens = store.opens;

  // --- a session opened from outside (notification) replaces the open page
  @override
  Widget build(BuildContext context) => ListenableBuilder(
      listenable: store,
      builder: (context, _) {
        if (store.opens != seenOpens) {
          seenOpens = store.opens;
          pane = null;
        }
        final w = wide(context);
        urls.pane = w && pane != null ? paneTrack : null;
        return w ? _wide(context) : _main(context, false);
      });

  // --- pages pushed from a pane (app detail) stay in the pane, the menu stays visible
  Widget _wide(BuildContext context) => Scaffold(
        body: Row(children: [
          SizedBox(width: 300, child: SessionMenu(page: pane, onPage: setPane)),
          Container(width: 1, color: col(context).border),
          Expanded(
            child: pane == null
                ? _main(context, true)
                // system back pops inside the pane first (app detail -> hosts)
                : NavigatorPopHandler(
                    onPopWithResult: (_) => paneNav.currentState?.maybePop(),
                    child: Navigator(key: paneNav, observers: [paneTrack], onGenerateRoute: (_) => pageRoute(pane!)),
                  ),
          ),
        ]),
      );

  Widget _main(BuildContext context, bool docked) {
    final c = col(context);
    final s = store.session;
    final five = (store.usage?['limits'] as List?)?.where((l) => l['kind'] == 'session').firstOrNull;
    // phone back after a session opened from the watch page: back to that page first
    return PopScope(
      canPop: docked || !urls.canBack,
      onPopInvokedWithResult: (did, _) {
        if (!did) urls.back();
      },
      child: Scaffold(
      drawer: docked ? null : const SessionMenu(),
      appBar: AppBar(
        automaticallyImplyLeading: false,
        titleSpacing: docked ? 16 : null,
        leading: docked
            ? null
            : Builder(
                builder: (ctx) => IconButton(
                  icon: Stack(clipBehavior: Clip.none, children: [
                    const Icon(Icons.menu, size: 22),
                    if (store.sessions.any((x) => x['id'] != store.current && ((x['pending'] ?? 0) > 0)))
                      Positioned(right: -2, top: -2, child: Container(width: 8, height: 8, decoration: BoxDecoration(color: c.warn, shape: BoxShape.circle))),
                  ]),
                  onPressed: () => Scaffold.of(ctx).openDrawer(),
                ),
              ),
        title: Row(children: [
          if (s != null) Container(width: 8, height: 8, margin: const EdgeInsets.only(right: 8), decoration: BoxDecoration(color: statusColor(context, s), shape: BoxShape.circle)),
          Flexible(child: Text(s?['name'] ?? 'claude-central', overflow: TextOverflow.ellipsis)),
        ]),
        actions: [
          if (!store.online) Padding(padding: const EdgeInsets.only(right: 4), child: Icon(Icons.cloud_off, size: 18, color: c.danger)),
          if (five != null)
            InkWell(
              onTap: () => docked ? setPane(const UsagePage()) : Navigator.push(context, pageRoute(const UsagePage())),
              child: Padding(padding: const EdgeInsets.all(12), child: Text('${five['percent']}%', style: ts(context, color: c.muted, size: 12.5))),
            ),
        ],
        bottom: PreferredSize(preferredSize: const Size.fromHeight(1), child: Container(height: 1, color: c.border)),
      ),
      body: s == null ? const _Empty() : SessionView(key: ValueKey(s['id'])),
    ));
  }
}

class _Empty extends StatelessWidget {
  const _Empty();
  @override
  Widget build(BuildContext context) => Center(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          Text('✻', style: ts(context, size: 34)),
          const SizedBox(height: 14),
          OutlinedButton(onPressed: () => newSession(context), child: Text('New session', style: ts(context))),
        ]),
      );
}
