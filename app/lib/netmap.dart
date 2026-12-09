import 'dart:async';
import 'dart:math';
import 'dart:ui' as ui;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';

import 'app.dart';
import 'app_page.dart';
import 'fmt.dart';
import 'hosts.dart';
import 'routes.dart';
import 'store.dart';
import 'theme.dart';
import 'ui.dart';

// --- network map: force graph of everything central sees, state from its last probe round
class NetMapPage extends StatefulWidget {
  const NetMapPage({super.key});
  @override
  State<NetMapPage> createState() => _NetMapPageState();
}

class _Node {
  final String id;
  J d;
  Offset p, v = Offset.zero;
  // its slot in the seed layout, the sim pulls it back there
  Offset home;
  bool pinned = false;
  // settled: the sim leaves it where it is, a drag wakes everything up again
  bool fixed = false;
  DateTime? shakeAt;
  _Node(this.id, this.d, this.p) : home = p;
  String get kind => '${d['kind']}';
  String get state => '${d['state']}';
  String get label => '${d['label']}';
  String get zone => '${d['zone']}';
  // down only because something above it is down
  bool get via => state == 'down' && d['via'] != null;
  String get viaLabel => '${(d['via'] as Map?)?['label'] ?? ''}';
  double get r => switch (kind) {
        'internet' => 15,
        'hypervisor' => 14,
        'router' || 'central' || 'switch' => 13,
        'server' || 'proxy' || 'site' => 10.5,
        'vm' || 'dns' => 9.5,
        'device' => 10,
        _ => 4.5,
      };
}

class _Edge {
  final _Node a, b;
  final String kind, state;
  _Edge(this.a, this.b, this.kind, this.state);
  // the spring rests at the seed length, so the sim keeps the seed instead of pulling it together
  double get rest => max(base * .6, (a.home - b.home).distance);
  double get base => switch (kind) { 'vm' => 96, 'runs' => 50, 'client' => 84, 'uplink' => 150, 'lan' => a.kind == 'switch' && b.kind == 'router' ? 105 : 138, _ => 112 };
  // red only where the cause is, lines into things that are down "via" it stay grey
  bool get cause => state == 'down' && !a.via && !b.via;
  bool get flows => state == 'up' && const {'proxy', 'public', 'uplink', 'client'}.contains(kind);
}

bool _hub(_Node n) => const {'internet', 'router', 'hypervisor', 'central', 'site', 'switch'}.contains(n.kind);
bool _loud(_Node n) => n.state == 'down' && !n.via || n.state == 'warn';

const _zoneLabel = {'internet': 'internet', '10.10': '10.10.0.0/16', '10.11': '10.11.0.0/16', 'devices': 'devices', 'vpn': 'vpn'};

class _NetMapPageState extends State<NetMapPage> with SingleTickerProviderStateMixin {
  final nodes = <String, _Node>{};
  var edges = <_Edge>[];
  J? data;
  String err = '';
  Timer? t;
  late final Ticker ticker;
  Duration last = Duration.zero;
  double alpha = 0, clock = 0;
  // view: screen = world * scale + off
  double scale = 1;
  Offset off = Offset.zero;
  Size size = Size.zero;
  bool fitted = false;
  // the user moved the view, a resize no longer refits
  bool touched = false;
  String? sel;
  // request round trip from this device, the you -> central edge
  int? rtt;
  List<J> events = [];
  // gesture state
  _Node? drag;
  double s0 = 1;
  Offset w0 = Offset.zero;
  bool checking = false;
  String? lastTap;
  // the painter listens to this: sim steps and flow dots repaint without rebuilding the page
  final frame = ValueNotifier<int>(0);
  double flowAcc = 0;
  bool loading = false;
  // finger down point + count, so a grab hits where the finger landed (not after the slop)
  Offset downAt = Offset.zero;
  int fingers = 0;
  bool pinched = false;
  Offset grab = Offset.zero;
  DateTime lastTapAt = DateTime(0);
  List<J> incidents = [];
  DateTime incAt = DateTime(0);
  // tapped incident in the footer, by its start (the list reloads every minute)
  int? inc;
  // incident log open (history button), lives where the node panel goes
  bool logOpen = false;
  String lay = '';
  // camera glide: from -> to over 280 ms
  Offset camFrom = Offset.zero, camTo = Offset.zero;
  double camS0 = 1, camS1 = 1;
  Duration? camStart;
  Duration now = Duration.zero;
  bool dirtyPos = false;
  // the seed was laid out for this screen shape
  bool? seededTall;
  // after a reseed everything glides from where it was to its new slot, 450 ms
  Map<_Node, Offset> morph = {};
  Duration? morphStart;

  @override
  void initState() {
    super.initState();
    ticker = createTicker(_tick)..start();
    // --- old builds saved tangled positions, every open now starts from the seed layout
    if (store.mapPos.isNotEmpty) store.saveMapPos('');
    load();
    t = Timer.periodic(const Duration(seconds: 10), (_) => load());
  }

  // --- the ticker sleeps (muted, its time keeps running) while nothing moves, any change wakes it
  bool _slept = false;
  void _awake() {
    if (!ticker.muted) return;
    ticker.muted = false;
    _slept = true;
  }

  @override
  void setState(VoidCallback fn) {
    super.setState(fn);
    _awake();
  }

  @override
  void dispose() {
    t?.cancel();
    ticker.dispose();
    frame.dispose();
    super.dispose();
  }

  Future<void> load({bool check = false}) async {
    if (loading && !check) return;
    loading = true;
    final sw = Stopwatch()..start();
    try {
      if (check) setState(() => checking = true);
      final r = jmap(await store.req(check ? 'POST' : 'GET', check ? '/api/map/check' : '/api/map'));
      if (!check) rtt = sw.elapsedMilliseconds;
      if (check || DateTime.now().difference(incAt).inSeconds >= 60) _loadInc();
      if (mounted) {
        setState(() {
          err = '';
          _apply(r);
        });
      }
    } catch (e) {
      if (mounted) setState(() => err = '$e');
    } finally {
      loading = false;
      if (check && mounted) setState(() => checking = false);
    }
  }

  // --- keep positions of known nodes, new ones start in their seed slot
  void _apply(J r) {
    data = r;
    final ns = jlist(r['nodes']);
    final ids = {for (final n in ns) '${n['id']}'};
    final before = nodes.length;
    nodes.removeWhere((k, _) => !ids.contains(k));
    final fresh = <String>{};
    final es = jlist(r['edges']);
    for (final n in ns) {
      final id = '${n['id']}';
      final old = nodes[id];
      if (old != null) {
        old.d = n;
        continue;
      }
      fresh.add(id);
      nodes[id] = _Node(id, n, Offset.zero);
    }
    final shape = edges.map((e) => '${e.a.id}>${e.b.id}').join(',');
    edges = [
      for (final e in es)
        if (nodes['${e['a']}'] != null && nodes['${e['b']}'] != null) _Edge(nodes['${e['a']}']!, nodes['${e['b']}']!, '${e['kind']}', '${e['state']}')
    ];
    if (sel != null && !nodes.containsKey(sel)) sel = null;
    final first = fresh.length == nodes.length;
    // --- the wiring changed: new seed, new nodes start in their slot, the rest drifts over
    if (fresh.isNotEmpty || before != nodes.length || shape != edges.map((e) => '${e.a.id}>${e.b.id}').join(',')) {
      _seed(fresh);
      if (first) {
        // first load: settle offscreen, the graph never explodes in front of you
        alpha = 1;
        for (var i = 0; i < 300; i++) {
          _step();
        }
        alpha = 0.02;
      } else {
        _wake(0.1);
      }
    }
    if (fresh.isNotEmpty && !fitted && size != Size.zero) _fit();
  }

  void _wake(double a) {
    for (final n in nodes.values) {
      n.fixed = false;
    }
    alpha = max(alpha, a);
    _awake();
  }

  Future<void> _loadInc() async {
    incAt = DateTime.now();
    try {
      final r = jlist(await store.req('GET', '/api/map/incidents?days=7'));
      if (mounted) setState(() => incidents = r);
    } catch (_) {}
  }

