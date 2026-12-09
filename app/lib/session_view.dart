import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:ui' as ui;

import 'package:file_selector/file_selector.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'agents.dart';
import 'app.dart';
import 'ask.dart';
import 'fmt.dart';
import 'item_view.dart';
import 'md.dart';
import 'native.dart' as native;
import 'notify_web.dart' if (dart.library.io) 'notify_io.dart';
import 'paste_web.dart' if (dart.library.io) 'paste_io.dart' as paste;
import 'store.dart';
import 'tags.dart';
import 'theme.dart';
import 'transcript.dart';
import 'ui.dart';

class SessionView extends StatefulWidget {
  const SessionView({super.key});
  @override
  State<SessionView> createState() => _SessionViewState();
}

class _SessionViewState extends State<SessionView> {
  late final input = TagInput((img, n, _) => img ? images.containsKey(n) : files.containsKey(n));
  late final focus = FocusNode(onKeyEvent: key);
  // pasted / dropped images, '[Image #n]' in the text points at them
  final Map<int, (String, Uint8List)> images = {};
  // attached files, '[File #n: name]' points at them, central saves them on its disk
  final Map<int, (String, Uint8List)> files = {};
  // android: image in the clipboard, the paste button takes it instead of text
  bool clipImg = false;
  void checkClip() => native.clipHasImage().then((v) => clipImg = v);
  void Function() unlisten = () {};
  // alt+tab away and back: the prompt gets its focus back if it had it
  late final AppLifecycleListener life;
  bool hadFocus = false;
  void Function() unfocusHook = () {};
  Timer? draftTimer;
  // 5h usage in the header stays live while a session is open
  late final Timer usagePoll;
  late final String sid = store.current!;

  // --- next free number: counts what is in the prompt right now, not what was ever pasted.
  // paste, delete, paste again = '#1' again
  int nextTag() {
    final used = {for (final m in RegExp(r'\[(?:Image|File) #(\d+)').allMatches(input.text)) int.parse(m[1]!)};
    images.removeWhere((k, _) => !used.contains(k));
    files.removeWhere((k, _) => !used.contains(k));
    var n = 1;
    while (used.contains(n)) {
      n++;
    }
    return n;
  }

  void putTag(String tag) {
    final sel = input.selection;
    final at = sel.isValid ? sel.start : input.text.length;
    final end = sel.isValid ? sel.end : input.text.length;
    input.value = TextEditingValue(text: input.text.replaceRange(at, end, tag), selection: TextSelection.collapsed(offset: at + tag.length));
    focus.requestFocus();
  }

  // --- the placeholder '[Image #n]' is in the prompt at once, the upload runs behind it. when central
  // has the picture the placeholder turns into '[Image: name]', which is plain text: copy it, cut it,
  // paste it into another session or reload, the picture comes along. sent before the upload is done
  // or without a connection, it goes along from this tab as '[Image #n]' like before
  Future<void> addImage(String mime, Uint8List bytes) async {
    if (!mounted) return;
    final n = nextTag();
    images[n] = (mime, bytes);
    putTag('[Image #$n] ');
    try {
      final r = await store.req('POST', '/api/images', await shrink(mime, bytes));
      final old = '[Image #$n]', neu = '[Image: ${r['name']}]';
      imgOk['${r['name']}'] = true;
      final at = input.text.indexOf(old);
      // gone or replaced by another picture in the meantime: leave it
      if (!mounted || at < 0 || !identical(images[n]?.$2, bytes)) return;
      final sel = input.selection, d = neu.length - old.length;
      int move(int o) => o >= at + old.length ? o + d : (o > at ? at + neu.length : o);
      input.value = TextEditingValue(
        text: input.text.replaceRange(at, at + old.length, neu),
        selection: sel.isValid ? TextSelection(baseOffset: move(sel.baseOffset), extentOffset: move(sel.extentOffset)) : sel,
      );
      images.remove(n);
    } catch (_) {}
  }

  void addFile(String name, Uint8List bytes) {
    if (!mounted) return;
    final n = nextTag();
    files[n] = (name, bytes);
    final tag = '[File #$n: $name] ';
    final sel = input.selection;
    final at = sel.isValid ? sel.start : input.text.length;
    final end = sel.isValid ? sel.end : input.text.length;
    input.value = TextEditingValue(text: input.text.replaceRange(at, end, tag), selection: TextSelection.collapsed(offset: at + tag.length));
    focus.requestFocus();
  }

  // --- phone toolbar, paste takes a clipboard image when there is one
  Widget phoneMenu(EditableTextState st) {
    if (!native.hasNative || !clipImg) return AdaptiveTextSelectionToolbar.editableText(editableTextState: st);
    Future<void> pasteImg() async {
      st.hideToolbar();
      final i = await native.clipImage();
      if (i != null) addImage(i.$1, i.$2);
    }

    final items = [for (final it in st.contextMenuButtonItems) if (it.type != ContextMenuButtonType.paste) it];
    items.add(ContextMenuButtonItem(type: ContextMenuButtonType.paste, onPressed: pasteImg));
    return AdaptiveTextSelectionToolbar.buttonItems(anchors: st.contextMenuAnchors, buttonItems: items);
  }

