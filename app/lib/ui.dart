import 'dart:async';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';

import 'store.dart';
import 'theme.dart';

// --- right-click menu (copy/paste/select all) in the app's look, phones keep their own toolbar
// --- danger: labels drawn red (delete and co)
Widget appMenu(BuildContext context, List<ContextMenuButtonItem> items, TextSelectionToolbarAnchors anchors, Widget Function() phone, {Set<String> danger = const {}}) {
  if (!hardKeys || items.isEmpty) return phone();
  final c = col(context);
  return CustomSingleChildLayout(
    delegate: _MenuAt(anchors.primaryAnchor),
    child: Material(
      type: MaterialType.transparency,
      child: Container(
        clipBehavior: Clip.antiAlias,
        padding: const EdgeInsets.symmetric(vertical: 4),
        decoration: BoxDecoration(color: c.panel, border: Border.all(color: c.border), borderRadius: BorderRadius.circular(8)),
        child: IntrinsicWidth(
          child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            for (final it in items)
              InkWell(
                onTap: it.onPressed,
                child: ConstrainedBox(
                  constraints: const BoxConstraints(minWidth: 140),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
                    child: Text(it.label ?? AdaptiveTextSelectionToolbar.getButtonLabel(context, it), style: ts(context, color: danger.contains(it.label) ? c.danger : null)),
                  ),
                ),
              ),
          ]),
        ),
      ),
    ),
  );
}

// --- at the click, flipped above when it would run off the bottom, kept inside the window
class _MenuAt extends SingleChildLayoutDelegate {
  final Offset at;
  _MenuAt(this.at);
  @override
  BoxConstraints getConstraintsForChild(BoxConstraints c) => c.loosen();
  @override
  Offset getPositionForChild(Size s, Size m) {
    const pad = 8.0;
    final y = at.dy + m.height > s.height - pad ? at.dy - m.height : at.dy;
    return Offset(at.dx.clamp(pad, max(pad, s.width - m.width - pad)), y.clamp(pad, max(pad, s.height - m.height - pad)));
  }

  @override
  bool shouldRelayout(_MenuAt o) => o.at != at;
}

void toast(BuildContext c, Object e) => ScaffoldMessenger.of(c)
  ..clearSnackBars()
  ..showSnackBar(SnackBar(content: Text('$e')));

Future<void> run(BuildContext c, Future<void> Function() f) async {
  try {
    await f();
  } catch (e) {
    if (c.mounted) toast(c, e);
  }
}

// --- layout: wide = laptop/pc with the session list docked on the left
// shortest side too, so a phone held sideways stays a phone
bool wide(BuildContext c) {
  final s = MediaQuery.sizeOf(c);
  return s.width >= 900 && s.shortestSide >= 600;
}
bool get hardKeys => defaultTargetPlatform != TargetPlatform.android && defaultTargetPlatform != TargetPlatform.iOS;

Widget narrow(Widget child, {double max = 760}) => _Narrow(max: max, child: child);

// --- centered column, the wheel also scrolls it from the empty sides (the list itself wins over the content)
class _Narrow extends StatelessWidget {
  final double max;
  final Widget child;
  const _Narrow({required this.max, required this.child});

  // --- first vertical scrollable inside = the page's list
  static ScrollableState? _list(BuildContext ctx) {
    ScrollableState? found;
    void visit(Element e) {
      if (found != null) return;
      if (e is StatefulElement && e.state is ScrollableState && axisDirectionToAxis((e.state as ScrollableState).axisDirection) == Axis.vertical) {
        found = e.state as ScrollableState;
        return;
      }
      e.visitChildren(visit);
    }

    ctx.visitChildElements(visit);
    return found;
  }

  @override
  Widget build(BuildContext context) => Listener(
        behavior: HitTestBehavior.translucent,
        onPointerSignal: (e) {
          if (e is! PointerScrollEvent) return;
          GestureBinding.instance.pointerSignalResolver.register(e, (e) {
            final s = _list(context);
            if (s == null || e is! PointerScrollEvent) return;
            final d = e.scrollDelta.dy;
            s.position.pointerScroll(axisDirectionIsReversed(s.axisDirection) ? -d : d);
          });
        },
        child: Align(alignment: Alignment.topCenter, child: ConstrainedBox(constraints: BoxConstraints(maxWidth: max), child: child)),
      );
}