  // --- seed layout: a tree over the wiring, the router in the middle, internet on top,
  // every node fans its children out away from its own parent, so tree lines never cross
  void _seed(Set<String> fresh) {
    if (nodes.isEmpty) return;
    const wire = {'uplink', 'lan', 'vm', 'runs', 'client'};
    final adj = <String, List<_Edge>>{};
    for (final e in edges) {
      (adj[e.a.id] ??= []).add(e);
      (adj[e.b.id] ??= []).add(e);
    }
    final kids = <String, List<_Node>>{};
    final up = <String, _Node?>{};
    final roots = <_Node>[];
    void grow(_Node from) {
      final q = [from];
      for (var i = 0; i < q.length; i++) {
        for (final e in adj[q[i].id] ?? const <_Edge>[]) {
          final o = e.a == q[i] ? e.b : e.a;
          if (!wire.contains(e.kind) || up.containsKey(o.id)) continue;
          up[o.id] = q[i];
          (kids[q[i].id] ??= []).add(o);
          q.add(o);
        }
      }
    }

    int rank(_Node n) => switch (n.kind) { 'router' => 0, 'central' => 1, 'internet' => 2, _ => 3 };
    final all = nodes.values.toList()..sort((a, b) => a.id.compareTo(b.id));
    while (up.length < all.length) {
      // --- leftovers hang off the tree over any other line (sites off the internet), else a new root
      final open = [
        for (final e in edges)
          if (up.containsKey(e.a.id) != up.containsKey(e.b.id)) e
      ]..sort((x, y) => (x.kind == 'public' ? 0 : 1) - (y.kind == 'public' ? 0 : 1));
      if (open.isNotEmpty) {
        final e = open.first;
        final (p, o) = up.containsKey(e.a.id) ? (e.a, e.b) : (e.b, e.a);
        up[o.id] = p;
        (kids[p.id] ??= []).add(o);
        grow(o);
        continue;
      }
      final rest = all.where((n) => !up.containsKey(n.id)).toList()
        ..sort((a, b) {
          final r = rank(a) - rank(b);
          return r != 0 ? r : (adj[b.id]?.length ?? 0) - (adj[a.id]?.length ?? 0);
        });
      up[rest.first.id] = null;
      roots.add(rest.first);
      grow(rest.first);
    }
    // --- room a subtree needs, big fans get a wider slice
    final w = <String, double>{};
    double weight(_Node n) => w[n.id] ??= max(1.0, (kids[n.id] ?? const <_Node>[]).fold(0.0, (s, k) => s + weight(k)) * .8);
    final sub = <String, Set<String>>{};
    Set<String> below(_Node n) => sub[n.id] ??= {n.id, for (final k in kids[n.id] ?? const <_Node>[]) ...below(k)};
    _Edge? line(_Node a, _Node b) => adj[a.id]?.firstWhere((e) => e.a == b || e.b == b);
    final pos = <String, Offset>{};

    void place(_Node n, double dir, bool root) {
      final ks = kids[n.id] ?? const <_Node>[];
      if (ks.isEmpty) return;
      final k = ks.length;
      final arc = root ? 2 * pi : min(1.6 * pi, 0.75 * k);
      final total = ks.fold(0.0, (s, c) => s + pow(weight(c), .7));
      // many children: two rings, so the labels of neighbours don't sit on each other
      final ring = k > 6 ? max(ks.map((c) => line(n, c)?.base ?? 100.0).reduce(max), k * 40 / arc) : 0.0;
      var at = dir - (root ? 0 : arc / 2);
      for (var i = 0; i < k; i++) {
        final c = ks[i];
        final share = arc * pow(weight(c), .7).toDouble() / total;
        final a = at + share / 2;
        at += share;
        final e = line(n, c);
        // --- a leaf keeps room for its label, a hub sits further out so its own fan clears the parent
        final nk = kids[c.id]?.length ?? 0;
        final own = max(e?.base ?? 100.0, nk == 0 ? 66.0 : min(220.0, 100 + 6.0 * nk));
        final l = ring > 0 ? ring + (i.isOdd ? 52 : 0) + (weight(c) > 1 ? 40 : 0) : max(own, k * 85 / arc);
        pos[c.id] = pos[n.id]! + Offset(cos(a), sin(a)) * l;
        place(c, a, false);
      }
    }

    void layout() {
      var x = 0.0;
      for (final r in roots) {
        pos[r.id] = Offset.zero;
        // --- root: turn it so the internet (or the biggest branch) ends up on top
        final ks = kids[r.id] ?? const <_Node>[];
        var start = -pi / 2;
        if (ks.isNotEmpty) {
          final total = ks.fold(0.0, (s, c) => s + pow(weight(c), .7));
          var at = 0.0;
          final top = ks.firstWhere((c) => c.kind == 'internet', orElse: () => ks.first);
          for (final c in ks) {
            final share = 2 * pi * pow(weight(c), .7).toDouble() / total;
            if (c == top) start = -pi / 2 - (at + share / 2);
            at += share;
          }
        }
        place(r, start, true);
        // --- components side by side
        final mine = below(r);
        var box = Rect.fromCircle(center: Offset.zero, radius: 1);
        for (final id in mine) {
          box = box.expandToInclude(Rect.fromCircle(center: pos[id]!, radius: 60));
        }
        final shift = Offset(x - box.left, 0);
        for (final id in mine) {
          pos[id] = pos[id]! + shift;
        }
        x += box.width + 80;
      }
    }

    // --- order children by where their other lines go (proxy, public), fewer crossings
    void order(_Node n, double dir, bool root) {
      final ks = kids[n.id];
      if (ks == null) return;
      final key = <String, double>{};
      for (final c in ks) {
        final mine = below(c);
        var t = Offset.zero;
        var m = 0;
        for (final id in mine) {
          for (final e in adj[id] ?? const <_Edge>[]) {
            final o = e.a.id == id ? e.b : e.a;
            if (mine.contains(o.id) || o == n || up[id] == o || up[o.id]?.id == id) continue;
            t += pos[o.id]!;
            m++;
          }
        }
        final to = m > 0 ? t / m.toDouble() : pos[c.id]!;
        final d = to - pos[n.id]!;
        // root: around the circle, else sideways from where the branch points (targets behind it count too)
        key[c.id] = root ? atan2(d.dy, d.dx) : d.dx * -sin(dir) + d.dy * cos(dir);
      }
      // --- same subnet stays together, so the zone areas don't overlap
      final zk = <String, double>{};
      for (final z in {for (final c in ks) c.zone}) {
        final m = [for (final c in ks) if (c.zone == z) key[c.id]!];
        zk[z] = m.reduce((a, b) => a + b) / m.length;
      }
      ks.sort((a, b) => a.zone != b.zone ? zk[a.zone]!.compareTo(zk[b.zone]!) : key[a.id]!.compareTo(key[b.id]!));
      // positions below depend on this order, lay out again before going deeper
      layout();
      for (final c in ks) {
        final d = pos[c.id]! - pos[n.id]!;
        order(c, atan2(d.dy, d.dx), false);
      }
    }

    // --- start order: kinds grouped, then twice: lay out, sort by where the lines go.
    // a reload keeps the order on screen, new ones go where their lines point, so nothing jumps
    final keep = fresh.length < nodes.length;
    for (final ks in kids.values) {
      ks.sort((a, b) => a.kind == b.kind ? a.id.compareTo(b.id) : a.kind.compareTo(b.kind));
    }
    layout();
    if (keep) {
      for (final e in kids.entries) {
        final n = nodes[e.key]!;
        final par = up[n.id];
        final d0 = par == null ? const Offset(0, -1) : n.p - par.p;
        final dir = atan2(d0.dy, d0.dx);
        double side(_Node c) {
          final d = (fresh.contains(c.id) ? pos[c.id]! - pos[n.id]! : c.p - n.p);
          return par == null ? atan2(d.dy, d.dx) : d.dx * -sin(dir) + d.dy * cos(dir);
        }

        final k = {for (final c in e.value) c.id: side(c)};
        e.value.sort((a, b) => k[a.id]!.compareTo(k[b.id]!));
      }
      layout();
    } else {
      for (var i = 0; i < 2; i++) {
        for (final r in roots) {
          order(r, 0, true);
        }
        layout();
      }
    }
    // --- then swap neighbours while it gets better: crossings first, then length of the extra lines
    bool cut(Offset p1, Offset p2, Offset q1, Offset q2) {
      double cr(Offset o, Offset a, Offset b) => (a.dx - o.dx) * (b.dy - o.dy) - (a.dy - o.dy) * (b.dx - o.dx);
      return cr(p1, p2, q1) * cr(p1, p2, q2) < 0 && cr(q1, q2, p1) * cr(q1, q2, p2) < 0;
    }

    double cost() {
      var c = 0.0;
      for (var i = 0; i < edges.length; i++) {
        final a = edges[i];
        if (up[a.a.id] != a.b && up[a.b.id] != a.a) c += (pos[a.a.id]! - pos[a.b.id]!).distance;
        for (var j = i + 1; j < edges.length; j++) {
          final b = edges[j];
          if (a.a == b.a || a.a == b.b || a.b == b.a || a.b == b.b) continue;
          if (cut(pos[a.a.id]!, pos[a.b.id]!, pos[b.a.id]!, pos[b.b.id]!)) c += 1000;
        }
      }
      return c;
    }

    // a subnet split by a sibling from another one would make the zone areas overlap
    bool whole(List<_Node> ks) {
      final seen = <String>{};
      for (var i = 0; i < ks.length; i++) {
        if (i > 0 && ks[i].zone == ks[i - 1].zone) continue;
        if (!seen.add(ks[i].zone)) return false;
      }
      return true;
    }

    var best = cost();
    for (var pass = 0; pass < 6; pass++) {
      var better = false;
      for (final ks in kids.values) {
        for (var i = 0; i + 1 < ks.length; i++) {
          final t = ks[i];
          ks[i] = ks[i + 1];
          ks[i + 1] = t;
          if (whole(ks)) layout();
          final c = whole(ks) ? cost() : double.infinity;
          if (c < best - .5) {
            best = c;
            better = true;
          } else {
            ks[i + 1] = ks[i];
            ks[i] = t;
          }
        }
      }
      layout();
      if (!better) break;
    }
    // --- phones are tall, wide screens wide: stretch the seed a bit towards the screen
    seededTall = _tall;
    final st = _tall ? const Offset(.9, 1.15) : const Offset(1.2, .9);
    // --- the rest glides over to its new slot instead of drifting (drifting got stuck half way)
    morph = {};
    for (final n in nodes.values) {
      final p = pos[n.id]!;
      n.home = Offset(p.dx * st.dx, p.dy * st.dy);
      n.v = Offset.zero;
      if (fresh.contains(n.id)) {
        // new ones grow out of their parent
        final par = up[n.id];
        morph[n] = par != null && !fresh.contains(par.id) ? par.p : n.home;
        n.p = morph[n]!;
      } else {
        morph[n] = n.p;
      }
    }
    morphStart = keep ? now : null;
    if (!keep) {
      for (final n in nodes.values) {
        n.p = n.home;
      }
    }
  }

