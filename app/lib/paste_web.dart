import 'dart:js_interop';
import 'dart:typed_data';

import 'package:web/web.dart' as web;

// --- ctrl+v and drag & drop of images anywhere in the tab
void Function() listenImages(void Function(String mime, Uint8List bytes) on, void Function(String name, Uint8List bytes) onFile) {
  Future<void> take(web.File f) async {
    final b = (await f.arrayBuffer().toDart).toDart.asUint8List();
    const img = ['image/png', 'image/jpeg', 'image/gif', 'image/webp'];
    img.contains(f.type) ? on(f.type, b) : onFile(f.name, b);
  }

  bool files(web.DataTransfer? d) {
    if (d == null) return false;
    for (var i = 0; i < d.types.length; i++) {
      if (d.types[i].toDart == 'Files') return true;
    }
    return false;
  }

  final paste = (web.ClipboardEvent e) {
    final items = e.clipboardData?.items;
    if (items == null) return;
    var hit = false;
    for (var i = 0; i < items.length; i++) {
      final it = items[i];
      if (it.kind == 'file' && it.type.startsWith('image/')) {
        final f = it.getAsFile();
        if (f != null) {
          hit = true;
          take(f);
        }
      }
    }
    if (hit) e.preventDefault();
  }.toJS;
  final over = (web.DragEvent e) {
    if (files(e.dataTransfer)) e.preventDefault();
  }.toJS;
  final drop = (web.DragEvent e) {
    final fl = e.dataTransfer?.files;
    if (fl == null || fl.length == 0) return;
    e.preventDefault();
    for (var i = 0; i < fl.length; i++) {
      final f = fl.item(i);
      if (f != null) take(f);
    }
  }.toJS;
  web.document.addEventListener('paste', paste, true.toJS);
  web.document.addEventListener('dragover', over);
  web.document.addEventListener('drop', drop);
  return () {
    web.document.removeEventListener('paste', paste, true.toJS);
    web.document.removeEventListener('dragover', over);
    web.document.removeEventListener('drop', drop);
  };
}
