import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import 'app.dart';
import 'store.dart';
import 'theme.dart';
import 'updater_web.dart' if (dart.library.io) 'updater_io.dart' as up;
import 'ui.dart';

// --- pairing: address + code from `centrald pair`
class PairPage extends StatefulWidget {
  const PairPage({super.key});
  @override
  State<PairPage> createState() => _PairPageState();
}

class _PairPageState extends State<PairPage> {
  late final addr = TextEditingController(text: store.base.isEmpty && up.guestApp ? const String.fromEnvironment('SERVER') : store.base);
  final code = TextEditingController(), name = TextEditingController(text: deviceKind), user = TextEditingController(), pass = TextEditingController();
  bool busy = false, account = up.guestApp;
  String err = '';

  @override
  void dispose() {
    addr.dispose();
    code.dispose();
    name.dispose();
    user.dispose();
    pass.dispose();
    super.dispose();
  }

  Future<void> go() async {
    setState(() {
      busy = true;
      err = '';
    });
    try {
      account ? await store.login(addr.text, user.text, pass.text, name.text) : await store.pair(addr.text, code.text, name.text);
    } catch (e) {
      if (mounted) setState(() => err = '$e');
    }
    if (mounted) setState(() => busy = false);
  }

  @override
  Widget build(BuildContext context) {
    final c = col(context);
    return Scaffold(
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(24),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 360),
              child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                Text('✻ claude-central', style: ts(context, size: 20, w: FontWeight.w700)),
                const SizedBox(height: 24),
                if (!kIsWeb) ...[
                  TextField(controller: addr, style: ts(context), keyboardType: TextInputType.url, autocorrect: false, decoration: const InputDecoration(hintText: 'Server')),
                  const SizedBox(height: 10),
                ],
                if (account) ...[
                  TextField(controller: user, style: ts(context), autocorrect: false, enableSuggestions: false, autofillHints: const [AutofillHints.username], decoration: const InputDecoration(hintText: 'Name')),
                  const SizedBox(height: 10),
                  TextField(controller: pass, style: ts(context), obscureText: true, autocorrect: false, enableSuggestions: false, autofillHints: const [AutofillHints.password], onSubmitted: (_) => go(), decoration: const InputDecoration(hintText: 'Password')),
                ] else
                  TextField(controller: code, style: ts(context), keyboardType: TextInputType.number, maxLength: 6, onSubmitted: (_) => go(), decoration: const InputDecoration(hintText: 'Code', counterText: '')),
                const SizedBox(height: 10),
                TextField(controller: name, style: ts(context), decoration: const InputDecoration(hintText: 'Device name')),
                const SizedBox(height: 16),
                uiBtn(context, busy ? '…' : (account ? 'Log in' : 'Pair'), busy ? null : go, primary: true),
                const SizedBox(height: 6),
                if (!up.guestApp)
                  TextButton(
                  onPressed: busy ? null : () => setState(() {
                    account = !account;
                    err = '';
                  }),
                  child: Text(account ? 'Pair with a code' : 'I have an account', style: ts(context, color: c.muted)),
                ),
                if (err.isNotEmpty) Padding(padding: const EdgeInsets.only(top: 14), child: Text(err, style: ts(context, color: c.danger))),
              ]),
            ),
          ),
        ),
      ),
    );
  }
}