  // --- one simulation step
  void _step() {
    final list = nodes.values.toList();
    final f = List<Offset>.filled(list.length, Offset.zero);
    final idx = {for (var i = 0; i < list.length; i++) list[i].id: i};
    for (var i = 0; i < list.length; i++) {
      for (var j = i + 1; j < list.length; j++) {
        var d = list[j].p - list[i].p;
        var d2 = d.distanceSquared;
        if (d2 < 0.01) {
          d = Offset(1 + i.toDouble(), 1);
          d2 = d.distanceSquared;
        }
        if (d2 > 250000) continue;
        // short range push on top: labels under the nodes need room too
        final dd = sqrt(d2);
        final k = 4400 / d2 + (dd < 66 ? (66 - dd) * .35 : 0);
        final dir = d / dd;
        f[i] -= dir * k;
        f[j] += dir * k;
      }
    }
    // --- label boxes push each other and other nodes apart, mostly sideways
    void sep(int i, int j, Rect a, Rect b) {
      if (!a.overlaps(b)) return;
      final ox = min(a.right, b.right) - max(a.left, b.left);
      final oy = min(a.bottom, b.bottom) - max(a.top, b.top);
      final push = ox < oy * 3 ? Offset(a.center.dx <= b.center.dx ? -ox : ox, 0) : Offset(0, a.center.dy <= b.center.dy ? -oy : oy);
      f[i] += push * .2;
      f[j] -= push * .2;
    }

    for (var i = 0; i < list.length; i++) {
      if (list[i].kind == 'app') continue;
      final a = _labelBox(list[i]);
      for (var j = 0; j < list.length; j++) {
        if (j == i) continue;
        final o = list[j];
        if (o.kind != 'app' && j > i) sep(i, j, a, _labelBox(o));
        sep(i, j, a, Rect.fromCircle(center: o.p, radius: o.r + 2));
      }
    }
    // --- hosts and their labels keep a small gap to lines that aren't theirs, app dots may cross lines freely
    for (var i = 0; i < list.length; i++) {
      final n = list[i];
      if (n.kind == 'app') continue;
      final lb = _labelBox(n);
      final probes = [(n.p, n.r + 8), for (final x in [lb.left + 4, lb.center.dx, lb.right - 4]) (Offset(x, lb.center.dy), lb.height / 2 + 2)];
      for (final e in edges) {
        if (e.a == n || e.b == n) continue;
        final ab = e.b.p - e.a.p;
        final l2 = ab.distanceSquared;
        if (l2 < 1) continue;
        for (final (pt, gap) in probes) {
          final t = (((pt - e.a.p).dx * ab.dx + (pt - e.a.p).dy * ab.dy) / l2).clamp(0.0, 1.0);
          final d = pt - (e.a.p + ab * t);
          final dl = d.distance;
          if (dl >= gap) continue;
          final dir = dl < .01 ? Offset(-ab.dy, ab.dx) / sqrt(l2) : d / dl;
          f[i] += dir * (gap - dl) * .3;
        }
      }
    }
    for (final e in edges) {
      final d = e.b.p - e.a.p;
      final l = max(d.distance, 0.1);
      final k = (l - e.rest) * 0.07;
      final dir = d / l;
      f[idx[e.a.id]!] += dir * k;
      f[idx[e.b.id]!] -= dir * k;
    }
    for (var i = 0; i < list.length; i++) {
      final n = list[i];
      if (n.pinned || n.fixed) {
        n.v = Offset.zero;
        continue;
      }
      f[i] += (n.home - n.p) * 0.02;
      n.v = (n.v + f[i] * alpha) * 0.58;
      final sp = n.v.distance;
      if (sp > 40) n.v = n.v / sp * 40;
      n.p += n.v;
    }
    alpha *= 0.985;
  }

  // --- where the label sits (world units, mono ~0.6 em per char), grown like the painter grows it
  Rect _labelBox(_Node n) {
    final g = ((_hub(n) || _loud(n) ? 9 : 7.5) / scale / 10.5).clamp(1.0, 1.7);
    final w = (min(n.label.length, 22) * 6.4 + 10) * g;
    return Rect.fromLTWH(n.p.dx - w / 2, n.p.dy + n.r + 3, w, 16 * g);
  }