  // --- plus button: any file, picked images go as images
  Future<void> attach() async {
    final List<XFile> r;
    try {
      r = await openFiles();
    } catch (e) {
      if (mounted) toast(context, e);
      return;
    }
    for (final f in r) {
      final b = await f.readAsBytes();
      final ext = f.name.contains('.') ? f.name.split('.').last.toLowerCase() : '';
      const img = {'png': 'image/png', 'jpg': 'image/jpeg', 'jpeg': 'image/jpeg', 'gif': 'image/gif', 'webp': 'image/webp'};
      img[ext] != null ? addImage(img[ext]!, b) : addFile(f.name, b);
    }
  }

  // --- keys like in claude code: enter sends, shift+tab switches mode, esc stops
  KeyEventResult key(FocusNode _, KeyEvent e) {
    if (!hardKeys || e is! KeyDownEvent) return KeyEventResult.ignored;
    final s = store.session;
    final k = e.logicalKey;
    final shift = HardwareKeyboard.instance.isShiftPressed;
    final m = matches(input.text);
    if (k == LogicalKeyboardKey.tab && !shift && m.isNotEmpty) {
      pick(m[slashAt(m)], run: false);
      return KeyEventResult.handled;
    }
    // --- arrows walk the slash list while it's open, like claude code
    if ((k == LogicalKeyboardKey.arrowUp || k == LogicalKeyboardKey.arrowDown) && m.isNotEmpty) {
      slashSel.value = (slashAt(m) + (k == LogicalKeyboardKey.arrowDown ? 1 : -1)) % m.length;
      return KeyEventResult.handled;
    }
    final ctrl = HardwareKeyboard.instance.isControlPressed || HardwareKeyboard.instance.isMetaPressed;
    if ((k == LogicalKeyboardKey.enter || k == LogicalKeyboardKey.numpadEnter) && ctrl && s != null) {
      sendAllNow();
      return KeyEventResult.handled;
    }
    if ((k == LogicalKeyboardKey.enter || k == LogicalKeyboardKey.numpadEnter) && !shift) {
      enter();
      return KeyEventResult.handled;
    }
    if (k == LogicalKeyboardKey.tab && shift && s != null) {
      final next = modes[(modes.indexOf('${s['mode']}') + 1) % modes.length];
      run(context, () => store.patch(s['id'], {'mode': next}));
      return KeyEventResult.handled;
    }
    if (k == LogicalKeyboardKey.escape && s?['status'] == 'running') {
      run(context, () => store.interrupt(sid));
      return KeyEventResult.handled;
    }
    // async question open and nothing typed: arrows are meant for the question, not the queue
    if ((k == LogicalKeyboardKey.arrowUp || k == LogicalKeyboardKey.arrowDown) && input.text.isEmpty && asyncAskArrow != null && hist < 0) {
      asyncAskArrow!(k == LogicalKeyboardKey.arrowUp);
      return KeyEventResult.handled;
    }
    // up on the first line: newest queued message comes back to edit, again = the one before
    final q = queued(store.log);
    final sel = input.selection;
    final first = !input.text.substring(0, sel.isValid ? sel.start : 0).contains('\n');
    final last = !input.text.substring(sel.isValid ? sel.end : input.text.length).contains('\n');
    if (k == LogicalKeyboardKey.arrowUp && q.isNotEmpty && first) {
      pull(q.last);
      return KeyEventResult.handled;
    }
    if ((k == LogicalKeyboardKey.arrowUp && first) || (k == LogicalKeyboardKey.arrowDown && last && hist >= 0)) {
      return browse(k == LogicalKeyboardKey.arrowUp ? 1 : -1) ? KeyEventResult.handled : KeyEventResult.ignored;
    }
    return KeyEventResult.ignored;
  }

  // --- history like claude code: up = own earlier messages of this session, down = back to the draft
  int hist = -1;
  String histDraft = '', histShown = '', histSid = '';

  bool browse(int step) {
    if (hist >= 0 && (input.text != histShown || histSid != sid)) hist = -1;
    // own text in the box (typed or pulled back from the queue) is never swapped for an old message
    if (hist < 0 && input.text.trim().isNotEmpty) return false;
    final past = <String>[];
    // same as the transcript shows: queued ones once claude took them, no async relays
    for (final it in items(store.log)) {
      final e = it.ev;
      final t = '${e['text'] ?? ''}';
      if (e['t'] != 'user' || t.isEmpty) continue;
      if (past.isEmpty || past.last != t) past.add(t);
    }
    final next = hist + step;
    if (next >= past.length || (next < 0 && hist < 0)) return false;
    if (hist < 0) histDraft = input.text;
    hist = next;
    histSid = sid;
    final t = hist < 0 ? histDraft : past[past.length - 1 - hist];
    histShown = t;
    input.value = TextEditingValue(text: t, selection: TextSelection.collapsed(offset: t.length));
    return true;
  }

