import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

import 'md.dart';
import 'native.dart' as native;
import 'net_web.dart' if (dart.library.io) 'net_io.dart' as net;
import 'notify_web.dart' if (dart.library.io) 'notify_io.dart';

typedef J = Map<String, dynamic>;

// --- json from central: one object, a list of objects (missing = empty)
// --- one path segment for /api/..., ids come from urls and links too
String seg(Object? x) => Uri.encodeComponent('$x');

J jmap(Object? x) => (x as Map? ?? const {}).cast<String, dynamic>();
List<J> jlist(Object? x) => [for (final e in x as List? ?? const []) jmap(e)];

// --- expected trouble (offline, http errors) stays quiet, anything else is a bug: into the log
void quiet(Object e, [StackTrace? st]) {
  if (e is ApiError) return;
  debugPrint('central: $e${st == null ? '' : '\n$st'}');
}

class ApiError implements Exception {
  final String msg;
  final int code;
  ApiError(this.msg, this.code);
  @override
  String toString() => msg;
}

const modes = ['default', 'acceptEdits', 'plan', 'auto'];

// --- what this device is, browsers report the os they run on
String get deviceKind => defaultTargetPlatform == TargetPlatform.android || defaultTargetPlatform == TargetPlatform.iOS ? 'phone' : 'pc';
// --- model picker ('' = default) and the /model slash list (claude code's own aliases too), both here
const models = ['', 'fable', 'opus', 'sonnet', 'haiku', 'gemma4:12b', 'gemma4:26b'];
const slashModels = ['default', 'opus', 'sonnet', 'haiku', 'fable', 'best', 'opusplan', 'gemma4:12b', 'gemma4:26b'];

class Store extends ChangeNotifier {
  // --- what a page asked us to remember for it (it has no storage of its own): e.g. 'fs&crt'
  String pageFlags(String id) => _p.getString('page-flags-$id') ?? '';
  void setPageFlags(String id, String f) => _p.setString('page-flags-$id', f);
  late SharedPreferences _p;
  String base = '', token = '', pin = '', device = '', role = '', updateToken = '', vpnId = '';
  bool notify = true;
  ThemeMode theme = ThemeMode.system;
  bool ready = false, online = false;

  List<J> sessions = [];
  String? current;
  final Map<String, List<J>> events = {};
  // n of events[sid][0]: long sessions only keep the tail, no placeholder per older event
  final Map<String, int> evBase = {};
  final Map<String, String> deltas = {};
  final streamed = ValueNotifier(0);
  // slash commands per session, from claude's own list
  final Map<String, List<J>> cmds = {};
  final Set<String> _cmdLoading = {};
  // messages typed while central was unreachable, sent in order on the next connect
  List<J> outbox = [];
  Future<void>? _flushRun;
  bool _flushAgain = false;
  // report cards read on this device: sid -> 'updated' when read, anything older than reportBase counts as read
  Map<String, int> reportSeen = {};
  int reportBase = 0;
  J? usage;
  // when the usage numbers last came in, old ones get a time in the app
  DateTime? usageAt;
  J? status;

  http.Client? _c;
  WebSocketChannel? _ws;
  Timer? _retry;
  int _fails = 0;
  int _gen = 0;

  bool get paired => token.isNotEmpty;

  // --- report not read here yet: changed after the last look on this device
  bool reportUnread(J s) {
    final u = (s['updated'] as num?)?.toInt() ?? 0;
    return u > reportBase && u > (reportSeen['${s['id']}'] ?? 0);
  }

  void markReports(Iterable<J> list) {
    var hit = false;
    for (final s in list) {
      if (!reportUnread(s)) continue;
      reportSeen['${s['id']}'] = (s['updated'] as num?)?.toInt() ?? 0;
      hit = true;
    }
    if (!hit) return;
    // deleted sessions drop out
    final ids = sessions.map((s) => '${s['id']}').toSet();
    reportSeen.removeWhere((k, _) => !ids.contains(k));
    _p.setString('report_seen', jsonEncode(reportSeen));
    notifyListeners();
  }

  // last message per session for the report cards, kept so a page opens with them right away
  final Map<String, J> reportTexts = {};

