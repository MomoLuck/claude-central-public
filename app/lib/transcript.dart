import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';

import 'agents.dart';
import 'item_view.dart';
import 'session_view.dart';
import 'store.dart';
import 'theme.dart';

// --- transcript items: tool + result and ask + answer get merged
class Item {
  final J ev;
  J? result, done;
  Item(this.ev);
}

// --- user messages sent during a turn that claude hasn't started yet
List<J> queued(List<J> evs) {
  final held = <int, J>{};
  for (final e in evs) {
    if (e['t'] == 'user' && e['queued'] == true) held[e['n']] = e;
    if (e['t'] == 'dequeue') held.remove(e['q']);
  }
  return held.values.toList();
}

// --- answer to an async question on its way to claude, the aq_done line already shows it
bool relay(J e) => '${e['text']}'.startsWith('[Answer to your async question ') || '${e['text']}'.startsWith('[Async question ');

List<Item> items(List<J> evs) {
  final out = <Item>[];
  final tools = <String, Item>{}, asks = <String, Item>{};
  final held = <int, J>{};
  final at = <int, int>{};
  var late = 0;
  for (final e in evs) {
    switch (e['t']) {
      case 'user' when e['queued'] == true:
        held[e['n']] = e;
        at[e['n']] = out.length;
      case 'dequeue':
        final u = held.remove(e['q']);
        // stale = left over from a restart, goes back where it was sent
        if (u != null && e['stale'] == true) {
          out.insert(((at[e['q']] ?? out.length) + late).clamp(0, out.length), Item(u));
          late++;
        } else if (u != null && e['dropped'] != true && !relay(u)) {
          out.add(Item(u));
        }
      case 'tool':
        out.add(tools['${e['id']}'] = Item(e));
      case 'result':
        tools['${e['id']}']?.result = e;
      case 'ask':
        out.add(asks['${e['rid']}'] = Item(e));
      case 'ask_done':
        asks['${e['rid']}']?.done = e;
      case 'skip' || 'aq' || 'ckpt':
        break;
      case 'user' when relay(e):
        break;
      default:
        out.add(Item(e));
    }
  }
  return out;
}

// --- tool calls of a finished turn fold into one line, like claude code
class Group {
  final List<Item> items;
  Group(this.items);
  int get n => items.first.ev['n'] as int;
  late final List<Item> tools = [for (final it in items) if (it.ev['t'] == 'tool') it];
  late final int failed = tools.where((it) => it.result?['ok'] == false).length;
  late final String names = () {
    final count = <String, int>{};
    for (final it in tools) {
      count.update('${it.ev['name']}', (v) => v + 1, ifAbsent: () => 1);
    }
    final first = count.keys.toList();
    final order = [...first]..sort((a, b) => count[a] == count[b] ? first.indexOf(a) - first.indexOf(b) : count[b]! - count[a]!);
    return order.map((k) => count[k]! > 1 ? '$k ${count[k]}' : k).join('  ');
  }();
}

// --- 2+ agent launches in a row, one '● n agents launched' line with a tree like claude code
class Agents {
  final List<Item> items;
  Agents(this.items);
  int get n => items.first.ev['n'] as int;
}

bool isAgent(Item it) => it.ev['t'] == 'tool' && (it.ev['name'] == 'Agent' || it.ev['name'] == 'Task');

class AgentsView extends StatelessWidget {
  final Agents g;
  const AgentsView(this.g, {super.key});
  @override
  Widget build(BuildContext context) {
    final c = col(context);
    final as = [for (final it in g.items) agentOf('${it.ev['id']}')];
    final running = as.any((a) => a?['status'] == 'running');
    final bg = as.every((a) => a?['bg'] == true);
    return InkWell(
      onTap: () => agentsSheet(context),
      child: Bullet(
        color: running ? c.accent : (as.any((a) => a?['status'] == 'failed') ? c.danger : c.ok),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text.rich(TextSpan(children: [
            TextSpan(text: '${g.items.length}', style: ts(context, w: FontWeight.w700)),
            TextSpan(text: bg ? ' background agents launched' : ' agents launched', style: ts(context)),
          ])),
          for (final (i, it) in g.items.indexed)
            Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(i == g.items.length - 1 ? '└ ' : '├ ', style: ts(context, color: c.muted)),
              Expanded(
                child: Text.rich(
                  TextSpan(children: [
                    TextSpan(text: '${as[i]?['desc'] ?? jmap(it.ev['input'])['description'] ?? ''}', style: ts(context, w: FontWeight.w700, size: 13)),
                    if (as[i] case final a?) TextSpan(text: '  ${agentLine(a).split('\n').first}', style: ts(context, color: a['status'] == 'failed' ? c.danger : c.muted, size: 12)),
                  ]),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ]),
        ]),
      ),
    );
  }
}