  // --- long press on a queued message: send it after the 5h limit resets
  void holdMenu(J q) {
    final n = (q['n'] as num?)?.toInt();
    if (n == null) return;
    sheet(
      context,
      (ctx) => SafeArea(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          ListTile(
            dense: true,
            title: Text('send now', style: ts(ctx)),
            onTap: () {
              Navigator.pop(ctx);
              run(context, () => store.sendNow(sid, n));
            },
          ),
          ListTile(
            dense: true,
            title: Text('at reset', style: ts(ctx)),
            onTap: () {
              Navigator.pop(ctx);
              run(context, () => store.hold(sid, n));
            },
          ),
          ListTile(
            dense: true,
            title: Text('edit', style: ts(ctx)),
            onTap: () {
              Navigator.pop(ctx);
              pull(q);
            },
          ),
        ]),
      ),
    );
  }

  Future<void> unhold(int i) async {
    final t = await store.unhold(sid, i);
    if (!mounted) return;
    if (t == null) return toast(context, 'already sent');
    input.value = TextEditingValue(text: input.text.isEmpty ? t : '$t\n${input.text}', selection: TextSelection.collapsed(offset: t.length));
    focus.requestFocus();
  }

  // --- withdrawn from claude first, so it can't go out while you edit it
  bool pulling = false;
  Future<void> pull(J q) async {
    final n = (q['n'] as num?)?.toInt();
    if (pulling || n == null) return;
    pulling = true;
    try {
      final t = await store.unqueue(sid, n);
      if (!mounted) return;
      if (t == null) {
        toast(context, 'already sent');
        return;
      }
      input.value = TextEditingValue(text: input.text.isEmpty ? t : '$t\n${input.text}', selection: TextSelection.collapsed(offset: t.length));
      focus.requestFocus();
    } catch (e) {
      if (mounted) toast(context, e);
    } finally {
      pulling = false;
    }
  }

  void _streamed() => setState(() {});

  @override
  void dispose() {
    store.streamed.removeListener(_streamed);
    unlisten();
    life.dispose();
    usagePoll.cancel();
    unfocusHook();
    draftTimer?.cancel();
    store.saveDraft(sid, input.text);
    focus.dispose();
    input.dispose();
    scroll.removeListener(_scrolled);
    scroll.dispose();
    far.dispose();
    slashSel.dispose();
    super.dispose();
  }

  @override
  void initState() {
    super.initState();
    scroll.addListener(_scrolled);
    store.streamed.addListener(_streamed);
    if (store.events[sid] == null) store.loadEvents(sid).catchError(quiet);
    unlisten = paste.listenImages(addImage, addFile);
    // pasted images don't survive a reload, their placeholders go too
    input.text = store.draft(sid).replaceAll(RegExp(r'\[(Image #\d+|File #\d+: [^\]]*)\] ?'), '');
    input.addListener(() {
      if (input.text != slashText) {
        slashText = input.text;
        slashSel.value = 0;
      }
      draftTimer?.cancel();
      draftTimer = Timer(const Duration(milliseconds: 400), () => store.saveDraft(sid, input.text));
    });
    // focus lost while the window is still active = you clicked elsewhere in the app
    focus.addListener(() {
      if (focus.hasFocus) {
        hadFocus = true;
        checkClip();
      } else {
        Future.delayed(const Duration(milliseconds: 150), () {
          if (mounted && windowFocused() && !focus.hasFocus) hadFocus = false;
        });
      }
    });
    void back() {
      if (hadFocus && mounted && !focus.hasFocus) focus.requestFocus();
    }
    life = AppLifecycleListener(onResume: () {
      back();
      checkClip();
    });
    usagePoll = Timer.periodic(const Duration(seconds: 10), (_) {
      if (WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed) store.fetchUsage();
    });
    unfocusHook = onWindowFocus(() => Future.delayed(const Duration(milliseconds: 50), back));
  }


  // --- fixed choices from the hint, like the pickers in claude code ('[red|blue]', '<low|high>')
  static List<String> options(J c) {
    if (c['name'] == 'model') return slashModels;
    final h = '${c['argumentHint'] ?? ''}'.trim().replaceAll(RegExp(r'^[\[<]|[\]>]$'), '');
    final p = h.split('|').map((x) => x.trim()).toList();
    return p.length > 1 && p.every((x) => RegExp(r'^[\w.-]+$').hasMatch(x)) ? p : const [];
  }

  J? command(String name) => store.cmds[store.current]?.where((c) => c['name'] == name || ((c['aliases'] as List?) ?? []).contains(name)).firstOrNull;

  // --- slash commands: '/' + letters, name matches first, then description; '/cmd ' lists its choices
  List<J> matches(String t) {
    if (!t.startsWith('/')) return const [];
    final sid = store.current;
    if (sid == null) return const [];
    final all = store.cmds[sid];
    if (all == null) {
      store.loadCmds(sid);
      return const [];
    }
    final arg = RegExp(r'^/(\S+) (\S*)$').firstMatch(t);
    if (arg != null) {
      final c = command(arg[1]!);
      if (c == null) return const [];
      final a = arg[2]!.toLowerCase();
      return [for (final o in options(c)) if (o.toLowerCase().startsWith(a)) {'name': '${c['name']} $o', 'opt': o}];
    }
    if (t.contains(RegExp(r'\s'))) return const [];
    final q = t.substring(1).toLowerCase();
    bool name(J c) => '${c['name']}'.toLowerCase().contains(q) || ((c['aliases'] as List?) ?? []).any((a) => '$a'.toLowerCase().contains(q));
    int rank(J c) => '${c['name']}'.toLowerCase().startsWith(q) ? 0 : 1;
    final hit = all.where(name).toList()..sort((a, b) => rank(a) - rank(b));
    return [...hit, ...all.where((c) => !name(c) && '${c['description']}'.toLowerCase().contains(q))];
  }

  // marked row of the slash list, back to the top when the text changes
  final slashSel = ValueNotifier(0);
  String slashText = '';
  int slashShown = 0;
  int slashAt(List<J> m) => slashSel.value.clamp(0, max(0, m.length - 1));
  final slashKey = GlobalKey();

  static bool bare(J c) => c['opt'] != null || ('${c['argumentHint'] ?? ''}'.isEmpty && options(c).isEmpty);

  // --- fill in the command (its choices show up next), run = send right away
  void pick(J c, {bool run = false}) {
    final t = c['opt'] != null ? '/${c['name']}' : '/${c['name']} ';
    input.value = TextEditingValue(text: t, selection: TextSelection.collapsed(offset: t.length));
    focus.requestFocus();
    if (run) submit();
  }

  // --- enter like the terminal: known '/cmd' runs as is, otherwise first suggestion
  void enter() {
    final t = input.text;
    final m = matches(t);
    final typed = RegExp(r'^/(\S+)( ?)$').firstMatch(t);
    final known = typed == null ? null : command(typed[1]!);
    // --- '/model' alone only prints usage headless, claude code opens a picker -> show the choices
    if (known != null && typed![2]!.isEmpty && known['name'] != 'color' && options(known).isNotEmpty) return pick(known);
    if (m.isEmpty || known != null) {
      submit();
      return;
    }
    // --- several hits: only fill in the top one, never launch something unseen. picked with arrows = seen
    final at = slashAt(m);
    pick(m[at], run: (m.length == 1 || at > 0) && bare(m[at]));
  }

  Widget slashList(BuildContext context) => ListenableBuilder(
        listenable: Listenable.merge([input, store, slashSel]),
        builder: (context, _) {
          final m = matches(input.text);
          if (m.isEmpty) return const SizedBox.shrink();
          final c = col(context);
          final at = slashAt(m);
          // marked row scrolled into view when the arrows moved it
          if (slashSel.value != slashShown) {
            slashShown = slashSel.value;
            WidgetsBinding.instance.addPostFrameCallback((_) {
              final x = slashKey.currentContext;
              if (x == null || !x.mounted) return;
              Scrollable.ensureVisible(x, alignmentPolicy: ScrollPositionAlignmentPolicy.keepVisibleAtEnd);
              Scrollable.ensureVisible(x, alignmentPolicy: ScrollPositionAlignmentPolicy.keepVisibleAtStart);
            });
          }
          return Container(
            margin: const EdgeInsets.fromLTRB(10, 0, 10, 6),
            constraints: const BoxConstraints(maxHeight: 264),
            decoration: BoxDecoration(color: c.panel, border: Border.all(color: c.border), borderRadius: BorderRadius.circular(8)),
            child: SingleChildScrollView(
              padding: const EdgeInsets.symmetric(vertical: 4),
              child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                for (var i = 0; i < m.length; i++)
                  InkWell(
                    key: i == at ? slashKey : null,
                    onTap: () => pick(m[i], run: m[i]['opt'] != null),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
                      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                        Text.rich(TextSpan(children: [
                          TextSpan(text: i == at ? '❯ ' : '  ', style: ts(context, color: c.muted)),
                          TextSpan(text: '/${m[i]['name']}', style: ts(context, w: FontWeight.w700)),
                          if ('${m[i]['argumentHint'] ?? ''}'.isNotEmpty) TextSpan(text: ' ${m[i]['argumentHint']}', style: ts(context, color: c.muted)),
                        ])),
                        if ('${m[i]['description'] ?? ''}'.isNotEmpty)
                          Text('${m[i]['description']}', style: ts(context, color: c.muted, size: 12.5), maxLines: 2, overflow: TextOverflow.ellipsis),
                      ]),
                    ),
                  ),
              ]),
            ),
          );
        },
      );

  // --- ctrl+enter: typed text joins the queue, then claude stops and takes everything queued
  Future<void> sendAllNow() async {
    final had = input.text.trim().isNotEmpty;
    if (store.session?['status'] == 'idle') {
      await submit();
      return;
    }
    // rejected = nothing new queued, don't break claude's turn for it
    if (!await submit()) return;
    if (!had && queued(store.log).isEmpty) return;
    if (mounted) await run(context, () => store.sendNow(sid, null));
  }

  // --- false = central rejected it, the text is back in the prompt
  Future<bool> submit() async {
    final t = input.text.trim();
    final used = images.entries.where((e) => t.contains('[Image #${e.key}]')).toList();
    final att = files.entries.where((e) => t.contains('[File #${e.key}: ')).toList();
    if (t.isEmpty) return true;
    input.clear();
    store.saveDraft(sid, '');
    images.clear();
    files.clear();
    // --- rejected by central: text + images back into an empty prompt, not lost
    Future<bool> attempt(Future<void> Function() f) async {
      try {
        await f();
        return true;
      } catch (e) {
        if (!mounted) return false;
        if (input.text.trim().isEmpty) {
          images.addEntries(used);
          files.addEntries(att);
          input.value = TextEditingValue(text: t, selection: TextSelection.collapsed(offset: t.length));
        }
        toast(context, e);
        return false;
      }
    }

    // --- '/model x' mid-turn would wait in claude's queue, set_model switches now
    final model = RegExp(r'^/model (\S+)$').firstMatch(t);
    // --- local models (gemma4:12b) need a new claude process at another endpoint, only central can do that
    if (model != null && (model[1]!.contains(':') || '${store.session?['model']}'.contains(':'))) {
      return attempt(() => store.patch(sid, {'model': model[1]}));
    }
    if (model != null && store.session?['status'] != 'idle' && store.online) {
      return attempt(() async {
        try {
          await store.patch(sid, {'model': model[1]});
        } catch (_) {
          await store.send(sid, t);
        }
      });
    }
    if (used.isEmpty && att.isEmpty) return attempt(() => store.send(sid, t));
    // --- pictures still in this tab are numbered 1..k in the order they are sent. central numbers the
    // stored ones ('[Image: name]') after them, so a mix of both can't end up with the same number twice
    final order = {for (var i = 0; i < used.length; i++) used[i].key: i + 1};
    final text = t.replaceAllMapped(RegExp(r'\[Image #(\d+)\]'), (m) => order[int.parse(m[1]!)] == null ? m[0]! : '[Image #${order[int.parse(m[1]!)]}]');
    return attempt(() async {
      final out = <J>[for (final e in used) await shrink(e.value.$1, e.value.$2)];
      final fl = <J>[for (final e in att) {'name': e.value.$1, 'data': base64Encode(e.value.$2)}];
      await store.send(sid, text, images: out, files: fl);
    });
  }

  final scroll = KeepController();
  String lastSig = '';

  // --- reading further up -> button to jump back down
  final far = ValueNotifier(false);
  void _scrolled() => far.value = scroll.hasClients && scroll.position.pixels > 400;
  void toBottom() {
    if (!scroll.hasClients) return;
    // far up: jump, an animation over thousands of estimated pixels stutters
    scroll.position.pixels > 3000 ? scroll.jumpTo(0) : scroll.animateTo(0, duration: const Duration(milliseconds: 250), curve: Curves.easeOut);
  }

  // --- transcript rows newest first, only rebuilt when the log grows or gets replaced
  List<J>? _log;
  int _len = -1;
  List<Object> _rows = const [];
  Map<Object, int> rowAt = const {};
  List<Object> rows() {
    final log = store.log;
    if (!identical(log, _log) || log.length != _len) {
      _log = log;
      _len = log.length;
      _rows = agentRuns(fold(items(log))).reversed.toList();
      rowAt = {for (final (i, r) in _rows.indexed) r is Group ? 'g${r.n}' : r is Agents ? 'a${r.n}' : (r as Item).ev['n']: i};
    }
    return _rows;
  }

  @override
  Widget build(BuildContext context) {
    final c = col(context);
    final s = store.session!;
    final list = rows();
    final delta = store.deltas[s['id']];
    final busy = s['status'] == 'running';
    // new rows or more streamed text since the last build, and the reader is not at the bottom: hold their place
    final sig = '${list.length}:${delta?.length ?? 0}:$busy:${queued(store.log).length}';
    if (sig != lastSig && scroll.hasClients && scroll.position.pixels > 24) (scroll.position as KeepPosition).stay();
    lastSig = sig;
    return narrow(max: 920, Column(children: [
      Expanded(
        child: Stack(children: [
          SelectionArea(
          contextMenuBuilder: (ctx, st) => appMenu(ctx, st.contextMenuButtonItems, st.contextMenuAnchors, () => AdaptiveTextSelectionToolbar.selectableRegion(selectableRegionState: st)),
          // no scrollbar: in a lazy list its size is only an estimate, it jumped and drifted away from the mouse
          child: ScrollConfiguration(
            behavior: ScrollConfiguration.of(context).copyWith(scrollbars: false),
            child: ListView.builder(
            controller: scroll,
            reverse: true,
            padding: const EdgeInsets.fromLTRB(12, 12, 12, 8),
            itemCount: list.length + 1,
            itemBuilder: (ctx, i) {
              if (i == 0) {
                return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  if (delta != null && delta.isNotEmpty) Bullet(color: c.text, child: Md(delta)),
                  if (busy)
                    Padding(
                      padding: const EdgeInsets.only(top: 6, bottom: 2),
                      child: Row(children: [
                        Expanded(child: _Working(seed: '${s['id']}${store.log.where((e) => e['t'] == 'done').length}', since: turnStart(store.log))),
                        InkWell(onTap: () => run(context, () => store.interrupt(sid)), child: Padding(padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10), child: Text('stop', style: ts(ctx, color: c.danger)))),
                      ]),
                    ),
                  for (final (i, q) in queued(store.log).indexed)
                    Container(
                      margin: EdgeInsets.only(top: i == 0 ? 12 : 6),
                      padding: const EdgeInsets.fromLTRB(8, 0, 0, 0),
                      decoration: BoxDecoration(border: Border.all(color: c.border), borderRadius: BorderRadius.circular(6)),
                      child: Row(children: [
                        Expanded(
                          child: InkWell(
                            onTap: () => pull(q),
                            onLongPress: () => holdMenu(q),
                            child: Padding(padding: const EdgeInsets.symmetric(vertical: 6), child: Text('> ${q['text']}', style: ts(ctx, color: c.muted), maxLines: 3, overflow: TextOverflow.ellipsis)),
                          ),
                        ),
                        if (i == 0)
                          InkWell(
                            borderRadius: BorderRadius.circular(6),
                            onTap: () => run(context, () => store.sendNow(sid, (q['n'] as num?)?.toInt())),
                            child: ConstrainedBox(
                              constraints: const BoxConstraints(minHeight: 44),
                              child: Padding(padding: const EdgeInsets.symmetric(horizontal: 12), child: Center(widthFactor: 1, child: Text('send now', style: ts(ctx, color: c.accent, size: 12.5)))),
                            ),
                          )
                        else
                          Padding(padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6), child: Text('queued', style: ts(ctx, color: c.muted, size: 12.5))),
                      ]),
                    ),
                  for (final o in store.outbox.where((o) => o['sid'] == s['id']))
                    Container(
                      margin: const EdgeInsets.only(top: 6),
                      padding: const EdgeInsets.fromLTRB(8, 0, 0, 0),
                      decoration: BoxDecoration(border: Border.all(color: c.border), borderRadius: BorderRadius.circular(6)),
                      child: Row(children: [
                        Expanded(child: Padding(padding: const EdgeInsets.symmetric(vertical: 6), child: Text('> ${o['text']}', style: ts(ctx, color: c.muted), maxLines: 3, overflow: TextOverflow.ellipsis))),
                        Text('offline', style: ts(ctx, color: c.warn, size: 12.5)),
                        InkWell(
                          borderRadius: BorderRadius.circular(6),
                          onTap: () => store.dropOutbox(o),
                          child: ConstrainedBox(constraints: const BoxConstraints(minHeight: 44, minWidth: 44), child: Icon(Icons.close, size: 16, color: c.muted)),
                        ),
                      ]),
                    ),
                  if (s['resume'] is Map)
                    Container(
                      margin: const EdgeInsets.only(top: 6),
                      padding: const EdgeInsets.fromLTRB(8, 6, 12, 6),
                      decoration: BoxDecoration(border: Border.all(color: c.border), borderRadius: BorderRadius.circular(6)),
                      child: Row(children: [
                        Expanded(child: Text(s['resume']['net'] == true ? '> continue — the connection is back' : '> continue — the usage limit has reset', style: ts(ctx, color: c.muted), maxLines: 1, overflow: TextOverflow.ellipsis)),
                        const SizedBox(width: 10),
                        Text(resumeAt(s['resume']), style: ts(ctx, color: c.muted, size: 12.5)),
                      ]),
                    ),
                  for (final (i, h) in jlist(s['held']).indexed)
                    Container(
                      margin: const EdgeInsets.only(top: 6),
                      padding: const EdgeInsets.fromLTRB(8, 0, 12, 0),
                      decoration: BoxDecoration(border: Border.all(color: c.border), borderRadius: BorderRadius.circular(6)),
                      child: Row(children: [
                        Expanded(
                          child: InkWell(
                            onTap: () => run(context, () => unhold(i)),
                            child: Padding(padding: const EdgeInsets.symmetric(vertical: 6), child: Text('> ${h['text']}', style: ts(ctx, color: c.muted), maxLines: 3, overflow: TextOverflow.ellipsis)),
                          ),
                        ),
                        const SizedBox(width: 10),
                        Text(resumeAt(h), style: ts(ctx, color: c.muted, size: 12.5)),
                      ]),
                    ),
                  if ((s['asks'] as List? ?? []).isNotEmpty)
                    AskBox(
                      {
                        'tool': 'AskUserQuestion',
                        'aids': [for (final a in s['asks'] as List) a['aid']],
                        'input': {
                          'questions': [
                            for (final a in s['asks'] as List)
                              for (final q in jlist(a['questions'])) {...q, '_aid': a['aid']},
                          ],
                        },
                      },
                      key: ValueKey('aq${(s['asks'] as List).map((a) => a['aid']).join(',')}'),
                    ),
                ]);
              }
              final r = list[i - 1];
              return r is Group
                  ? GroupView(r, folds.putIfAbsent(sid, () => {}), key: ValueKey('g${r.n}'))
                  : r is Agents
                      ? AgentsView(r, key: ValueKey('a${r.n}'))
                      : ItemView(r as Item, key: ValueKey(r.ev['n']));
            },
            findChildIndexCallback: (k) {
              final i = k is ValueKey ? rowAt[k.value] : null;
              return i == null ? null : i + 1;
            },
          ),
          ),
          ),
          Positioned(
            right: 12,
            bottom: 10,
            child: ValueListenableBuilder<bool>(
              valueListenable: far,
              builder: (ctx, on, _) => !on
                  ? const SizedBox.shrink()
                  : Material(
                      color: c.panel,
                      shape: CircleBorder(side: BorderSide(color: c.border)),
                      child: InkWell(
                        customBorder: const CircleBorder(),
                        onTap: toBottom,
                        child: SizedBox(width: 40, height: 40, child: Icon(Icons.arrow_downward, size: 18, color: c.text)),
                      ),
                    ),
            ),
          ),
        ]),
      ),
      slashList(context),
      // prompt box
      Container(
        margin: const EdgeInsets.fromLTRB(10, 0, 10, 0),
        decoration: BoxDecoration(border: Border.all(color: c.muted), borderRadius: BorderRadius.circular(8)),
        child: Row(crossAxisAlignment: CrossAxisAlignment.end, children: [
          Padding(padding: const EdgeInsets.fromLTRB(10, 0, 0, 11), child: Text('>', style: ts(context, color: c.muted))),
          Expanded(
            child: TextField(
              controller: input,
              contextMenuBuilder: (ctx, st) => appMenu(ctx, st.contextMenuButtonItems, st.contextMenuAnchors, () => phoneMenu(st)),
              focusNode: focus,
              autofocus: hardKeys,
              minLines: 1,
              maxLines: 6,
              style: ts(context),
              cursorColor: c.text,
              textInputAction: TextInputAction.newline,
              contentInsertionConfiguration: ContentInsertionConfiguration(
                allowedMimeTypes: const ['image/png', 'image/jpeg', 'image/gif', 'image/webp'],
                onContentInserted: (k) {
                  if (k.data != null) addImage(k.mimeType, k.data!);
                },
              ),
              decoration: const InputDecoration(filled: false, border: InputBorder.none, enabledBorder: InputBorder.none, focusedBorder: InputBorder.none, contentPadding: EdgeInsets.symmetric(horizontal: 8, vertical: 11)),
            ),
          ),
          IconButton(onPressed: attach, icon: const Icon(Icons.add, size: 20), color: c.muted, visualDensity: VisualDensity.compact),
          IconButton(onPressed: enter, icon: const Icon(Icons.subdirectory_arrow_left, size: 20), color: c.text, visualDensity: VisualDensity.compact),
        ]),
      ),
      // status line: mode left, running agents, model right
      SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(6, 0, 6, 2),
          child: Column(mainAxisSize: MainAxisSize.min, children: [
           Row(children: [
            InkWell(
              onTap: () => pickMode(context, s),
              child: Padding(padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 9), child: Text(modeLabel(s['mode']), style: ts(context, color: modeColor(context, s['mode']), size: 12.5))),
            ),
            if (jlist(s['agents']).where((a) => a['status'] == 'running').length case final n when n > 0)
              InkWell(
                onTap: () => agentsSheet(context),
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 9),
                  child: Text('$n ${n == 1 ? 'agent' : 'agents'}', style: ts(context, color: c.accent, size: 12.5)),
                ),
              ),
            const Spacer(),
            // context fill only once it matters (time for /clear or a compact soon)
            if ((s['ctx'] as num? ?? 0) >= 60)
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 9),
                child: Text('context ${(s['ctx'] as num).round()}%', style: ts(context, color: (s['ctx'] as num) >= 85 ? c.warn : c.muted, size: 12.5)),
              ),
            InkWell(
              onTap: () => pickModel(context, s),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 9),
                child: Text(shortModel(s['model']), style: ts(context, color: c.muted, size: 12.5)),
              ),
            ),
           ]),
           agentStrip(context),
          ]),
        ),
      ),
    ]));
  }
}

