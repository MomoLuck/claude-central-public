import 'package:flutter/widgets.dart';
// --- phone: the native watcher shows notifications
void askPermission() {}

void showAlert(String title, String body, String tag, bool Function() here, void Function() onTap) {}

bool windowFocused() => WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed;

void Function() onWindowFocus(void Function() f) => () {};