  // --- tick a task line on a report card: shown at once, back to before if central says no
  Future<void> checkReport(String sid, int line, String src, bool done) async {
    final r = reportTexts[sid];
    if (r == null) return;
    final old = '${r['text'] ?? ''}', ts = r['ts'];
    final now = tickTask(old, line, src, done);
    if (now != null) {
      reportTexts[sid] = {...r, 'text': now};
      notifyListeners();
    }
    try {
      final j = jmap(await req('POST', '/api/reports/${Uri.encodeComponent(sid)}/check', {'ts': ts, 'line': line, 'src': src, 'done': done}));
      if (reportTexts[sid]?['ts'] == j['ts']) reportTexts[sid] = {...reportTexts[sid]!, 'text': j['text']};
    } catch (_) {
      if (reportTexts[sid]?['ts'] == ts) reportTexts[sid] = {...reportTexts[sid]!, 'text': old};
      rethrow;
    } finally {
      notifyListeners();
    }
  }

  Future<void> fetchReports(List<String> ids) async {
    if (ids.isEmpty) return;
    for (final r in jlist(await req('GET', '/api/reports?ids=${ids.map(Uri.encodeComponent).join(',')}'))) {
      reportTexts['${r['id']}'] = r;
    }
    notifyListeners();
  }
  J? get session => sessions.where((s) => s['id'] == current).firstOrNull;
  List<J> get log => events[current] ?? const [];

  Future<void> load() async {
    _p = await SharedPreferences.getInstance();
    base = _p.getString('base') ?? '';
    updateToken = _p.getString('update_token') ?? '';
    token = _p.getString('token') ?? '';
    pin = _p.getString('pin') ?? '';
    device = _p.getString('device') ?? '';
    role = _p.getString('role') ?? '';
    current = _p.getString('current');
    theme = ThemeMode.values[_p.getInt('theme') ?? ThemeMode.system.index];
    notify = _p.getBool('notify') ?? true;
    vpnId = _p.getString('vpn_id') ?? '';
    form = _p.getString('form') ?? '';
    _form();
    try {
      outbox = jlist(jsonDecode(_p.getString('outbox') ?? '[]'));
    } catch (e, st) {
      quiet(e, st);
    }
    try {
      reportSeen = (jsonDecode(_p.getString('report_seen') ?? '{}') as Map).map((k, v) => MapEntry('$k', (v as num).toInt()));
    } catch (e, st) {
      quiet(e, st);
    }
    reportBase = _p.getInt('report_base') ?? 0;
    // first start with reports: everything already there counts as read
    if (reportBase == 0) {
      reportBase = DateTime.now().millisecondsSinceEpoch;
      _p.setInt('report_base', reportBase);
    }
    // --- attachments didn't fit on disk: back into the draft instead of going out without them
    for (final m in outbox.where((m) => m['lost'] == true).toList()) {
      _toDraft(m);
      outbox.remove(m);
    }
    ready = true;
    notifyListeners();
    if (paired) {
      connect();
      _watch();
    }
  }

  // --- background watcher on the phone, follows pairing + the switch
  void _watch() => paired && notify ? native.watch(base, token, pin) : native.unwatch();

  Future<void> setNotify(bool on) async {
    notify = on;
    await _p.setBool('notify', on);
    if (on) await native.permit();
    _watch();
    notifyListeners();
  }

  Future<void> setVpn(String id) async {
    vpnId = id.trim();
    await _p.setString('vpn_id', vpnId);
    notifyListeners();
  }

  // --- old builds saved map positions, netmap only clears them now (can go in a few releases)
  String get mapPos => _p.getString('map_pos') ?? '';
  void saveMapPos(String j) => _p.setString('map_pos', j);

  // --- unsent text per session, survives closing the tab
  String draft(String sid) => _p.getString('draft.$sid') ?? '';
  void saveDraft(String sid, String t) => t.trim().isEmpty ? _p.remove('draft.$sid') : _p.setString('draft.$sid', t);

  // --- outbox message that won't go out as is: its text goes under the draft
  void _toDraft(J m) {
    final sid = '${m['sid']}';
    saveDraft(sid, [draft(sid), '${m['text']}'].where((t) => t.trim().isNotEmpty).join('\n'));
  }

  void setTheme(ThemeMode m) {
    theme = m;
    _p.setInt('theme', m.index);
    notifyListeners();
  }

