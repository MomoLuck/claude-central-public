import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'app.dart';
import 'native.dart' as native;
import 'routes.dart';

// --- the app's pieces, tests and old imports find everything here
export 'agents.dart';
export 'app.dart';
export 'ask.dart';
export 'item_view.dart';
export 'session_view.dart';
export 'tags.dart';
export 'theme.dart';
export 'transcript.dart';
export 'ui.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  // --- browser: own right-click menus (session actions, copy/paste) instead of the browser's on top
  if (kIsWeb) BrowserContextMenu.disableContextMenu();
  urls.start();
  store.load().then((_) async {
    store.active(now: true);
    WidgetsBinding.instance.addPostFrameCallback((_) => urls.begin());
    final sid = await native.takeSid();
    if (sid != null) openSession(sid);
    autoVpn();
  });
  native.onOpen(openSession);
  store.tapped = openSession;
  AppLifecycleListener(onResume: () {
    store.resume();
    autoVpn();
  });
  HardwareKeyboard.instance.addHandler((_) {
    store.active();
    return false;
  });
  runApp(const CentralApp());
}