List<Object> agentRuns(List<Object> rows) {
  final out = <Object>[];
  var i = 0;
  while (i < rows.length) {
    var j = i;
    while (j < rows.length && rows[j] is Item && isAgent(rows[j] as Item)) {
      j++;
    }
    if (j - i >= 2) {
      out.add(Agents([for (final r in rows.sublist(i, j)) r as Item]));
      i = j;
    } else {
      out.add(rows[i]);
      i++;
    }
  }
  return out;
}

// open groups per session, gone after a restart
final folds = <String, Set<int>>{};

// --- what folds: tool rows and the allowed-once permission asks that show nothing anyway
bool foldable(Item it) {
  final e = it.ev;
  // agents stay visible with their live line, like claude code
  if (e['t'] == 'tool') return !const {'AskUserQuestion', 'ExitPlanMode', 'Agent', 'Task'}.contains(e['name']);
  return e['t'] == 'ask' && it.done?['allow'] == true && it.done?['always'] != true;
}

// --- runs of foldable items before the last done become a Group, the running turn stays as is
List<Object> fold(List<Item> its) {
  final last = its.lastIndexWhere((it) => it.ev['t'] == 'done');
  final out = <Object>[];
  List<Item>? run;
  void close() {
    final r = run;
    run = null;
    if (r == null) return;
    if (r.any((it) => it.ev['t'] == 'tool')) {
      out.add(Group(r));
    } else {
      out.addAll(r);
    }
  }

  for (final (i, it) in its.indexed) {
    if (i < last && foldable(it)) {
      (run ??= []).add(it);
    } else {
      close();
      out.add(it);
    }
  }
  close();
  return out;
}

class KeepController extends ScrollController {
  @override
  ScrollPosition createScrollPosition(ScrollPhysics physics, ScrollContext context, ScrollPosition? oldPosition) =>
      KeepPosition(physics: physics, context: context, initialPixels: initialScrollOffset, keepScrollOffset: keepScrollOffset, oldPosition: oldPosition, debugLabel: debugLabel);
}

class KeepPosition extends ScrollPositionWithSingleContext {
  KeepPosition({required super.physics, required super.context, super.initialPixels, super.keepScrollOffset, super.oldPosition, super.debugLabel});
  // 2 = moved by a row inside this layout, 1 = laid out again, now the extents are real
  int fix = 0;

  // --- move during the running layout, the viewport then lays out once more with the new offset
  void keep(double d) {
    correctBy(d);
    fix = 2;
  }

  // --- reading further up while the session keeps writing: what comes in at the bottom must not push the
  // lines you are on. stay() picks a row on screen, the next layout puts its top edge back where it was.
  // measured on the row itself: maxScrollExtent is only an estimate in a lazy list and jumped by whole screens
  RenderBox? _anchor;
  RenderSliverMultiBoxAdaptor? _anchorList;
  double _gap = 0;

  RenderSliverMultiBoxAdaptor? _list() {
    RenderSliverMultiBoxAdaptor? found;
    void walk(RenderObject o) {
      if (found != null) return;
      if (o is RenderSliverMultiBoxAdaptor) {
        found = o;
        return;
      }
      o.visitChildren(walk);
    }
    final root = context.storageContext.findRenderObject();
    if (root != null) walk(root);
    return found;
  }

  // --- top edge = where the row above starts, sizes of the rows may not be read inside the viewport's layout
  double? _top(RenderSliverMultiBoxAdaptor l, RenderBox b) {
    if (!b.attached || b.parent != l) return null;
    final up = l.childAfter(b);
    return up == null ? null : l.childScrollOffset(up);
  }

