import 'dart:js_interop';

import 'package:web/web.dart' as web;

// --- browser notifications, permission is asked on the first click in the tab
void askPermission() {
  if (web.Notification.permission == 'default') web.Notification.requestPermission();
}

void showAlert(String title, String body, String tag, bool Function() here, void Function() onTap) {
  if (web.Notification.permission != 'granted') return;
  if (web.document.hasFocus() && here()) return;
  final n = web.Notification(title, web.NotificationOptions(body: body, tag: tag, icon: 'icons/Icon-192.png'));
  n.onclick = (web.Event _) {
    web.window.focus();
    n.close();
    onTap();
  }.toJS;
}

// --- alt+tab: is the tab the active window, and a hook for when it becomes it again
bool windowFocused() => web.document.hasFocus();

void Function() onWindowFocus(void Function() f) {
  final h = (web.Event _) {
    f();
  }.toJS;
  web.window.addEventListener('focus', h);
  return () => web.window.removeEventListener('focus', h);
}