// --- big images down to 1568 px long side as png, like claude wants them
Future<J> shrink(String mime, Uint8List b) async {
  const edge = 1568;
  try {
    final probe = await ui.instantiateImageCodec(b);
    final f = await probe.getNextFrame();
    final (w, h) = (f.image.width, f.image.height);
    f.image.dispose();
    if (max(w, h) > edge || b.length > 3500000) {
      final k = min(1.0, edge / max(w, h));
      final codec = await ui.instantiateImageCodec(b, targetWidth: max(1, (w * k).round()), targetHeight: max(1, (h * k).round()));
      final img = (await codec.getNextFrame()).image;
      final png = await img.toByteData(format: ui.ImageByteFormat.png);
      img.dispose();
      if (png != null) return {'media_type': 'image/png', 'data': base64Encode(png.buffer.asUint8List())};
    }
  } catch (_) {}
  return {'media_type': mime, 'data': base64Encode(b)};
}

// --- auto "continue" after the usage limit: ↻ + local reset time (⏱ is not in UiSymbols)
String resumeAt(Object? r) {
  final at = (r is Map ? r['at'] as num? : null)?.toInt() ?? 0;
  if (at <= 0) return '↻';
  final d = DateTime.fromMillisecondsSinceEpoch(at);
  return '↻ ${hm(d)}';
}