  static String norm(String a) {
    a = a.trim();
    if (a.isEmpty) return net.defaultBase();
    if (!a.contains('://')) a = 'https://$a${a.contains(':') ? '' : ':7878'}';
    return a.endsWith('/') ? a.substring(0, a.length - 1) : a;
  }

  // --- raw bytes (guest app download)
  Future<Uint8List> bytes(String path) => _send('GET', path, null, const Duration(minutes: 5));

  // --- http
  Future<dynamic> req(String method, String path, [Object? body]) async {
    final text = utf8.decode(await _send(method, path, body));
    return text.isEmpty ? null : jsonDecode(text);
  }

  Future<Uint8List> _send(String method, String path, [Object? body, Duration wait = const Duration(seconds: 30)]) async {
    _c ??= net.makeClient(pin, tofu: !paired);
    final r = http.Request(method, Uri.parse('$base$path'));
    r.headers['authorization'] = 'Bearer $token';
    if (body != null) {
      r.headers['content-type'] = 'application/json';
      r.body = jsonEncode(body);
    }
    final http.Response res;
    try {
      res = await http.Response.fromStream(await _c!.send(r).timeout(wait));
    } catch (e) {
      throw ApiError(net.certError(e) ? 'certificate does not match tthe owner's central' : 'central is not reachable', 0);
    }
    if (res.statusCode == 401 && paired && path != '/api/pair') {
      await unpair(local: true);
    }
    if (res.statusCode >= 400) {
      final text = utf8.decode(res.bodyBytes, allowMalformed: true);
      throw ApiError(text.isEmpty ? 'error ${res.statusCode}' : text, res.statusCode);
    }
    return res.bodyBytes;
  }

  // --- pairing
  Future<void> pair(String addr, String code, String name) async {
    _fresh(addr);
    await _adopt(await req('POST', '/api/pair', {'code': code.trim(), 'name': name.trim(), 'kind': deviceKind}));
  }

  // --- guest account: name + password instead of a code, central gives a token for this device
  Future<void> login(String addr, String user, String password, String name) async {
    _fresh(addr);
    await _adopt(await req('POST', '/api/login', {'name': user.trim(), 'password': password, 'device': name.trim(), 'kind': deviceKind}));
  }

  bool get guest => role == 'guest';

  void _fresh(String addr) {
    base = norm(addr);
    pin = '';
    token = '';
    _c?.close();
    _c = null;
  }

  Future<void> _adopt(dynamic r) async {
    token = r['token'];
    role = r['role'];
    device = r['name'];
    pin = net.seenFp;
    _c?.close();
    _c = null;
    await _p.setString('base', base);
    await _p.setString('token', token);
    await _p.setString('pin', pin);
    await _p.setString('device', device);
    await _p.setString('role', role);
    notifyListeners();
    connect();
    if (notify) native.permit();
    _watch();
  }

  // --- token saved offline or before pairing: deliver it on the next connect.
  // only while pending, so a token removed on another device stays removed
  Future<void> pushUpdateToken({bool quiet = true}) async {
    if (role != 'phone' || updateToken.isEmpty || !(_p.getBool('update_token_pending') ?? true)) return;
    try {
      await req('POST', '/api/update', {'token': updateToken});
      await _p.setBool('update_token_pending', false);
    } catch (_) {
      if (!quiet) rethrow;
    }
  }

  Future<void> setUpdateToken(String t) async {
    updateToken = t;
    await _p.setString('update_token', t);
    await _p.setBool('update_token_pending', t.isNotEmpty);
  }

  Future<void> unpair({bool local = false}) async {
    if (!local) {
      try {
        final devs = await req('GET', '/api/devices') as List;
        final me = devs.where((d) => d['me'] == true).firstOrNull;
        if (me != null) await req('DELETE', '/api/devices/${seg(me['id'])}');
      } catch (e, st) {
        quiet(e, st);
      }
    }
    _gen++;
    _ws?.sink.close();
    _retry?.cancel();
    _beat?.cancel();
    _beat = null;
    _c?.close();
    _c = null;
    token = '';
    pin = '';
    role = '';
    me = '';
    current = null;
    sessions = [];
    events.clear();
    evBase.clear();
    deltas.clear();
    cmds.clear();
    owner.clear();
    // typed offline and not sent: keep the text as draft, a new pairing finds it there
    outbox.forEach(_toDraft);
    outbox.clear();
    status = null;
    usage = null;
    usageAt = null;
    approvals = [];
    webPages = [];
    morning = [];
    reportTexts.clear();
    online = false;
    await _p.remove('token');
    await _p.remove('pin');
    await _p.remove('role');
    await _p.remove('current');
    await _p.remove('outbox');
    native.unwatch();
    notifyListeners();
  }

  // --- websocket with reconnect
  void connect() {
    final gen = ++_gen;
    _retry?.cancel();
    _ws?.sink.close();
    final u = Uri.parse('${base.replaceFirst('http', 'ws')}/api/ws');
    try {
      final ws = net.makeSocket(u, pin, token);
      _ws = ws;
      ws.stream.listen((m) {
        if (gen != _gen) return;
        if (!online) {
          online = true;
          notifyListeners();
        }
        try {
          _onMsg(jsonDecode(m as String));
        } catch (e, st) {
          quiet(e, st);
        }
      }, onDone: () => _lost(gen), onError: (_) => _lost(gen), cancelOnError: true);
      ws.ready.then((_) {
        if (gen != _gen) return;
        _fails = 0;
        online = true;
        notifyListeners();
      }, onError: (_) => _lost(gen));
    } catch (_) {
      _lost(gen);
    }
    sync();
  }

  // --- app back in front while offline: don't wait for the backoff
  void resume() {
    if (paired && !online) connect();
    seen();
  }

  // --- open session finished while on screen: not green in the list anymore
  void seen() {
    final s = sessions.where((x) => x['id'] == current).firstOrNull;
    if (s != null && s['unseen'] == true && windowFocused()) {
      s['unseen'] = false;
      _ping(s['id'], true);
    }
  }

  void _lost(int gen) {
    if (gen != _gen || !paired) return;
    // stream and ready both report the same loss, count it once
    _gen++;
    online = false;
    notifyListeners();
    _retry?.cancel();
    // 3s, 6s, 12s ... up to 30s, so a phone without vpn doesn't hammer central
    _retry = Timer(Duration(seconds: min(30, 3 << min(_fails++, 4))), connect);
  }

  Future<void> sync() async {
    try {
      status = await req('GET', '/api/status');
      role = status?['role'] ?? role;
      await _p.setString('role', role);
      pushUpdateToken();
      _heartbeat();
      flush();
      await refreshSessions();
      if (current != null) await loadEvents(current!);
      fetchUsage();
      if (!guest) {
        fetchMorning();
        fetchPages();
        fetchApprovals();
      }
    } catch (e, st) {
      quiet(e, st);
    }
  }

  // --- approvals: another app (e.g. a notes app) asks whether a device may sign in, any paired device answers
  List<J> approvals = [];
  Future<void> fetchApprovals() async {
    try {
      approvals = jlist(await req('GET', '/api/approvals'));
      notifyListeners();
    } catch (e, st) {
      quiet(e, st);
    }
  }

  // --- banner goes at once, comes back if central didn't get the answer
  Future<void> answerApproval(String id, bool allow) async {
    final a = approvals.where((a) => a['id'] == id).firstOrNull;
    approvals.removeWhere((a) => a['id'] == id);
    notifyListeners();
    try {
      await req('POST', '/api/approvals/${seg(id)}', {'allow': allow});
    } on ApiError catch (e) {
      // 404 = already answered somewhere else or expired
      if (e.code == 404) return;
      if (a != null && !approvals.any((x) => x['id'] == id)) approvals = [...approvals, a];
      notifyListeners();
      rethrow;
    }
  }

  // --- pages: own web apps registered on central, one menu entry each
  List<J> webPages = [];
  Future<void> fetchPages() async {
    try {
      webPages = jlist(await req('GET', '/api/pages'));
      notifyListeners();
    } catch (e, st) {
      quiet(e, st);
    }
  }

  // --- morning card: sessions with something from the last quiet window (empty = no menu entry)
  List<J> morning = [];
  Future<void> fetchMorning() async {
    try {
      morning = jlist(jmap(await req('GET', '/api/morning'))['sessions']);
      notifyListeners();
    } catch (e, st) {
      quiet(e, st);
    }
  }

  void _onMsg(J m) {
    final sid = m['sid'] as String?;
    switch (m['k']) {
      case 'ev':
        final ev = jmap(m['ev']);
        _apply(sid!, ev);
        final r = reportTexts[sid];
        if (ev['t'] == 'text' && r != null && r['ts'] == ev['ts']) reportTexts[sid] = {...r, 'text': ev['text']};
      case 'delta':
        // streamed text only shows in the open session: it listens to streamed, the rest of the app is not rebuilt per token
        deltas[sid!] = (deltas[sid] ?? '') + (m['text'] ?? '');
        streamed.value++;
        return;
      case 'meta':
        final s = jmap(m['s']);
        final i = sessions.indexWhere((x) => x['id'] == s['id']);
        if (i < 0) {
          sessions.insert(0, s);
          current ??= s['id'];
        } else {
          sessions[i] = s;
        }
        if (s['id'] == current) seen();
      case 'touch':
        owner[sid!] = '${m['dev']}';
        return;
      case 'alert':
        final aid = sid ?? '', page = '${m['open'] ?? ''}';
        final target = page.isNotEmpty ? page : aid;
        showAlert('${m['title']}', '${m['text']}', '$target/${m['what']}', () => page.isEmpty && current == aid, () => tapped(target));
        return;
      case 'gone':
        sessions.removeWhere((x) => x['id'] == sid);
        _forget({for (final x in sessions) '${x['id']}'});
        if (current == sid) current = sessions.firstOrNull?['id'];
      case 'approval':
        final a = jmap(m['a']);
        approvals = [...approvals.where((x) => x['id'] != a['id']), a];
      case 'approval_done':
        approvals = approvals.where((x) => x['id'] != m['id']).toList();
      case 'resync':
        sync();
        return;
      case 'morning':
        fetchMorning();
        return;
    }
    notifyListeners();
  }

  void _apply(String sid, J ev) {
    final l = events[sid];
    if (l == null) return;
    final n = ev['n'] as int, next = (evBase[sid] ?? 0) + l.length;
    if (n == next) {
      l.add(ev);
      if (const ['text', 'tool', 'done', 'error'].contains(ev['t'])) deltas.remove(sid);
    } else if (n < next && n >= (evBase[sid] ?? 0)) {
      // same n again = edited afterwards (ticked report line)
      l[n - (evBase[sid] ?? 0)] = ev;
    } else if (n > next) {
      loadEvents(sid).catchError(quiet);
    }
  }

  // --- per-session caches only for sessions that still exist
  void _forget(Set<String> keep) {
    for (final m in <Map<String, Object>>[events, evBase, deltas, cmds, owner, reportTexts]) {
      m.removeWhere((k, _) => !keep.contains(k));
    }
  }

  Future<void> refreshSessions() async {
    sessions = jlist(await req('GET', '/api/sessions'));
    _forget({for (final x in sessions) '${x['id']}'});
    if (current == null || !sessions.any((s) => s['id'] == current)) current = sessions.firstOrNull?['id'];
    notifyListeners();
  }

  // --- one load per session at a time, a call while one runs loads again right after
  final Set<String> _evLoading = {}, _evAgain = {};
  Future<void> loadEvents(String sid) async {
    if (!_evLoading.add(sid)) {
      _evAgain.add(sid);
      return;
    }
    try {
      do {
        _evAgain.remove(sid);
        await _loadEvents(sid);
      } while (_evAgain.contains(sid));
    } finally {
      _evLoading.remove(sid);
      _evAgain.remove(sid);
    }
  }

  Future<void> _loadEvents(String sid) async {
    final have = events[sid];
    final base = evBase[sid] ?? 0;
    final q = have == null || have.isEmpty ? 'limit=400' : 'after=${base + have.length - 1}';
    final r = await req('GET', '/api/sessions/${seg(sid)}/events?$q');
    final evs = jlist(r['events']);
    final from = r['from'] as int;
    // first load, or away for long and the server no longer has what follows on: start over from what it has
    if (have == null || have.isEmpty || from > base + have.length) {
      events[sid] = evs;
      evBase[sid] = evs.isEmpty ? from : evs.first['n'] as int;
    } else {
      for (final e in evs) {
        if (e['n'] == base + have.length) have.add(e);
      }
    }
    deltas.remove(sid);
    notifyListeners();
  }

  // counts explicit opens, the wide layout closes its page on a change
  int opens = 0;
  Future<void> open(String sid) async {
    opens++;
    current = sid;
    _p.setString('current', sid);
    final s = sessions.where((x) => x['id'] == sid).firstOrNull;
    s?['unseen'] = false;
    // opened from a push or the url: its report is read too
    if (s != null) markReports([s]);
    notifyListeners();
    active(now: true);
    try {
      await loadEvents(sid);
    } catch (e, st) {
      quiet(e, st);
    }
  }

  // --- actions
  // --- actions take the session explicitly, it may change while one is awaited
  Future<void> send(String sid, String text, {List<J> images = const [], List<J> files = const []}) async {
    active(now: true);
    if (online && !outbox.any((m) => m['sid'] == sid)) {
      try {
        await req('POST', '/api/sessions/${seg(sid)}/message', {'text': text, if (images.isNotEmpty) 'images': images, if (files.isNotEmpty) 'files': files});
        return;
      } on ApiError catch (e) {
        if (e.code != 0) rethrow;
      }
    }
    outbox.add({'sid': sid, 'text': text, 'ts': DateTime.now().millisecondsSinceEpoch, if (images.isNotEmpty) 'images': images, if (files.isNotEmpty) 'files': files});
    _saveOutbox();
    flush();
  }

  // images stay in memory, on disk only while small (browser storage has ~5 mb)
  void _saveOutbox() {
    var left = 2000000;
    final disk = [
      for (final m in outbox)
        if (m['images'] == null && m['files'] == null) m else () {
          final n = jsonEncode(m['images']).length + jsonEncode(m['files']).length;
          if (n > left) return {...m, 'lost': true}..remove('images')..remove('files');
          left -= n;
          return m;
        }(),
    ];
    _p.setString('outbox', jsonEncode(disk));
    notifyListeners();
  }

  void dropOutbox(J m) {
    outbox.remove(m);
    _saveOutbox();
  }

  // --- oldest first, stops at the first one that still can't get through.
  // only a 4xx (session gone, bad message) drops it, 5xx = claude didn't start, try again later
  // a call while one runs waits for it and goes again (central may be back by then)
  Future<void> flush() {
    if (_flushRun != null) {
      _flushAgain = true;
      return _flushRun!;
    }
    if (outbox.isEmpty) return Future.value();
    return _flushRun = () async {
      try {
        do {
          _flushAgain = false;
          await _flushOnce();
        } while (_flushAgain && outbox.isNotEmpty);
      } finally {
        _flushRun = null;
      }
    }();
  }

  Future<void> _flushOnce() async {
    while (outbox.isNotEmpty) {
      final m = outbox.first;
      try {
        await req('POST', '/api/sessions/${seg(m['sid'])}/message', {'text': m['text'], if (m['images'] != null) 'images': m['images'], if (m['files'] != null) 'files': m['files']});
      } on ApiError catch (e) {
        if (e.code == 0 || e.code >= 500 || e.code == 401) break;
      }
      outbox.remove(m);
      _saveOutbox();
    }
  }

  Future<void> loadCmds(String sid) async {
    if (!_cmdLoading.add(sid)) return;
    try {
      cmds[sid] = jlist(await req('GET', '/api/sessions/${seg(sid)}/commands'));
      notifyListeners();
    } catch (e, st) {
      quiet(e, st);
    } finally {
      _cmdLoading.remove(sid);
    }
  }

  Future<void> sendNow(String sid, int? q) {
    active(now: true);
    return req('POST', '/api/sessions/${seg(sid)}/send_now', {'q': q});
  }

  Future<void> answerAsync(String sid, String aid, J? answers) {
    active(now: true);
    return req('POST', '/api/sessions/${seg(sid)}/asks/${seg(aid)}', {'answers': answers});
  }

  // --- queued message back into the prompt, null = claude took it already
  Future<String?> unqueue(String sid, int n) async {
    try {
      final r = await req('POST', '/api/sessions/${seg(sid)}/unqueue', {'q': n});
      return r['text'] as String?;
    } on ApiError catch (e) {
      if (e.code == 409) return null;
      rethrow;
    }
  }

  // --- queued message waits for the 5h reset, central sends it then
  Future<void> hold(String sid, int n) => req('POST', '/api/sessions/${seg(sid)}/hold', {'q': n});

  // --- held message back into the prompt, null = central sent it already
  Future<String?> unhold(String sid, int i) async {
    try {
      final r = await req('POST', '/api/sessions/${seg(sid)}/unhold', {'i': i});
      return r['text'] as String?;
    } on ApiError catch (e) {
      if (e.code == 409) return null;
      rethrow;
    }
  }

  Future<void> interrupt(String sid) => req('POST', '/api/sessions/${seg(sid)}/interrupt');
  Future<J> diff(String sid, int turn, {int? to}) async => jmap(await req('GET', '/api/sessions/${seg(sid)}/diff?turn=$turn${to == null ? '' : '&to=$to'}'));
  Future<J> file(String sid, String path) async => jmap(await req('GET', '/api/sessions/${seg(sid)}/file?path=${Uri.encodeQueryComponent(path)}'));
  Future<Uint8List> fileBytes(String sid, String path) => _send('GET', '/api/sessions/${seg(sid)}/file/raw?path=${Uri.encodeQueryComponent(path)}', null, const Duration(minutes: 2));

  // --- presence: input touches the open session, a pc tab also pings every minute while open.
  // --- central sends notifications to an active pc, else to the phone that had the session last
  String me = '';
  // phone, laptop or pc, the network map draws it
  String form = '';
  final Map<String, String> owner = {};
  // notification tap, set by main (session id or a page route)
  void Function(String target) tapped = (_) {};
  DateTime _seen = DateTime(0);
  Timer? _beat;
  void active({bool now = false}) {
    if (!paired) return;
    final sid = current ?? '';
    final mine = sid.isEmpty || me.isEmpty || owner[sid] == me;
    if (!now && mine && DateTime.now().difference(_seen).inSeconds < 30) return;
    _seen = DateTime.now();
    if (sid.isNotEmpty && me.isNotEmpty) owner[sid] = me;
    _ping(sid, true);
  }

  // --- a laptop stays one: on the cable at 100 % it looks like a desktop, so a pc asks again on every ping
  void _form() {
    if (form == 'laptop' || form == 'phone') return;
    net.deviceForm().then((f) {
      if (f == form) return;
      form = f;
      _p.setString('form', f);
    }).catchError(quiet);
  }

  void _ping(String sid, bool act) {
    _form();
    req('POST', '/api/presence', {'sid': sid, 'kind': deviceKind, 'act': act, if (form.isNotEmpty) 'form': form}).then((r) {
      if (r is Map && r['me'] is String) me = r['me'];
    }).catchError(quiet);
  }

  void _heartbeat() {
    if (deviceKind != 'pc' || _beat != null) return;
    _ping('', false);
    _beat = Timer.periodic(const Duration(seconds: 60), (_) => _ping('', false));
  }

  Future<void> answer(String sid, String rid, bool allow, {bool always = false, J? answers, String? message}) {
    active(now: true);
    return req('POST', '/api/sessions/${seg(sid)}/answer', {'rid': rid, 'allow': allow, 'always': always, 'answers': answers, 'message': message});
  }

  Future<void> patch(String sid, J body) => req('PATCH', '/api/sessions/${seg(sid)}', body);

  Future<void> remove(String sid) => req('DELETE', '/api/sessions/${seg(sid)}');

  Future<void> create({String name = '', String cwd = '', String model = '', String mode = 'default', String prompt = ''}) async {
    final s = await req('POST', '/api/sessions', {'name': name, 'cwd': cwd, 'model': model, 'mode': mode, if (prompt.isNotEmpty) 'prompt': prompt});
    events[s['id']] = [];
    evBase[s['id']] = 0;
    await refreshSessions();
    await open(s['id']);
  }

  // --- central starts the session itself (app review, new app), then it opens like a new one
  Future<void> startJob(String path) async {
    final s = await req('POST', path);
    events[s['id']] = [];
    evBase[s['id']] = 0;
    await refreshSessions();
    await open(s['id']);
  }

  Future<void> fetchUsage() async {
    try {
      final u = jmap(await req('GET', '/api/usage'));
      if (u['limits'] != null) usageAt = DateTime.now();
      // --- error without numbers: keep the last good ones, error on top
      usage = u['limits'] == null && usage?['limits'] != null ? {...usage!, 'error': u['error']} : u;
      notifyListeners();
    } catch (e, st) {
      quiet(e, st);
    }
  }
}
