import 'dart:js_interop';
import 'dart:typed_data';

import 'package:web/web.dart' as web;

// --- browser: save as download
Future<String?> openBytes(String name, Uint8List b) async {
  final url = web.URL.createObjectURL(web.Blob([b.toJS].toJS, web.BlobPropertyBag(type: 'application/octet-stream')));
  final a = web.HTMLAnchorElement()
    ..href = url
    ..download = name;
  web.document.body?.append(a);
  a.click();
  a.remove();
  Future.delayed(const Duration(seconds: 30), () => web.URL.revokeObjectURL(url));
  return null;
}