// pages embedded next to the sidebar have no back arrow, so the title needs its own gap
double? barSpacing(BuildContext c) => (ModalRoute.of(c)?.canPop ?? false) ? null : 16;

// --- bottom sheet on the phone, dialog on wide screens
Future<T?> sheet<T>(BuildContext context, WidgetBuilder b, {bool scroll = false}) => wide(context)
    ? showDialog<T>(
        context: context,
        builder: (ctx) => Dialog(child: ConstrainedBox(constraints: const BoxConstraints(maxWidth: 460), child: Padding(padding: const EdgeInsets.symmetric(vertical: 6), child: b(ctx)))),
      )
    : showModalBottomSheet<T>(context: context, isScrollControlled: scroll, builder: b);

String modeLabel(String m) => switch (m) {
      'auto' => '⏵⏵ auto mode on',
      'acceptEdits' => '⏵⏵ accept edits on',
      'plan' => '❚❚ plan mode on',
      _ => '● manual mode',
    };

Color modeColor(BuildContext c, String m) => switch (m) { 'auto' => col(c).warn, 'acceptEdits' => col(c).accent, 'plan' => col(c).ok, _ => col(c).muted };

// --- null = nothing going on: grey row in the list
Color? stateColor(BuildContext c, J s) {
  if ((s['pending'] ?? 0) > 0 || s['status'] == 'waiting' || (s['asks'] as List? ?? const []).isNotEmpty) return col(c).warn;
  if (s['status'] == 'running' || (s['bg'] ?? 0) > 0) return col(c).accent;
  if (s['unseen'] == true) return s['end'] == 'error' ? col(c).danger : col(c).ok;
  return null;
}

Color statusColor(BuildContext c, J s) => stateColor(c, s) ?? col(c).muted;

String ago(int ms) {
  final d = DateTime.now().difference(DateTime.fromMillisecondsSinceEpoch(ms));
  if (d.inSeconds < 60) return 'now';
  if (d.inMinutes < 60) return '${d.inMinutes}m';
  if (d.inHours < 24) return '${d.inHours}h';
  return '${d.inDays}d';
}

Widget uiBtn(BuildContext c, String label, VoidCallback? onTap, {Color? color, bool primary = false}) {
  final k = col(c);
  return InkWell(
    onTap: onTap,
    child: Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
      alignment: Alignment.center,
      decoration: BoxDecoration(color: primary ? k.text : k.panel, border: Border.all(color: primary ? k.text : k.border), borderRadius: BorderRadius.circular(8)),
      child: Text(label, style: ts(c, color: primary ? k.bg : (color ?? k.text))),
    ),
  );
}

// --- one glyph per form, settings and the network map
IconData deviceIcon(String form) => switch (form) { 'phone' => Icons.smartphone_rounded, 'laptop' => Icons.laptop_rounded, 'pc' => Icons.desktop_windows_rounded, _ => Icons.devices_other_rounded };

// --- settings building blocks: grouped cards, rows, confirm
Widget uiLabel(BuildContext c, String t, {String? trail}) => Padding(
      padding: const EdgeInsets.fromLTRB(4, 26, 4, 8),
      child: Row(children: [
        Expanded(child: Text(t.toUpperCase(), style: ts(c, size: 11.5, w: FontWeight.w700, color: col(c).muted).copyWith(letterSpacing: .8))),
        if (trail != null) Text(trail, style: ts(c, size: 11.5, color: col(c).muted)),
      ]),
    );

Widget uiCard(BuildContext c, List<Widget> rows) {
  final k = col(c);
  return Container(
    clipBehavior: Clip.antiAlias,
    decoration: BoxDecoration(color: k.panel, borderRadius: BorderRadius.circular(12)),
    // border on top, rows with their own background (action output) would hide it
    foregroundDecoration: BoxDecoration(border: Border.all(color: k.border), borderRadius: BorderRadius.circular(12)),
    child: Column(children: [
      for (var i = 0; i < rows.length; i++) ...[
        if (i > 0) Divider(height: 1, thickness: 1, color: k.border),
        rows[i],
      ],
    ]),
  );
}