String shortModel(String? m) {
  if (m == null || m.isEmpty) return 'default';
  final p = m.replaceFirst('claude-', '').split('-');
  return p.length > 1 ? '${p[0]} ${p.skip(1).join('.')}' : m;
}

void pickMode(BuildContext context, J s) => sheet(
      context,
      (ctx) => SafeArea(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          for (final m in modes)
            ListTile(
              dense: true,
              title: Text(modeLabel(m), style: ts(ctx, color: modeColor(ctx, m))),
              trailing: s['mode'] == m ? Icon(Icons.check, size: 18, color: col(ctx).text) : null,
              onTap: () {
                Navigator.pop(ctx);
                run(context, () => store.patch(s['id'], {'mode': m}));
              },
            ),
        ]),
      ),
    );

void pickModel(BuildContext context, J s) => sheet(
      context,
      (ctx) => SafeArea(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          for (final m in models)
            ListTile(
              dense: true,
              title: Text(m.isEmpty ? 'default' : m, style: ts(ctx)),
              trailing: (m.isNotEmpty && '${s['model']}'.contains(m)) ? Icon(Icons.check, size: 18, color: col(ctx).text) : null,
              onTap: () {
                Navigator.pop(ctx);
                run(context, () => store.patch(s['id'], {'model': m.isEmpty ? 'default' : m}));
              },
            ),
        ]),
      ),
    );