  void _tick(Duration now) {
    // --- first tick after a sleep: what was started meanwhile starts now, no jump
    if (_slept) {
      _slept = false;
      if (camStart == this.now) camStart = now;
      if (morphStart == this.now) morphStart = now;
      last = now;
    }
    final dt = (now - last).inMicroseconds / 1e6;
    last = now;
    this.now = now;
    if (!mounted) return;
    var dirty = false;
    if (morphStart != null) {
      final k = ((now - morphStart!).inMicroseconds / 450000).clamp(0.0, 1.0);
      final e = 1 - pow(1 - k, 3).toDouble();
      for (final m in morph.entries) {
        if (m.key != drag) m.key.p = Offset.lerp(m.value, m.key.home, e)!;
      }
      if (k >= 1) {
        morphStart = null;
        alpha = max(alpha, 0.05);
      }
      dirty = true;
      dirtyPos = true;
    } else if (alpha > 0.004 || drag != null) {
      _step();
      dirty = true;
      dirtyPos = true;
    } else if (dirtyPos) {
      // --- settled: freeze it, a reload only moves what is new
      dirtyPos = false;
      for (final n in nodes.values) {
        n.fixed = true;
      }
      if (!touched && sel == null && inc == null) _fit();
    }
    // --- camera glide, easeOutCubic
    if (camStart != null) {
      final k = ((now - camStart!).inMicroseconds / 280000).clamp(0.0, 1.0);
      final e = 1 - pow(1 - k, 3).toDouble();
      scale = camS0 + (camS1 - camS0) * e;
      off = Offset.lerp(camFrom, camTo, e)!;
      if (k >= 1) camStart = null;
      dirty = true;
    }
    // --- flow dots at ~30 fps are enough
    if (edges.any((e) => e.flows) && scale > 0.45) {
      clock += dt.clamp(0, 0.1);
      flowAcc += dt;
      if (flowAcc >= 1 / 30) {
        flowAcc = 0;
        dirty = true;
      }
    }
    final shaking = nodes.values.any((n) => n.shakeAt != null);
    if (shaking) dirty = true;
    if (dirty) frame.value++;
    final flowing = edges.any((e) => e.flows) && scale > 0.45;
    if (morphStart == null && alpha <= 0.004 && drag == null && !dirtyPos && camStart == null && !flowing && !shaking) ticker.muted = true;
  }

  void _fit() {
    if (nodes.isEmpty || size == Size.zero) return;
    var r = Rect.fromCircle(center: nodes.values.first.p, radius: 1);
    for (final n in nodes.values) {
      // labels too, long ones at the edge got cut off
      r = r.expandToInclude(Rect.fromCircle(center: n.p, radius: n.r + 30)).expandToInclude(_labelBox(n).inflate(8));
    }
    final avail = Size(size.width - _panelW(), size.height - _panelH());
    final s = min(avail.width / r.width, avail.height / r.height).clamp(0.35, 1.6);
    final o = Offset(avail.width / 2, avail.height / 2) - r.center * s;
    // first fit jumps, later ones glide
    fitted ? _glide(s, o) : (scale = s, off = o);
    fitted = true;
  }

  void _glide(double s, Offset o) {
    camFrom = off;
    camS0 = scale;
    camTo = o;
    camS1 = s;
    camStart = now;
    _awake();
  }

  bool get _side => size.width >= 900;
  bool get _tall {
    final s = size != Size.zero ? size : MediaQuery.sizeOf(context);
    return s.height > s.width * 1.2;
  }
  bool get _panel => sel != null || logOpen;
  double _panelW() => _panel && _side ? 340 : 0;
  double _panelH() => _panel && !_side ? size.height * .42 : 0;

  List<J> get _closed => [for (final i in incidents) if (((i['to'] as num?) ?? 0) > 0) i];

  double get _rowH => _side ? 30 : 40;
  static const _dayH = 30.0;

  Offset _world(Offset s) => (s - off) / scale;

  _Node? _hit(Offset s) {
    final w = _world(s);
    _Node? best;
    var bd = double.infinity;
    for (final n in nodes.values) {
      final d = (n.p - w).distance;
      final reach = max(n.r + 4, 22 / scale);
      if (d < reach && d < bd) {
        best = n;
        bd = d;
      }
    }
    return best;
  }

  // --- middle of what the map shows: above the phone panel, left of the side panel
  Offset _mid() => Offset((size.width - _panelW()) / 2, (size.height - _panelH()) / 2);

  // --- glide so this world point sits in the middle, zoom stays
  void _center(Offset w) {
    if (size == Size.zero) return;
    _glide(scale, _mid() - w * scale);
  }

  void _select(String? id) {
    final had = sel != null;
    setState(() {
      sel = id;
      events = [];
    });
    if (id == null) {
      // --- panel closed: back to the whole map unless the user moved it
      if (had && !touched) _fit();
      return;
    }
    _center(nodes[id]!.p);
    store.req('GET', '/api/map/events?id=${Uri.encodeQueryComponent(id)}').then((r) {
      if (mounted && sel == id) setState(() => events = jlist(r));
    }).catchError((_) {});
  }

  // --- double tap: the app's page, a host with one app -> that app, more apps -> hosts page, no app -> red shake
  void _open(_Node n) {
    var app = n.d['app'] == null ? null : '${n.d['app']}';
    var many = false;
    if (app == null) {
      final apps = [
        for (final e in edges)
          if (e.a.id == n.id && e.b.kind == 'app') e.b else if (e.b.id == n.id && e.a.kind == 'app') e.a
      ];
      if (apps.length == 1) app = '${apps.first.d['app']}';
      many = apps.length > 1;
    }
    if (app != null) {
      Navigator.of(context).push(pageRoute(AppPage(app)));
    } else if (many && n.d['host'] != null) {
      Navigator.of(context).push(pageRoute(const HostsPage()));
    } else {
      HapticFeedback.lightImpact();
      n.shakeAt = DateTime.now();
      frame.value++;
      _awake();
    }
  }

  Set<String> _near(String id) => {
        id,
        for (final e in edges)
          if (e.a.id == id) e.b.id else if (e.b.id == id) e.a.id
      };