  // --- topmost row still on screen, the changes come from below
  void stay() {
    _anchor = null;
    if (!hasPixels || !hasViewportDimension) return;
    final l = _list();
    if (l == null) return;
    final edge = pixels + viewportDimension;
    for (var b = l.firstChild; b != null; b = l.childAfter(b)) {
      final off = l.childScrollOffset(b), top = _top(l, b);
      if (off == null || top == null) continue;
      if (off >= edge) break;
      if (top > pixels) {
        _anchor = b;
        _anchorList = l;
        _gap = top - pixels;
      }
    }
  }

  @override
  bool applyContentDimensions(double minScrollExtent, double maxScrollExtent) {
    final a = _anchor, l = _anchorList;
    if (a != null && l != null && fix == 0) {
      _anchor = null;
      final top = _top(l, a);
      if (top != null) {
        final want = clampDouble(top - _gap, minScrollExtent, maxScrollExtent);
        if ((want - pixels).abs() > 0.5) {
          correctPixels(want);
          return false;
        }
      }
    }
    if (fix == 2) {
      fix = 1;
      return false;
    }
    if (fix == 1) {
      fix = 0;
      // not enough above to keep the line in place: stop at the top, no spring back
      final p = clampDouble(pixels, minScrollExtent, maxScrollExtent);
      if (p != pixels) {
        correctPixels(p);
        return false;
      }
    }
    return super.applyContentDimensions(minScrollExtent, maxScrollExtent);
  }
}

class GroupView extends StatefulWidget {
  final Group g;
  final Set<int> open;
  const GroupView(this.g, this.open, {super.key});
  @override
  State<GroupView> createState() => _GroupViewState();
}

class _GroupViewState extends State<GroupView> {
  double? from;

  // --- the list is reversed, so the row grows upwards: the scroll moves by the change in the same layout, the line stays under the finger
  void toggle() {
    final n = widget.g.n;
    from = context.size?.height;
    setState(() => widget.open.contains(n) ? widget.open.remove(n) : widget.open.add(n));
  }

  void laid(Size size) {
    final h = from;
    from = null;
    final pos = Scrollable.maybeOf(context)?.position;
    if (h == null || pos is! KeepPosition || !pos.hasPixels || pos.axisDirection != AxisDirection.up) return;
    final d = max(size.height - h, pos.minScrollExtent - pos.pixels);
    if (d != 0) pos.keep(d);
  }

  @override
  Widget build(BuildContext context) {
    final c = col(context);
    final g = widget.g;
    final open = widget.open.contains(g.n);
    final bad = g.failed > 0;
    final head = InkWell(
      onTap: toggle,
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 5),
        child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          SizedBox(width: 18, child: Text(open ? '▾' : '▸', style: ts(context, color: bad ? c.danger : c.muted))),
          Expanded(
            child: Text.rich(
              TextSpan(children: [
                TextSpan(text: '${g.tools.length} tool ${g.tools.length == 1 ? 'call' : 'calls'}  '),
                if (bad) TextSpan(text: '${g.failed} failed  ', style: ts(context, color: c.danger, size: 12.5)),
                TextSpan(text: g.names),
              ]),
              style: ts(context, color: c.muted, size: 12.5),
              maxLines: open ? null : 1,
              overflow: open ? TextOverflow.visible : TextOverflow.ellipsis,
            ),
          ),
        ]),
      ),
    );
    return _Laid(
      laid,
      open ? Column(crossAxisAlignment: CrossAxisAlignment.start, children: [head, for (final it in g.items) ItemView(it, key: ValueKey(it.ev['n']))]) : head,
    );
  }
}

class _Laid extends SingleChildRenderObjectWidget {
  final void Function(Size) onLayout;
  const _Laid(this.onLayout, Widget child) : super(child: child);
  @override
  RenderObject createRenderObject(BuildContext context) => _RenderLaid(onLayout);
  @override
  void updateRenderObject(BuildContext context, _RenderLaid r) => r.onLayout = onLayout;
}

class _RenderLaid extends RenderProxyBox {
  void Function(Size) onLayout;
  _RenderLaid(this.onLayout);
  @override
  void performLayout() {
    super.performLayout();
    onLayout(size);
  }
}