// --- start of the running turn: last user message claude picked up
int turnStart(List<J> evs) {
  for (final e in evs.reversed) {
    if (e['t'] == 'dequeue' || (e['t'] == 'user' && e['queued'] != true)) return (e['ts'] as num? ?? 0).toInt();
  }
  return DateTime.now().millisecondsSinceEpoch;
}

const verbs = [
  'Accomplishing', 'Actualizing', 'Baking', 'Befuddling', 'Booping', 'Brewing', 'Calculating', 'Cerebrating', 'Channelling', 'Churning', 'Clauding', 'Coalescing',
  'Cogitating', 'Computing', 'Concocting', 'Conjuring', 'Considering', 'Contemplating', 'Cooking', 'Crafting', 'Crunching', 'Deciphering', 'Deliberating',
  'Discombobulating', 'Elucidating', 'Enchanting', 'Envisioning', 'Finagling', 'Flibbertigibbeting', 'Forging', 'Frolicking', 'Generating', 'Germinating',
  'Hatching', 'Herding', 'Honking', 'Hustling', 'Ideating', 'Imagining', 'Incubating', 'Inferring', 'Jiving', 'Manifesting', 'Marinating', 'Meandering',
  'Moseying', 'Mulling', 'Musing', 'Mustering', 'Noodling', 'Percolating', 'Perusing', 'Philosophising', 'Pondering', 'Pontificating', 'Processing',
  'Puttering', 'Puzzling', 'Reticulating', 'Ruminating', 'Schlepping', 'Shimmying', 'Shucking', 'Simmering', 'Smooshing', 'Spelunking', 'Spinning',
  'Stewing', 'Synthesizing', 'Thinking', 'Tinkering', 'Transmuting', 'Unfurling', 'Unravelling', 'Vibing', 'Wandering', 'Whirring', 'Wibbling',
  'Wizarding', 'Working', 'Wrangling',
];