  @override
  Widget build(BuildContext context) {
    final c = col(context);
    final n = sel == null ? null : nodes[sel];
    final picked = inc == null ? null : incidents.where((i) => (i['from'] as num?)?.toInt() == inc).firstOrNull;
    final ids = {for (final x in picked?['ids'] as List? ?? const []) '$x'};
    final mark = ids.any(nodes.containsKey);
    return Scaffold(
      appBar: AppBar(titleSpacing: barSpacing(context), title: const Text('Network'), actions: [
        IconButton(
            tooltip: 'Incidents',
            icon: Icon(Icons.history, size: 20, color: logOpen ? c.text : null),
            onPressed: () => setState(() {
              logOpen = !logOpen;
              if (!logOpen) inc = null;
              sel = null;
            })),
        IconButton(
            tooltip: 'Fit',
            icon: const Icon(Icons.fit_screen_outlined, size: 20),
            onPressed: () => setState(() {
              touched = false;
              _fit();
            })),
        IconButton(
          tooltip: 'Check now',
          icon: checking ? SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 1.6, color: c.muted)) : const Icon(Icons.refresh, size: 20),
          onPressed: checking ? null : () => load(check: true),
        ),
      ]),
      body: LayoutBuilder(builder: (context, box) {
        final sz = Size(box.maxWidth, box.maxHeight);
        final l = '${_panelW()} ${_panelH()}';
        if (sz != size || l != lay) {
          size = sz;
          lay = l;
          // --- phone turned: lay it out again for the new shape
          if (seededTall != null && seededTall != _tall && nodes.isNotEmpty) {
            WidgetsBinding.instance.addPostFrameCallback((_) {
              if (!mounted) return;
              _seed({});
              _wake(0.1);
            });
          }
          if (!touched && sel == null && inc == null && nodes.isNotEmpty) {
            WidgetsBinding.instance.addPostFrameCallback((_) {
              if (mounted) setState(_fit);
            });
          }
        }
        final side = _side;
        final graph = Listener(
          onPointerDown: (e) {
            camStart = null;
            if (fingers == 0) {
              downAt = e.localPosition;
              pinched = false;
            }
            fingers++;
            pinched = pinched || fingers > 1;
          },
          onPointerUp: (_) => fingers = max(0, fingers - 1),
          onPointerCancel: (_) => fingers = max(0, fingers - 1),
          onPointerSignal: (e) {
            if (e is PointerScrollEvent) {
              touched = true;
              final k = pow(1.0015, -e.scrollDelta.dy).toDouble();
              final ns = (scale * k).clamp(0.3, 3.0);
              final w = _world(e.localPosition);
              setState(() {
                scale = ns;
                off = e.localPosition - w * scale;
              });
            }
          },
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            // no onDoubleTap: it holds every single tap back ~300 ms, the second tap is counted here instead
            onTapUp: (d) {
              final h = _hit(d.localPosition);
              final now = DateTime.now();
              final twice = h != null && h.id == lastTap && now.difference(lastTapAt).inMilliseconds < 350;
              lastTap = h?.id;
              lastTapAt = now;
              if (h == null && inc != null) setState(() => inc = null);
              if (twice) {
                _open(h);
              } else if (h?.id != sel) {
                _select(h?.id);
              } else if (h != null) {
                _center(h.p);
              }
            },
            onScaleStart: (d) {
              final h = d.pointerCount == 1 && !pinched ? _hit(downAt) : null;
              drag = h;
              if (h != null) {
                h.pinned = true;
                grab = h.p - _world(downAt);
                _wake(0.3);
              }
              s0 = scale;
              w0 = _world(d.localFocalPoint);
            },
            onScaleUpdate: (d) {
              setState(() {
                touched = true;
                if (drag != null) {
                  drag!.p = _world(d.localFocalPoint) + grab;
                  alpha = max(alpha, 0.2);
                } else {
                  scale = (s0 * d.scale).clamp(0.3, 3.0);
                  off = d.localFocalPoint - w0 * scale;
                }
              });
            },
            onScaleEnd: (_) {
              // --- it stays where it was dropped
              if (drag != null) drag!.home = drag!.p;
              drag?.pinned = false;
              drag = null;
            },
            child: CustomPaint(
              size: Size.infinite,
              painter: _Painter(
                c: c,
                dark: Theme.of(context).brightness == Brightness.dark,
                nodes: nodes.values.toList(),
                edges: edges,
                viewOf: () => (scale, off),
                sel: sel,
                near: sel == null ? null : _near(sel!),
                filter: mark ? (x) => ids.contains(x.id) : null,
                clockOf: () => clock,
                frame: frame,
                you: '${data?['you'] ?? ''}',
                me: '${data?['me'] ?? ''}',
              ),
            ),
          ),
        );
        final main = Stack(children: [
          Positioned.fill(child: ClipRect(child: graph)),
          if (err.isNotEmpty) Positioned(left: 12, right: 12, top: 10, child: Text(err, maxLines: 1, overflow: TextOverflow.ellipsis, style: ts(context, color: c.danger, size: 12))),
          if (data == null && err.isEmpty) Center(child: SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 1.6, color: c.muted))),
        ]);
        final pane = n != null ? _detail(context, n) : logOpen ? _incList(context) : null;
        final stack = Stack(children: [
          Positioned.fill(child: main),
          if (pane != null && !side)
            Positioned(
              left: 0,
              right: 0,
              bottom: 0,
              height: _panelH(),
              child: Container(
                decoration: BoxDecoration(color: c.panel, border: Border(top: BorderSide(color: c.border)), borderRadius: const BorderRadius.vertical(top: Radius.circular(14))),
                child: pane,
              ),
            ),
        ]);
        if (pane == null || !side) return stack;
        return Row(children: [
          Expanded(child: stack),
          Container(width: 340, decoration: BoxDecoration(color: c.panel, border: Border(left: BorderSide(color: c.border))), child: pane),
        ]);
      }),
    );
  }


  // --- closed incidents of the last 7 days by day, newest first; short ones of the same cause on a day become one row
  List<(String, List<List<J>>)> _days() {
    final out = <(String, List<List<J>>)>[];
    for (final i in _closed) {
      final f = (i['from'] as num).toInt(), t = (i['to'] as num).toInt();
      final d = _day(f);
      if (out.isEmpty || out.last.$1 != d) out.add((d, []));
      final rows = out.last.$2;
      final key = (i['causes'] as List? ?? const []).join(', ');
      final same = t - f < _short ? rows.where((r) => (r.first['causes'] as List? ?? const []).join(', ') == key && _len(r.first) < _short).firstOrNull : null;
      if (same != null) {
        same.add(i);
      } else {
        rows.add([i]);
      }
    }
    return out;
  }

  static const _short = 120000;
  static int _len(J i) => (i['to'] as num).toInt() - (i['from'] as num).toInt();

  // --- tap = mark its nodes and go there
  Widget _incList(BuildContext context) {
    final c = col(context);
    final rows = <Widget>[];
    for (final (d, list) in _days()) {
      rows.add(SizedBox(
        height: _dayH,
        child: Row(crossAxisAlignment: CrossAxisAlignment.end, children: [
          SizedBox(width: 96, child: Padding(padding: const EdgeInsets.only(bottom: 6), child: Text(d, style: ts(context, size: 11.5, w: FontWeight.w600, color: c.muted)))),
          Expanded(child: Padding(padding: const EdgeInsets.only(bottom: 11), child: SizedBox(height: 4, child: CustomPaint(painter: _DayStrip([for (final r in list) ...r], inc, c))))),
        ]),
      ));
      for (var k = 0; k < list.length; k++) {
        rows.add(_incRow(context, list[k], k == 0));
      }
    }
    if (rows.isEmpty) return Center(child: Text('no incidents in 7 days', style: ts(context, size: 12.5, color: c.muted)));
    return ListView(padding: const EdgeInsets.fromLTRB(16, 4, 16, 8), children: rows);
  }

  // --- one row: time, what broke, how often (grouped short ones), how long; the why only on the picked one
  Widget _incRow(BuildContext context, List<J> g, bool first) {
    final c = col(context);
    final i = g.first;
    final f = (i['from'] as num).toInt();
    final on = g.any((x) => (x['from'] as num).toInt() == inc);
    final causes = (i['causes'] as List? ?? const []).join(', ');
    final why = '${i['why'] ?? ''}';
    final long = g.map(_len).reduce(max);
    final short = long < _short;
    final dim = short && !on;
    return InkWell(
      onTap: () => _pickInc(on ? null : i),
      child: Container(
        decoration: BoxDecoration(
          color: on ? c.text.withValues(alpha: .05) : null,
          border: first ? null : Border(top: BorderSide(color: c.border.withValues(alpha: .6))),
        ),
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          SizedBox(height: _rowH, child: Row(children: [
          SizedBox(width: 52, child: Text(_hm(f), style: ts(context, size: 12, color: c.muted))),
          Expanded(
            child: Text.rich(
              TextSpan(children: [
                TextSpan(text: causes.isEmpty ? 'unknown' : causes, style: ts(context, size: 13, w: on ? FontWeight.w700 : FontWeight.w500, color: dim ? c.muted : null)),
                if (g.length > 1) TextSpan(text: '  ${g.length}×', style: ts(context, size: 12, color: c.muted)),
              ]),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
          SizedBox(width: 92, child: Text(_dur(long), maxLines: 1, softWrap: false, textAlign: TextAlign.right, style: ts(context, size: 12, color: on || !short ? c.text : c.muted))),
          ])),
          if (on && why.isNotEmpty) Padding(padding: const EdgeInsets.fromLTRB(52, 0, 0, 8), child: Text(why, style: ts(context, size: 12, color: c.muted))),
        ]),
      ),
    );
  }

  // --- pick an incident: its nodes stay lit, the camera goes to them
  void _pickInc(J? i) {
    setState(() => inc = i == null ? null : (i['from'] as num).toInt());
    if (i == null) return;
    final ps = [for (final x in i['ids'] as List? ?? const []) if (nodes['$x'] != null) nodes['$x']!.p];
    if (ps.isEmpty) return;
    _center(ps.reduce((a, b) => a + b) / ps.length.toDouble());
  }

  // --- an info line with a bar (switch: broadcasts against the storm line), red only above it
  Widget _barRow(BuildContext context, String k, String v, num pct) {
    final c = col(context);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(children: [
        SizedBox(width: 92, child: Text(k, style: ts(context, color: c.muted, size: 12.5))),
        SizedBox(width: 64, child: Text(v, style: ts(context, size: 12.5, color: pct > 100 ? c.danger : null))),
        Expanded(
          child: ClipRRect(
            borderRadius: BorderRadius.circular(4),
            child: Container(
              height: 8,
              color: c.bg,
              alignment: Alignment.centerLeft,
              child: FractionallySizedBox(
                widthFactor: (pct / 100).clamp(0, 1).toDouble(),
                heightFactor: 1,
                child: DecoratedBox(decoration: BoxDecoration(color: pct > 100 ? c.danger : c.accent, borderRadius: BorderRadius.circular(4))),
              ),
            ),
          ),
        ),
      ]),
    );
  }

  Widget _detail(BuildContext context, _Node n) {
    final c = col(context);
    final d = n.d;
    final sc = n.via ? c.muted : upColor(c, n.state);
    final hist = [for (final x in d['hist'] as List? ?? const []) x == null ? null : (x as num).toDouble()];
    final down = jmap(d['down']);
    final isYou = n.id == '${data?['you']}';
    Widget kv(String k, String v, {Color? color}) => Padding(
          padding: const EdgeInsets.symmetric(vertical: 4),
          child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
            SizedBox(width: 92, child: Text(k, style: ts(context, color: c.muted, size: 12.5))),
            Expanded(child: SelectableText(v, style: ts(context, size: 12.5, color: color))),
          ]),
        );
    final near = [
      for (final e in edges)
        if (e.a.id == n.id) e.b else if (e.b.id == n.id) e.a
    ];
    String ms(Object? v) => v == null ? '' : '${(v as num) < 10 ? v.toStringAsFixed(1) : v.round()} ms';
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      Padding(
        padding: const EdgeInsets.fromLTRB(16, 12, 6, 4),
        child: Row(children: [
          Container(width: 9, height: 9, decoration: BoxDecoration(shape: BoxShape.circle, color: sc)),
          const SizedBox(width: 10),
          Expanded(child: Text(n.label, style: ts(context, w: FontWeight.w700, size: 14.5), overflow: TextOverflow.ellipsis)),
          IconButton(tooltip: 'Close', icon: Icon(Icons.close_rounded, size: 18, color: c.muted), onPressed: () => _select(null)),
        ]),
      ),
      Expanded(
        child: ListView(padding: const EdgeInsets.fromLTRB(16, 0, 16, 20), children: [
          kv('state', [n.state, if (n.via) 'via ${n.viaLabel}', if (d['why'] != null) '${d['why']}'].join(', '), color: n.state == 'down' && !n.via ? c.danger : n.state == 'warn' ? c.warn : null),
          if ((d['since'] as num? ?? 0) > 0) kv('since', ago((d['since'] as num).toInt())),
          kv('type', n.kind),
          if ('${d['ip']}'.isNotEmpty) kv('ip', '${d['ip']}'),
          if (isYou && rtt != null) kv('to central', '$rtt ms'),
          if (d['ms'] != null) kv('ping', ms(d['ms'])),
          for (final p in d['info'] as List? ?? const [])
            if (jmap(d['bar'])['key'] == (p as List)[0]) _barRow(context, '${p[0]}', '${p[1]}', jmap(d['bar'])['pct'] as num? ?? 0) else kv('${p[0]}', '${p[1]}'),
          if ((down['to'] as num? ?? 0) > 0) kv('last down', '${_ago((down['from'] as num).toInt())} for ${_dur(((down['to'] as num) - (down['from'] as num)).toInt())}'),
          if (hist.whereType<double>().length >= 4) ...[
            const SizedBox(height: 10),
            SizedBox(height: 34, child: CustomPaint(painter: _Spark(hist, c))),
          ],
          if (n.d['app'] != null || n.d['host'] != null) ...[
            const SizedBox(height: 12),
            Wrap(spacing: 8, runSpacing: 8, children: [
              if (n.d['app'] != null) _chip(context, 'Open app', () => Navigator.of(context).push(pageRoute(AppPage('${n.d['app']}')))),
              if (n.d['host'] != null) _chip(context, 'Hosts', () => Navigator.of(context).push(pageRoute(const HostsPage()))),
            ]),
          ],
          if (near.isNotEmpty) ...[
            const SizedBox(height: 14),
            Text('connected', style: ts(context, color: c.muted, size: 12)),
            const SizedBox(height: 4),
            for (final o in near)
              InkWell(
                onTap: () => _select(o.id),
                child: Padding(
                  padding: const EdgeInsets.symmetric(vertical: 5),
                  child: Row(children: [
                    Container(width: 7, height: 7, decoration: BoxDecoration(shape: BoxShape.circle, color: o.via ? c.muted : upColor(c, o.state))),
                    const SizedBox(width: 10),
                    Expanded(child: Text(o.label, style: ts(context, size: 12.5), overflow: TextOverflow.ellipsis)),
                    Text(o.kind, style: ts(context, size: 11.5, color: c.muted)),
                  ]),
                ),
              ),
          ],
          if (events.isNotEmpty) ...[
            const SizedBox(height: 14),
            Text('log', style: ts(context, color: c.muted, size: 12)),
            const SizedBox(height: 4),
            for (final e in events.take(12))
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 2),
                child: Row(children: [
                  SizedBox(width: 92, child: Text(stamp((e['t'] as num).toInt()), style: ts(context, size: 12, color: c.muted))),
                  Text('${e['s']}', style: ts(context, size: 12, color: e['s'] == 'down' ? c.danger : null)),
                ]),
              ),
          ],
        ]),
      ),
    ]);
  }

  Widget _chip(BuildContext context, String label, VoidCallback onTap) {
    final c = col(context);
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(8),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
        decoration: BoxDecoration(border: Border.all(color: c.border), borderRadius: BorderRadius.circular(8)),
        child: Text(label, style: ts(context, size: 12.5)),
      ),
    );
  }
}

