import 'dart:async';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'app.dart';
import 'item_view.dart';
import 'md.dart';
import 'store.dart';
import 'theme.dart';
import 'ui.dart';

// --- permission prompt / question, everything tappable
class AskBox extends StatefulWidget {
  final J ev;
  const AskBox(this.ev, {super.key});
  @override
  State<AskBox> createState() => _AskBoxState();
}

// --- set while an async question box is open: the prompt hands it the arrow keys
void Function(bool up)? asyncAskArrow;

class _AskBoxState extends State<AskBox> {
  final Map<String, Set<String>> picked = {};
  final Map<String, TextEditingController> other = {};
  final Map<String, FocusNode> otherFocus = {};
  final keys = FocusNode();
  // fixed on creation, the answer must not follow a session switch
  late final String sid;
  bool sent = false;
  int tab = 0, cur = 0;
  // rows of the open page, rebuilt every build: arrows/enter/digits run them
  List<VoidCallback> acts = [];
  void Function(int)? goTab;

  @override
  void dispose() {
    if (asyncAskArrow == arrowIn) asyncAskArrow = null;
    keys.dispose();
    for (final f in otherFocus.values) {
      f.dispose();
    }
    for (final t in other.values) {
      t.dispose();
    }
    super.dispose();
  }

  // answers: question -> text, async ones carry their ask id in '_aid'
  Future<void> reply(bool allow, {bool always = false, J? answers, List<J> qs = const []}) async {
    if (sent) return;
    setState(() => sent = true);
    HapticFeedback.selectionClick();
    try {
      if (widget.ev['aids'] != null) {
        for (final aid in widget.ev['aids'] as List) {
          final J mine = {for (final q in qs.where((q) => q['_aid'] == aid)) '${q['question']}': answers?[q['question']]};
          await store.answerAsync(sid, '$aid', allow ? mine : null);
        }
      } else {
        await store.answer(sid, '${widget.ev['rid']}', allow, always: always, answers: answers);
      }
    } catch (e) {
      if (mounted) {
        setState(() => sent = false);
        toast(context, e);
      }
    }
  }