// --- claude code style spinner: drawn, so android never swaps in a colour emoji
class _Working extends StatefulWidget {
  final String seed;
  final int since;
  const _Working({required this.seed, required this.since});
  @override
  State<_Working> createState() => _WorkingState();
}

class _WorkingState extends State<_Working> with SingleTickerProviderStateMixin {
  late final a = AnimationController(vsync: this, duration: const Duration(milliseconds: 1200))..repeat();

  @override
  void dispose() {
    a.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = col(context);
    final verb = verbs[widget.seed.hashCode.abs() % verbs.length];
    return AnimatedBuilder(
      animation: a,
      builder: (ctx, _) {
        final secs = ((DateTime.now().millisecondsSinceEpoch - widget.since) / 1000).floor().clamp(0, 1 << 30);
        final t = secs < 60 ? '${secs}s' : '${secs ~/ 60}m ${secs % 60}s';
        return Row(children: [
          SizedBox(width: 18, height: 16, child: CustomPaint(painter: StarPainter(a.value, c.warn))),
          Flexible(child: Text('$verb… ', style: ts(ctx, color: c.warn), overflow: TextOverflow.ellipsis)),
          Text('($t)', style: ts(ctx, color: c.muted, size: 12.5)),
        ]);
      },
    );
  }
}