// --- incident length: a probe round is 30 s, so under a minute is all it can tell
String _dur(int ms) {
  final m = ms ~/ 60000;
  if (m < 1) return '<1 min';
  if (m < 60) return '$m min';
  return m % 60 == 0 ? '${m ~/ 60} h' : '${m ~/ 60} h ${m % 60} min';
}

// --- one day as a 24 h track, a mark per incident (at least 2 px), short ones muted, picked one in text color
class _DayStrip extends CustomPainter {
  final List<J> list;
  final int? picked;
  final C c;
  _DayStrip(this.list, this.picked, this.c);

  @override
  void paint(Canvas canvas, Size size) {
    final r = Radius.circular(size.height / 2);
    canvas.drawRRect(RRect.fromRectAndRadius(Offset.zero & size, r), Paint()..color = c.border.withValues(alpha: .5));
    if (list.isEmpty) return;
    final d = DateTime.fromMillisecondsSinceEpoch((list.first['from'] as num).toInt());
    final start = DateTime(d.year, d.month, d.day).millisecondsSinceEpoch;
    const day = 86400000;
    for (final on in [false, true]) {
      for (final i in list) {
        final f = (i['from'] as num).toInt(), t = (i['to'] as num).toInt();
        if ((f == picked) != on) continue;
        final x0 = ((f - start) / day).clamp(0.0, 1.0) * size.width;
        final w = max(((t - f) / day) * size.width, 2.0);
        final color = on ? c.text : (t - f < 120000 ? c.muted.withValues(alpha: .8) : c.danger.withValues(alpha: .8));
        canvas.drawRRect(RRect.fromRectAndRadius(Rect.fromLTWH(min(x0, size.width - w), 0, w, size.height), r), Paint()..color = color);
      }
    }
  }

  @override
  bool shouldRepaint(_DayStrip o) => o.list != list || o.picked != picked || o.c != c;
}

String _ago(int t) {
  final a = ago(t);
  return a == 'now' ? a : '$a ago';
}

String _hm(int t) => hm(DateTime.fromMillisecondsSinceEpoch(t));