Widget uiRow(BuildContext c, {double minH = 52, double pad = 8, IconData? icon, Color? iconColor, required Widget title, Widget? sub, Widget? trail, VoidCallback? onTap, void Function(Offset?)? onMenu}) {
  final k = col(c);
  return InkWell(
    onTap: onTap,
    onLongPress: onMenu == null ? null : () => onMenu(null),
    onSecondaryTapUp: onMenu == null ? null : (d) => onMenu(d.globalPosition),
    child: ConstrainedBox(
      constraints: BoxConstraints(minHeight: minH),
      child: Padding(
        padding: EdgeInsets.symmetric(horizontal: 14, vertical: pad),
        child: Row(children: [
          if (icon != null) Padding(padding: const EdgeInsets.only(right: 12), child: Icon(icon, size: 19, color: iconColor ?? k.muted)),
          Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [title, if (sub != null) Padding(padding: const EdgeInsets.only(top: 2), child: sub)])),
          if (trail != null) Padding(padding: const EdgeInsets.only(left: 12), child: trail),
        ]),
      ),
    ),
  );
}

Widget uiKv(BuildContext c, String k, String v, {Widget? lead, VoidCallback? onTap, IconData? action}) => uiRow(
      c,
      minH: 46,
      title: Text(k, style: ts(c)),
      onTap: onTap,
      trail: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 230),
        child: Row(mainAxisSize: MainAxisSize.min, children: [
          ?lead,
          Flexible(child: Text(v.isEmpty ? '–' : v, textAlign: TextAlign.right, style: ts(c, color: col(c).muted), overflow: TextOverflow.ellipsis)),
          if (action != null) Padding(padding: const EdgeInsets.only(left: 8), child: Icon(action, size: 15, color: col(c).muted)),
        ]),
      ),
    );

Widget uiDot(Color color) => Container(width: 8, height: 8, margin: const EdgeInsets.only(right: 8), decoration: BoxDecoration(color: color, shape: BoxShape.circle));

Widget uiSpin(BuildContext c) => SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2, color: col(c).muted));

// --- right click: menu in the app's look at the pointer; long press (phone): sheet
Future<void> uiMenu(BuildContext context, Offset? at, List<(String, VoidCallback, bool)> items) async {
  if (hardKeys && at != null) {
    return showGeneralDialog<void>(
      context: context,
      barrierDismissible: true,
      barrierLabel: 'menu',
      barrierColor: Colors.transparent,
      transitionDuration: Duration.zero,
      pageBuilder: (ctx, _, _) => appMenu(
        ctx,
        [
          for (final (l, f, _) in items)
            ContextMenuButtonItem(
                label: l,
                onPressed: () {
                  Navigator.pop(ctx);
                  f();
                }),
        ],
        TextSelectionToolbarAnchors(primaryAnchor: at),
        () => const SizedBox(),
        danger: {for (final (l, _, d) in items) if (d) l},
      ),
    );
  }
  return sheet<void>(
    context,
    (ctx) => SafeArea(
      child: Column(mainAxisSize: MainAxisSize.min, children: [
        for (final (l, f, danger) in items)
          ListTile(
            dense: true,
            title: Text(l, style: ts(ctx, color: danger ? col(ctx).danger : null)),
            onTap: () {
              Navigator.pop(ctx);
              f();
            },
          ),
      ]),
    ),
  );
}

Future<bool> uiConfirm(BuildContext context, String title, String action) async {
  final c = col(context);
  final ok = await showDialog<bool>(
    context: context,
    builder: (d) => AlertDialog(
      title: Text(title, style: ts(d, size: 15, w: FontWeight.w700)),
      actionsPadding: const EdgeInsets.fromLTRB(16, 0, 16, 14),
      actions: [
        TextButton(onPressed: () => Navigator.pop(d, false), child: Text('Cancel', style: ts(d, color: c.muted))),
        TextButton(onPressed: () => Navigator.pop(d, true), child: Text(action, style: ts(d, color: c.danger, w: FontWeight.w700))),
      ],
    ),
  );
  return ok == true;
}

// --- text fields of a dialog, freed when the dialog is really gone (after its closing animation)
class Fields extends StatefulWidget {
  final List<String> init;
  final Widget Function(BuildContext context, List<TextEditingController> t) builder;
  const Fields(this.init, this.builder, {super.key});
  @override
  State<Fields> createState() => _FieldsState();
}

class _FieldsState extends State<Fields> {
  late final t = [for (final s in widget.init) TextEditingController(text: s)];

  @override
  void dispose() {
    for (final c in t) {
      c.dispose();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.builder(context, t);
}
