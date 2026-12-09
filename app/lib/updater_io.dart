import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:open_filex/open_filex.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path_provider/path_provider.dart';

bool get canSelfUpdate => Platform.isAndroid;

Future<String> appVersion() async => (await PackageInfo.fromPlatform()).version;

// --- apk self update from the github release, opens the system installer
Future<String> selfUpdate(String repo, String token) async {
  if (token.trim().isEmpty) return 'no github token set';
  final current = await appVersion();
  final auth = {'Authorization': 'Bearer ${token.trim()}', 'User-Agent': 'claude-central'};
  final r = await http.get(Uri.parse('https://api.github.com/repos/$repo/releases/latest'), headers: {...auth, 'Accept': 'application/vnd.github+json'});
  if (r.statusCode != 200) return 'check failed (${r.statusCode})';
  final rel = jsonDecode(r.body) as Map<String, dynamic>;
  final tag = '${rel['tag_name'] ?? ''}'.replaceFirst('v', '');
  if (!_newer(tag, current)) return 'up to date ($current)';
  final assets = ((rel['assets'] as List?) ?? []).cast<Map<String, dynamic>>();
  final apk = assets.where((a) => '${a['name']}'.toLowerCase().endsWith('.apk')).firstOrNull;
  if (apk == null) return 'no apk in release $tag';
  final url = '${apk['url']}';
  if (!url.startsWith('https://api.github.com/')) return 'unexpected download url';
  final a = await http.get(Uri.parse(url), headers: {...auth, 'Accept': 'application/octet-stream'});
  if (a.statusCode != 200) return 'download failed (${a.statusCode})';
  final f = File('${(await getTemporaryDirectory()).path}/claude-central-$tag.apk');
  await f.writeAsBytes(a.bodyBytes);
  final res = await OpenFilex.open(f.path, type: 'application/vnd.android.package-archive');
  return res.type == ResultType.done ? 'installing $tag' : 'cannot open installer: ${res.message}';
}

// --- guest app (built with GUEST=true): the apk comes from the guest server itself, no github token.
// compares the build number, the server keeps the newest build of the guest repo
const guestApp = bool.fromEnvironment('GUEST');

Future<String> guestUpdate(Future<dynamic> Function(String) get, Future<List<int>> Function(String) bytes) async {
  final info = await PackageInfo.fromPlatform();
  final r = await get('/api/guest-app') as Map?;
  final code = (r?['code'] as num?)?.toInt() ?? 0;
  if (code <= (int.tryParse(info.buildNumber) ?? 0)) return 'up to date (${info.version})';
  final b = await bytes('/api/guest-app/apk');
  final f = File('${(await getTemporaryDirectory()).path}/claude-central-guest-$code.apk');
  await f.writeAsBytes(b);
  final res = await OpenFilex.open(f.path, type: 'application/vnd.android.package-archive');
  return res.type == ResultType.done ? 'installing build $code' : 'cannot open installer: ${res.message}';
}

bool _newer(String cand, String cur) {
  List<int> p(String s) => s.split('.').map((x) => int.tryParse(x.replaceAll(RegExp(r'[^0-9]'), '')) ?? 0).toList();
  final c = p(cand), o = p(cur);
  for (var i = 0; i < (c.length > o.length ? c.length : o.length); i++) {
    final x = i < c.length ? c[i] : 0, y = i < o.length ? o[i] : 0;
    if (x != y) return x > y;
  }
  return false;
}