  // --- keys like claude code: up/down, enter, digits, left/right/tab between questions, esc = cancel
  KeyEventResult key(FocusNode _, KeyEvent e) {
    if (e is! KeyDownEvent || sent) return KeyEventResult.ignored;
    final k = e.logicalKey;
    final shift = HardwareKeyboard.instance.isShiftPressed;
    // typing an own answer: only up/down/esc leave the field, the rest is text
    if (otherFocus.values.any((f) => f.hasFocus)) {
      if (k != LogicalKeyboardKey.arrowDown && k != LogicalKeyboardKey.arrowUp && k != LogicalKeyboardKey.escape) return KeyEventResult.ignored;
      keys.requestFocus();
    }
    if (k == LogicalKeyboardKey.arrowDown || k == LogicalKeyboardKey.arrowUp) {
      setState(() => cur = (cur + (k == LogicalKeyboardKey.arrowDown ? 1 : -1)).clamp(0, max(0, acts.length - 1)));
      return KeyEventResult.handled;
    }
    if ((k == LogicalKeyboardKey.enter || k == LogicalKeyboardKey.numpadEnter) && cur < acts.length) {
      acts[cur]();
      return KeyEventResult.handled;
    }
    final d = int.tryParse(e.character ?? '');
    if (d != null && d >= 1 && d <= acts.length) {
      setState(() => cur = d - 1);
      acts[d - 1]();
      return KeyEventResult.handled;
    }
    if (goTab != null && (k == LogicalKeyboardKey.arrowRight || k == LogicalKeyboardKey.arrowLeft || k == LogicalKeyboardKey.tab)) {
      goTab!(k == LogicalKeyboardKey.arrowLeft || (k == LogicalKeyboardKey.tab && shift) ? tab - 1 : tab + 1);
      return KeyEventResult.handled;
    }
    if (k == LogicalKeyboardKey.escape) {
      reply(false);
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  // --- '❯ 1. label' + description below, cursor row in the accent color
  Widget opt(BuildContext context, String label, VoidCallback onTap, {Color? color, bool on = false, String? sub}) {
    final c = col(context);
    final i = acts.length;
    acts.add(onTap);
    final at = cur == i;
    return InkWell(
      onTap: sent
          ? null
          : () {
              setState(() => cur = i);
              onTap();
            },
      onHover: (h) => h && !at ? setState(() => cur = i) : null,
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 3),
        child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          SizedBox(width: 20, child: Text(at ? '❯' : '', style: ts(context, color: c.accent))),
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text('${i + 1}. $label${on ? ' ✔' : ''}', style: ts(context, color: at || on ? c.accent : (color ?? c.text))),
              if (sub != null && sub.isNotEmpty) Padding(padding: EdgeInsets.only(left: '${i + 1}. '.length * 8.1), child: Text(sub, style: ts(context, color: c.muted))),
            ]),
          ),
        ]),
      ),
    );
  }

  // --- ← ☐ head  ☐ head  …  ✔ Submit →, the open one on an accent background
  Widget tabBar(BuildContext context, List<J> qs, String Function(J) said) {
    final c = col(context);
    Widget item(String t, {bool on = false, Color? color, VoidCallback? tap}) => InkWell(
          onTap: sent ? null : tap,
          child: Container(
            constraints: const BoxConstraints(minHeight: 30),
            alignment: Alignment.center,
            padding: const EdgeInsets.symmetric(horizontal: 5),
            color: on ? c.accent : null,
            child: Text(t, style: ts(context, color: on ? c.bg : (color ?? c.text))),
          ),
        );
    String head(J q) {
      final h = '${q['header'] ?? ''}'.trim();
      final w = h.isNotEmpty ? h : '${q['question']}'.split(' ').first;
      return w.length > 12 ? '${w.substring(0, 11)}…' : w;
    }

    // as many as fit, mono text ~8.1 px per char at 13.5
    double w(String l) => (l.length + 2) * 8.1 + 10 + 6;
    return LayoutBuilder(builder: (context, box) {
      var room = box.maxWidth - 2 * w('') - w('Submit') - 2 * 14;
      var from = min(tab, qs.length - 1), to = from + 1;
      room -= w(head(qs[from]));
      while (true) {
        if (to < qs.length && w(head(qs[to])) <= room) {
          room -= w(head(qs[to++]));
        } else if (from > 0 && w(head(qs[from - 1])) <= room) {
          room -= w(head(qs[--from]));
        } else {
          break;
        }
      }
      const gap = SizedBox(width: 6);
      final dots = Padding(padding: const EdgeInsets.symmetric(horizontal: 2), child: Text('…', style: ts(context, color: c.muted)));
      return Row(children: [
        item('←', color: tab > 0 ? c.text : c.border, tap: () => goTab!(tab - 1)),
        gap,
        if (from > 0) dots,
        for (var i = from; i < to; i++) ...[item('${said(qs[i]).isEmpty ? '☐' : '☒'} ${head(qs[i])}', on: tab == i, tap: () => goTab!(i)), gap],
        if (to < qs.length) dots,
        item('✔ Submit', on: tab == qs.length, tap: () => goTab!(qs.length)),
        gap,
        item('→', color: tab < qs.length ? c.text : c.border, tap: () => goTab!(tab + 1)),
      ]);
    });
  }

  @override
  void initState() {
    super.initState();
    sid = store.current!;
    // claude waits on this one: keys go here right away. async ones don't steal the prompt
    if (hardKeys && widget.ev['aids'] == null) WidgetsBinding.instance.addPostFrameCallback((_) => mounted ? keys.requestFocus() : null);
    if (widget.ev['aids'] != null) asyncAskArrow = arrowIn;
  }

  // --- arrow from an empty prompt: the question box takes over, the first press already moves
  void arrowIn(bool up) {
    if (!mounted) return;
    keys.requestFocus();
    setState(() => cur = (cur + (up ? -1 : 1)).clamp(0, max(0, acts.length - 1)));
  }

  @override
  Widget build(BuildContext context) {
    final c = col(context);
    final e = widget.ev;
    final input = jmap(e['input']);
    final tool = '${e['tool']}';
    final phone = store.role == 'phone' || store.role.isEmpty;
    acts = [];
    goTab = null;
    final List<Widget> body;
    final line = Container(height: 1, margin: const EdgeInsets.symmetric(vertical: 6), color: c.border);
    if (tool == 'AskUserQuestion') {
      final qs = jlist(input['questions']);
      bool done() => qs.every((q) => (picked[q['question']]?.isNotEmpty ?? false) || (other[q['question']]?.text.trim().isNotEmpty ?? false));
      void submit() {
        final a = <String, dynamic>{};
        for (final q in qs) {
          final o = other[q['question']]?.text.trim() ?? '';
          a[q['question']] = [...?picked[q['question']], if (o.isNotEmpty) o].join(', ');
        }
        reply(true, answers: a, qs: qs);
      }

      final tabs = qs.length > 1 || qs.any((q) => q['multiSelect'] == true);
      String said(J q) => [...?picked[q['question']], if ((other[q['question']]?.text.trim() ?? '').isNotEmpty) other[q['question']]!.text.trim()].join(', ');
      if (tabs) {
        goTab = (i) {
          if (i < 0 || i > qs.length || i == tab) return;
          setState(() {
            tab = i;
            cur = 0;
          });
          keys.requestFocus();
        };
      }
      void next() => goTab?.call(tab + 1);
      if (tab > qs.length) tab = qs.length;
      Widget question(J q) {
        final multi = q['multiSelect'] == true;
        final opts = (q['options'] as List? ?? []);
        final ctl = other.putIfAbsent(q['question'], () => TextEditingController());
        final fn = otherFocus.putIfAbsent(q['question'], () => FocusNode());
        return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Padding(padding: const EdgeInsets.only(top: 6, bottom: 6), child: Text('${q['question']}', style: ts(context, w: FontWeight.w700))),
          for (final o in opts)
            opt(context, multi ? '[${(picked[q['question']]?.contains(o['label']) ?? false) ? '✔' : ' '}] ${o['label']}' : '${o['label']}', () {
              final set = picked.putIfAbsent(q['question'], () => {});
              setState(() {
                if (multi) {
                  set.contains(o['label']) ? set.remove(o['label']) : set.add(o['label']);
                } else {
                  set
                    ..clear()
                    ..add(o['label']);
                  ctl.clear();
                }
              });
              if (multi) return;
              tabs ? next() : submit();
            }, on: !multi && (picked[q['question']]?.contains(o['label']) ?? false), sub: '${o['description'] ?? ''}'),
          // own answer, inline like claude code's 'Type something.'
          (() {
            final i = acts.length;
            acts.add(() => fn.requestFocus());
            final at = cur == i;
            return Padding(
              padding: const EdgeInsets.symmetric(vertical: 3),
              child: Row(crossAxisAlignment: CrossAxisAlignment.baseline, textBaseline: TextBaseline.alphabetic, children: [
                SizedBox(width: 20, child: Text(at ? '❯' : '', style: ts(context, color: c.accent))),
                Text('${i + 1}.', style: ts(context, color: at ? c.accent : c.text)),
                const SizedBox(width: 8),
                Expanded(
                  child: TextField(
                    controller: ctl,
                    focusNode: fn,
                    style: ts(context, color: c.accent),
                    onTap: () => setState(() => cur = i),
                    onChanged: (_) => setState(() {
                      if (!multi) picked[q['question']]?.clear();
                    }),
                    onSubmitted: (_) => ctl.text.trim().isEmpty ? null : (tabs ? next() : (done() ? submit() : null)),
                    decoration: InputDecoration(
                      hintText: 'Type something.',
                      hintStyle: ts(context, color: at ? c.accent : c.muted),
                      filled: false,
                      isCollapsed: true,
                      isDense: true,
                      contentPadding: EdgeInsets.zero,
                      border: InputBorder.none,
                      enabledBorder: InputBorder.none,
                      focusedBorder: InputBorder.none,
                    ),
                  ),
                ),
              ]),
            );
          })(),
          if (tabs && multi) opt(context, 'Next', next, color: said(q).isEmpty ? c.muted : c.text),
          line,
          opt(context, 'Chat about this', () => reply(false, qs: qs), color: c.text),
        ]);
      }

      // submit tab: what was picked, missing ones marked
      Widget review() => Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Padding(padding: const EdgeInsets.only(top: 6, bottom: 4), child: Text('Review your answers', style: ts(context, w: FontWeight.w700))),
            for (final (i, q) in qs.indexed)
              InkWell(
                onTap: () => goTab?.call(i),
                child: Padding(
                  padding: const EdgeInsets.symmetric(vertical: 3),
                  child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    Text('● ${q['question']}', style: ts(context)),
                    Text('  → ${said(q).isEmpty ? 'not answered' : said(q)}', style: ts(context, color: said(q).isEmpty ? c.warn : c.accent)),
                  ]),
                ),
              ),
            Padding(padding: const EdgeInsets.only(top: 8, bottom: 4), child: Text('Ready to submit your answers?', style: ts(context, w: FontWeight.w700))),
            opt(context, 'Submit answers', () => done() ? submit() : null, color: done() ? c.text : c.muted),
            opt(context, 'Cancel', () => reply(false, qs: qs)),
          ]);

      body = [
        if (tabs) tabBar(context, qs, said),
        if (!tabs || tab < qs.length) question(qs[tabs ? tab : 0]) else review(),
      ];
    } else {
      final plan = tool == 'ExitPlanMode';
      body = [
        Text(plan ? 'Ready to code?' : tool, style: ts(context, w: FontWeight.w700)),
        const SizedBox(height: 4),
        Container(
          width: double.infinity,
          padding: const EdgeInsets.all(8),
          decoration: BoxDecoration(color: c.bg, border: Border.all(color: c.border), borderRadius: BorderRadius.circular(7)),
          child: plan ? Md('${input['plan'] ?? ''}', style: ts(context, size: 12.5)) : Text(toolArg(input), style: ts(context, size: 12.5)),
        ),
        if (!plan && input['description'] is String && input['command'] is String) Padding(padding: const EdgeInsets.only(top: 4), child: Text(input['description'], style: ts(context, color: c.muted, size: 12.5))),
        if (phone) ...[
          const SizedBox(height: 6),
          Text(plan ? 'Would you like to proceed?' : 'Do you want to proceed?', style: ts(context)),
          opt(context, 'Yes', () => reply(true)),
          if (e['can_always'] == true) opt(context, "Yes, and don't ask again this session", () => reply(true, always: true)),
          opt(context, plan ? 'No, keep planning' : 'No', () => reply(false)),
        ],
      ];
    }
    return Opacity(
      opacity: sent ? .5 : 1,
      child: Focus(
        focusNode: keys,
        onKeyEvent: key,
        child: GestureDetector(
          behavior: HitTestBehavior.translucent,
          onTapDown: (_) => hardKeys && !(otherFocus.values.any((f) => f.hasFocus)) ? keys.requestFocus() : null,
          child: Container(
            margin: const EdgeInsets.symmetric(vertical: 8),
            padding: const EdgeInsets.fromLTRB(4, 8, 4, 4),
            decoration: BoxDecoration(border: Border(top: BorderSide(color: c.accent))),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: body),
          ),
        ),
      ),
    );
  }
}