// --- day header: Today, Yesterday, else weekday + date
String _day(int t) {
  final d = DateTime.fromMillisecondsSinceEpoch(t);
  final n = DateTime.now();
  final days = DateTime(n.year, n.month, n.day).difference(DateTime(d.year, d.month, d.day)).inDays;
  if (days == 0) return 'Today';
  if (days == 1) return 'Yesterday';
  const wd = ['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'];
  const mo = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];
  return '${wd[d.weekday - 1]} ${d.day} ${mo[d.month - 1]}';
}

// --- ping history, gaps where it did not answer
class _Spark extends CustomPainter {
  final List<double?> v;
  final C c;
  _Spark(this.v, this.c);
  @override
  void paint(Canvas canvas, Size s) {
    final xs = v.whereType<double>();
    final hi = max(xs.reduce(max), 1.0);
    final dx = s.width / max(v.length - 1, 1);
    final p = Paint()
      ..color = c.accent
      ..strokeWidth = 1.4
      ..style = PaintingStyle.stroke
      ..strokeJoin = StrokeJoin.round;
    final path = Path();
    var pen = false;
    for (var i = 0; i < v.length; i++) {
      final x = v[i];
      if (x == null) {
        canvas.drawLine(Offset(i * dx, s.height - 1), Offset(i * dx, s.height - 7), Paint()..color = c.danger..strokeWidth = 1.4);
        pen = false;
        continue;
      }
      final pt = Offset(i * dx, s.height - 2 - (x / hi) * (s.height - 6));
      pen ? path.lineTo(pt.dx, pt.dy) : path.moveTo(pt.dx, pt.dy);
      pen = true;
    }
    canvas.drawLine(Offset(0, s.height - .5), Offset(s.width, s.height - .5), Paint()..color = c.border);
    canvas.drawPath(path, p);
  }

  @override
  bool shouldRepaint(_Spark o) => o.v != v;
}

const _icons = {
  'internet': Icons.public,
  'router': Icons.router_outlined,
  'dns': Icons.travel_explore,
  'hypervisor': Icons.storage_rounded,
  'central': Icons.hub_outlined,
  'vm': Icons.dns_outlined,
  'server': Icons.dns_outlined,
  'proxy': Icons.swap_horiz_rounded,
  'site': Icons.language,
  'switch': Icons.settings_ethernet_rounded,
};

class _Painter extends CustomPainter {
  final C c;
  final bool dark;
  final List<_Node> nodes;
  final List<_Edge> edges;
  // --- view read at paint time, a camera glide only bumps frame
  final (double, Offset) Function() viewOf;
  double scale = 1;
  Offset off = Offset.zero;
  final double Function() clockOf;
  double clock = 0;
  final String? sel;
  final Set<String>? near;
  final bool Function(_Node)? filter;
  final String you, me;
  late final hostLabels = {for (final n in nodes) if (n.kind != 'app') n.label};
  _Painter({required this.c, required this.dark, required this.nodes, required this.edges, required this.viewOf, required this.sel, required this.near, required this.filter, required this.clockOf, required this.you, required this.me, required Listenable frame}) : super(repaint: frame);

  Color _nc(_Node n) => n.via ? c.muted : upColor(c, n.state);

  double _dim(_Node n) {
    if (near != null && !near!.contains(n.id)) return .16;
    if (filter != null && !filter!(n)) return .16;
    return n.state == 'off' ? .5 : 1;
  }

  @override
  void paint(Canvas canvas, Size size) {
    clock = clockOf();
    final v = viewOf();
    scale = v.$1;
    off = v.$2;
    // --- faint dot grid, moves with the view, one draw call
    final g = 28 * scale;
    if (g > 9) {
      final dp = Paint()
        ..color = c.text.withValues(alpha: dark ? .07 : .09)
        ..strokeWidth = 1.8
        ..strokeCap = StrokeCap.round;
      final ox = off.dx % g, oy = off.dy % g;
      final pts = <Offset>[
        for (var x = ox; x < size.width; x += g)
          for (var y = oy; y < size.height; y += g) Offset(x, y)
      ];
      canvas.drawPoints(ui.PointMode.points, pts, dp);
    }
    canvas.save();
    canvas.translate(off.dx, off.dy);
    canvas.scale(scale);

    _zones(canvas);

    // --- edges
    for (final e in edges) {
      final hot = sel != null && (e.a.id == sel || e.b.id == sel);
      final a = min(_dim(e.a), _dim(e.b));
      final base = switch (e.state) { 'down' when e.cause => c.danger, 'down' => c.muted.withValues(alpha: .5), 'up' => dark ? c.text.withValues(alpha: .22) : c.text.withValues(alpha: .2), _ => c.muted.withValues(alpha: .35) };
      final col = hot ? (e.cause ? c.danger : c.accent) : base;
      final p = Paint()
        ..color = col.withValues(alpha: col.a * (hot ? 1 : a))
        ..strokeWidth = (hot ? 1.8 : (e.kind == 'vm' || e.kind == 'uplink' ? 1.4 : 1.1)) / scale.clamp(.6, 1.6)
        ..strokeCap = StrokeCap.round;
      final d = e.b.p - e.a.p;
      final l = d.distance;
      if (l < 1) continue;
      final u = d / l;
      final from = e.a.p + u * e.a.r, to = e.b.p - u * e.b.r;
      if (e.state == 'down' || e.state == 'off' || e.state == 'unknown') {
        _dash(canvas, from, to, p, e.cause ? 5 : 3, 4);
      } else {
        canvas.drawLine(from, to, p);
      }
      // --- one dot per flowing edge, a slow walk from source to target
      if (e.flows && scale > .45 && a > .5) {
        final h = (e.a.id.hashCode ^ e.b.id.hashCode) % 1000 / 1000;
        final t = ((clock / (2.6 + h)) + h) % 1;
        final q = Offset.lerp(from, to, t)!;
        canvas.drawCircle(q, 1.8, Paint()..color = c.accent.withValues(alpha: .75 * (sin(t * pi))));
      }
    }

    // --- nodes, the selected one last
    final order = [...nodes]..sort((x, y) => (x.id == sel ? 1 : 0) - (y.id == sel ? 1 : 0));
    for (final n in order) {
      _node(canvas, n);
    }
    canvas.restore();
  }

  void _dash(Canvas canvas, Offset a, Offset b, Paint p, double on, double gap) {
    final d = b - a;
    final l = d.distance;
    final u = d / l;
    for (var s = 0.0; s < l; s += on + gap) {
      canvas.drawLine(a + u * s, a + u * min(s + on, l), p);
    }
  }

  // --- soft padded hull per subnet, the label at its top left
  void _zones(Canvas canvas) {
    if (scale < .4) return;
    final by = <String, List<Offset>>{};
    for (final n in nodes) {
      if (!_zoneLabel.containsKey(n.zone) || n.zone == 'devices' || n.zone == 'internet') continue;
      by.putIfAbsent(n.zone, () => []).add(n.p);
    }
    for (final z in by.entries) {
      if (z.value.length < 2) continue;
      final pts = <Offset>[];
      for (final p in z.value) {
        for (var i = 0; i < 8; i++) {
          pts.add(p + Offset(cos(i * pi / 4), sin(i * pi / 4)) * 46);
        }
      }
      final h = _hull(pts);
      final path = Path()..addPolygon(h, true);
      canvas.drawPath(
          path,
          Paint()
            ..color = c.text.withValues(alpha: dark ? .035 : .06)
            ..style = PaintingStyle.fill);
      canvas.drawPath(
          path,
          Paint()
            ..color = c.text.withValues(alpha: dark ? .07 : .14)
            ..style = PaintingStyle.stroke
            ..strokeJoin = StrokeJoin.round
            ..strokeWidth = 1 / scale);
      final top = h.reduce((a, b) => a.dy < b.dy ? a : b);
      _text(canvas, _zoneLabel[z.key]!, top + const Offset(0, -15), c.muted.withValues(alpha: .8), 10, center: true);
    }
  }

