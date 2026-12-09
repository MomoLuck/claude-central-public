import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';

import 'app.dart';
import 'app_page.dart';
import 'hosts.dart';
import 'netmap.dart';
import 'reports.dart';
import 'settings.dart';
import 'ui.dart';
import 'url_web.dart' if (dart.library.io) 'url_io.dart';
import 'usage.dart';
import 'webpage.dart';

// --- web urls: #/usage, #/hosts, #/settings, #/morning, #/apps/<id>, #/s/<sid>. back/forward/reload follow them
String? routeOf(Widget p) => switch (p) {
      UsagePage() => '/usage',
      HostsPage() => '/hosts',
      NetMapPage() => '/network',
      SettingsPage() => '/settings',
      MorningPage() => '/morning',
      AppPage(:final id) => '/apps/${Uri.encodeComponent(id)}',
      WebPage(:final id) => '/pages/${Uri.encodeComponent(id)}',
      ReportPage(:final folder) => '/reports/${Uri.encodeComponent(folder)}',
      _ => null,
    };

Route<void> pageRoute(Widget p) => MaterialPageRoute(settings: RouteSettings(name: routeOf(p)), builder: (_) => p);

Widget? pageOf(String h) => switch (h) {
      '/usage' => const UsagePage(),
      '/hosts' => const HostsPage(),
      '/network' => const NetMapPage(),
      '/settings' => const SettingsPage(),
      '/morning' => const MorningPage(),
      _ => h.startsWith('/reports/') && h.length > 9
          ? ReportPage(Uri.decodeComponent(h.substring(9)))
          : h.startsWith('/pages/') && h.length > 7
          ? webPageOf(Uri.decodeComponent(h.substring(7)))
          : h.startsWith('/apps/') && h.length > 6
              ? AppPage(Uri.decodeComponent(h.substring(6)))
              : null,
    };

// --- dialogs, sheets and menus open anywhere in the app. an embedded page (iframe on web) would
// otherwise swallow clicks meant for a dialog lying over it
final popupOpen = ValueNotifier<bool>(false);
final Set<Route> _popups = {};
void _popup(Route? r, bool on) {
  if (r is! PopupRoute) return;
  on ? _popups.add(r) : _popups.remove(r);
  prunePopups();
}

// a navigator thrown away with a menu still open says nothing: drop what is no longer on screen
void prunePopups() {
  _popups.removeWhere((r) => r.navigator == null || !r.isActive);
  popupOpen.value = _popups.isNotEmpty;
}

// --- open routes of one navigator, the top named one is what's shown
class RouteTrack extends NavigatorObserver {
  final List<Route> stack = [];
  String? get top {
    stack.removeWhere((r) => !r.isActive && r.navigator == null);
    for (final r in stack.reversed) {
      // '/' = the app's home route, not a page
      if (r is PageRoute && r.isActive && r.settings.name != null && r.settings.name != '/') return r.settings.name;
    }
    return null;
  }

  @override
  void didPush(Route route, Route? previousRoute) {
    stack.add(route);
    _popup(route, true);
    urls.sync();
  }

  @override
  void didPop(Route route, Route? previousRoute) {
    stack.remove(route);
    _popup(route, false);
    urls.sync();
  }

  @override
  void didRemove(Route route, Route? previousRoute) {
    stack.remove(route);
    _popup(route, false);
    urls.sync();
  }

  @override
  void didReplace({Route? newRoute, Route? oldRoute}) {
    _popup(oldRoute, false);
    _popup(newRoute, true);
    final i = oldRoute == null ? -1 : stack.indexOf(oldRoute);
    if (i >= 0 && newRoute != null) {
      stack[i] = newRoute;
    } else if (newRoute != null) {
      stack.add(newRoute);
    }
    urls.sync();
  }
}

final urls = Urls();

class Urls {
  final root = RouteTrack();
  // the docked pane, set by the shell (null = transcript shown)
  RouteTrack? pane;
  // mirror of our history entries, idx = where the browser is
  List<String> hs = [];
  int idx = 0;
  bool live = false, queued = false;