// --- frames · ✢ ✳ ✶ ✻ ✽ and back: spoke count, length, stroke
class StarPainter extends CustomPainter {
  final double t;
  final Color color;
  StarPainter(this.t, this.color);

  static const frames = [(0, 0.0, 0.0), (4, .55, 1.7), (8, .7, 1.4), (6, .85, 2.0), (8, .9, 1.9), (12, 1.0, 1.6)];

  @override
  void paint(Canvas canvas, Size size) {
    const seq = [0, 1, 2, 3, 4, 5, 5, 4, 3, 2, 1, 0];
    final (n, len, w) = frames[seq[(t * seq.length).floor() % seq.length]];
    final o = Offset(size.height / 2, size.height / 2);
    final r = size.height * .42;
    final p = Paint()
      ..color = color
      ..strokeCap = StrokeCap.round
      ..strokeWidth = w;
    if (n == 0) {
      canvas.drawCircle(o, 1.6, p);
      return;
    }
    for (var i = 0; i < n; i++) {
      final ang = i * 2 * 3.141592653589793 / n - 3.141592653589793 / 2;
      final d = Offset(r * len * cos(ang), r * len * sin(ang));
      canvas.drawLine(o + d * .18, o + d, p);
    }
  }

  @override
  bool shouldRepaint(StarPainter old) => old.t != t || old.color != color;
}

class Bullet extends StatelessWidget {
  final Color color;
  final Widget child;
  const Bullet({super.key, required this.color, required this.child});
  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 5),
        child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [SizedBox(width: 18, child: Text('●', style: ts(context, color: color))), Expanded(child: child)]),
      );
}