  List<Offset> _hull(List<Offset> p) {
    p.sort((a, b) => a.dx != b.dx ? a.dx.compareTo(b.dx) : a.dy.compareTo(b.dy));
    double cr(Offset o, Offset a, Offset b) => (a.dx - o.dx) * (b.dy - o.dy) - (a.dy - o.dy) * (b.dx - o.dx);
    final lo = <Offset>[], up = <Offset>[];
    for (final x in p) {
      while (lo.length >= 2 && cr(lo[lo.length - 2], lo.last, x) <= 0) {
        lo.removeLast();
      }
      lo.add(x);
    }
    for (final x in p.reversed) {
      while (up.length >= 2 && cr(up[up.length - 2], up.last, x) <= 0) {
        up.removeLast();
      }
      up.add(x);
    }
    return [...lo..removeLast(), ...up..removeLast()];
  }

  void _node(Canvas canvas, _Node n) {
    // --- shake: ~450 ms side to side, fading out, drawn red
    var shaking = false;
    if (n.shakeAt != null) {
      final e = DateTime.now().difference(n.shakeAt!).inMilliseconds / 450;
      if (e >= 1) {
        n.shakeAt = null;
      } else {
        shaking = true;
        canvas.save();
        canvas.translate(sin(e * pi * 8) * 5 * (1 - e), 0);
      }
    }
    _draw(canvas, n, shaking);
    if (shaking) canvas.restore();
  }

  void _draw(Canvas canvas, _Node n, bool shaking) {
    final a = _dim(n);
    final r = n.r;
    final sc = shaking ? c.danger : _nc(n);
    final isSel = n.id == sel;
    final fill = Paint()..color = Color.alphaBlend(n.state == 'down' && !n.via ? c.danger.withValues(alpha: .18) : Colors.transparent, c.panel).withValues(alpha: a < 1 ? max(a, .35) : 1);
    final ring = Paint()
      ..color = sc.withValues(alpha: a)
      ..style = PaintingStyle.stroke
      ..strokeWidth = isSel ? 2.6 : 1.8;
    if (n.kind == 'app') {
      canvas.drawCircle(n.p, r + 3.5, Paint()..color = c.bg.withValues(alpha: a));
      canvas.drawCircle(n.p, r, Paint()..color = (n.state == 'unknown' ? c.muted : sc).withValues(alpha: a * (n.state == 'up' ? .85 : 1)));
      if (isSel) canvas.drawCircle(n.p, r + 4.5, Paint()..color = c.accent..style = PaintingStyle.stroke..strokeWidth = 1.2);
      if (n.state == 'warn' || n.state == 'down' && !n.via || isSel || (near?.contains(n.id) ?? false) || !hostLabels.contains(n.label) && scale >= .5) {
        _text(canvas, n.label, n.p + Offset(0, r + 4), (n.state == 'down' && !n.via ? c.danger : c.muted).withValues(alpha: a), 10, center: true, grow: n.state == 'warn' || n.state == 'down' && !n.via ? 9 : 7.5);
      }
      return;
    }
    final shape = _shape(n.kind, n.p, r);
    canvas.drawPath(shape, fill);
    if (n.state == 'off' || n.state == 'unknown' || n.via) {
      for (final m in shape.computeMetrics()) {
        for (var s = 0.0; s < m.length; s += 6) {
          canvas.drawPath(m.extractPath(s, s + 3), ring);
        }
      }
    } else {
      canvas.drawPath(shape, ring);
    }
    // --- the site globe gets a thin second ring, you a dashed accent halo
    if (n.kind == 'site') canvas.drawCircle(n.p, r + 3.5, Paint()..color = sc.withValues(alpha: .45 * a)..style = PaintingStyle.stroke..strokeWidth = 1);
    if (n.id == you) {
      final halo = Path()..addOval(Rect.fromCircle(center: n.p, radius: r + 5));
      final hp = Paint()
        ..color = c.accent.withValues(alpha: a)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.4;
      for (final m in halo.computeMetrics()) {
        for (var s = 0.0; s < m.length; s += 7) {
          canvas.drawPath(m.extractPath(s, s + 4), hp);
        }
      }
    }
    if (isSel) canvas.drawPath(_shape(n.kind, n.p, r + 4.5), Paint()..color = c.accent..style = PaintingStyle.stroke..strokeWidth = 1.2);
    final ic = n.kind == 'device' ? deviceIcon('${n.d['form'] ?? ''}') : _icons[n.kind];
    if (ic != null && r >= 8.5) {
      final tp = TextPainter(
        text: TextSpan(text: String.fromCharCode(ic.codePoint), style: TextStyle(fontFamily: ic.fontFamily, package: ic.fontPackage, fontSize: r * 1.15, color: (n.state == 'up' ? c.text : n.via ? c.muted : sc).withValues(alpha: .85 * a))),
        textDirection: TextDirection.ltr,
      )..layout();
      tp.paint(canvas, n.p - Offset(tp.width / 2, tp.height / 2));
    }
    if (n.state == 'warn') {
      final b = n.p + Offset(r * .75, -r * .75);
      canvas.drawCircle(b, 3.6, Paint()..color = c.bg);
      canvas.drawCircle(b, 2.6, Paint()..color = c.warn.withValues(alpha: a));
    }
    // --- labels: hubs always, small things once zoomed in or when they need attention
    final hub = _hub(n);
    final loud = _loud(n);
    final focus = near?.contains(n.id) ?? false;
    var la = hub || loud || focus ? 1.0 : ((scale - .3) / .15).clamp(0.0, 1.0);
    la *= a < 1 && !focus ? max(a, .3) : 1;
    if (n.state == 'off' && !focus) la = ((scale - .95) / .3).clamp(0.0, 1.0) * .7;
    if (la > .02) {
      final lc = n.state == 'down' && !n.via ? c.danger : (isSel || hub ? c.text : c.muted);
      final at = n.p + Offset(0, r + (n.kind == 'site' ? 7 : 4));
      final k = _text(canvas, n.label, at, lc.withValues(alpha: la), n.kind == 'app' ? 10 : 10.5, center: true, bold: isSel, grow: hub || loud ? 9 : 7.5);
      if (n.via) _text(canvas, 'via ${n.viaLabel}', at + Offset(0, 13 * k), c.muted.withValues(alpha: la * .8), 9, center: true);
    }
  }

  Path _shape(String k, Offset p, double r) {
    switch (k) {
      case 'router':
        return Path()
          ..moveTo(p.dx, p.dy - r * 1.15)
          ..lineTo(p.dx + r * 1.15, p.dy)
          ..lineTo(p.dx, p.dy + r * 1.15)
          ..lineTo(p.dx - r * 1.15, p.dy)
          ..close();
      case 'hypervisor' || 'central':
        return Path()..addRRect(RRect.fromRectAndRadius(Rect.fromCircle(center: p, radius: r), Radius.circular(r * .35)));
      case 'switch':
        return Path()..addRRect(RRect.fromRectAndRadius(Rect.fromCenter(center: p, width: r * 2.6, height: r * 1.5), Radius.circular(r * .3)));
      case 'dns' || 'proxy':
        final path = Path();
        for (var i = 0; i < 6; i++) {
          final q = p + Offset(cos(i * pi / 3 + pi / 6), sin(i * pi / 3 + pi / 6)) * r * 1.08;
          i == 0 ? path.moveTo(q.dx, q.dy) : path.lineTo(q.dx, q.dy);
        }
        return path..close();
      default:
        return Path()..addOval(Rect.fromCircle(center: p, radius: r));
    }
  }

  // --- grow: at least that many px on screen when zoomed out, at most 1.7x; returns the factor
  double _text(Canvas canvas, String s, Offset at, Color color, double size, {bool center = false, bool bold = false, double grow = 0}) {
    final fs = min(max(size, grow / scale), size * 1.7);
    final tp = TextPainter(
      text: TextSpan(text: s.length > 22 ? '${s.substring(0, 21)}…' : s, style: TextStyle(fontFamily: mono, fontFamilyFallback: monoFallback, fontSize: fs, color: color, fontWeight: bold ? FontWeight.w700 : null)),
      textDirection: TextDirection.ltr,
    )..layout();
    tp.paint(canvas, center ? at - Offset(tp.width / 2, 0) : at);
    return fs / size;
  }

  @override
  bool shouldRepaint(_Painter o) => true;
}