  String shown() {
    final top = root.top ?? pane?.top;
    if (top != null) return top;
    return store.current == null ? '/' : '/s/${store.current}';
  }

  // --- before runApp: own history on, then after the first frame jump to the url it was loaded with
  void start() {
    if (!urlRouting) return;
    urlInit(_pop);
    store.addListener(sync);
  }

  void begin() {
    if (!urlRouting || live || !store.paired) return;
    final h = urlNow();
    if (h.isNotEmpty && h != '/') apply(h);
    SchedulerBinding.instance.addPostFrameCallback((_) {
      hs = [shown()];
      idx = 0;
      urlReplace(hs[0], 0);
      live = true;
    });
  }

  // --- app changed what's shown: new entry, or back if it's the one before (in-app back arrow)
  void sync() {
    if (!urlRouting || !live || queued) return;
    queued = true;
    SchedulerBinding.instance.addPostFrameCallback((_) {
      queued = false;
      if (!live) return;
      final h = shown();
      if (h == hs[idx]) return;
      // nothing was shown yet (sessions still loading): no extra entry for that
      if (hs[idx] == '/') {
        hs[idx] = h;
        urlReplace(h, idx);
        return;
      }
      if (idx > 0 && hs[idx - 1] == h) {
        idx--;
        urlBack();
        return;
      }
      hs = [...hs.take(idx + 1), h];
      idx++;
      urlPush(h, idx);
    });
    SchedulerBinding.instance.ensureVisualUpdate();
  }

  // --- browser back/forward or a typed url
  void _pop(int? i, String h) {
    if (!live) return;
    if (i == null) {
      hs = [...hs.take(idx + 1), h];
      idx++;
      urlReplace(h, idx);
    } else {
      idx = i;
      while (hs.length <= idx) {
        hs.add(h);
      }
      hs[idx] = h;
    }
    if (h != shown()) apply(h);
  }

  void apply(String h) {
    final nav = navKey.currentState;
    if (nav == null || !store.paired) return;
    nav.popUntil((r) => r.isFirst);
    final s = RegExp(r'^/s/(.+)$').firstMatch(h);
    if (s != null) {
      final sid = Uri.decodeComponent(s[1]!);
      shell?.setPane(null);
      if (store.current != sid && (store.sessions.isEmpty || store.sessions.any((x) => x['id'] == sid))) store.open(sid);
      return;
    }
    final p = pageOf(h);
    final pages = p == null ? <Widget>[] : [if (p is AppPage) const HostsPage(), p];
    final sh = shell;
    if (sh != null && sh.mounted && wide(sh.context)) {
      sh.setPane(pages.firstOrNull);
      if (pages.length > 1) SchedulerBinding.instance.addPostFrameCallback((_) => sh.paneNav.currentState?.push(pageRoute(pages[1])));
      return;
    }
    shell?.setPane(null);
    for (final x in pages) {
      nav.push(pageRoute(x));
    }
  }

  ShellState? shell;

  // --- phone: a session opened from a page (the watch page, Last night). back goes to that page, then to the
  // session that was open before. web has the browser history for that
  String? backPage, backFrom, backSession;
  bool get canBack => backPage != null && store.current == backFrom;

  void openFrom(String page, String sid) {
    final prev = store.current;
    apply('/s/$sid');
    final sh = shell;
    if (urlRouting || sh == null || !sh.mounted || wide(sh.context)) return;
    backPage = page;
    backFrom = sid;
    backSession = prev;
  }

  void back() {
    final p = backPage, prev = backSession, ok = canBack;
    backPage = backFrom = backSession = null;
    if (!ok) return;
    if (prev != null && prev != store.current && store.sessions.any((x) => x['id'] == prev)) store.open(prev);
    apply(p!);
  }
}

// --- name comes from the list once it's loaded, until then the id stands in
Widget webPageOf(String id) {
  final p = store.webPages.where((p) => p['id'] == id).firstOrNull;
  return WebPage(id, p == null ? id : '${p['name']}');
}
