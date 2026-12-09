import 'dart:io';
import 'dart:typed_data';

import 'package:open_filex/open_filex.dart';
import 'package:path_provider/path_provider.dart';

// --- docx/pdf/... from the session folder -> temp file -> system app
Future<String?> openBytes(String name, Uint8List b) async {
  final d = Directory('${(await getTemporaryDirectory()).path}/files');
  await d.create(recursive: true);
  final f = File('${d.path}/${name.replaceAll(RegExp(r'[/\\]'), '_')}');
  await f.writeAsBytes(b);
  final r = await OpenFilex.open(f.path);
  return r.type == ResultType.done ? null : (r.type == ResultType.noAppToOpen ? 'no app for this file type' : r.message);
}
