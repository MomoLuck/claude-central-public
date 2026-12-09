import 'package:central/md.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('paths in inline code', () {
    expect(looksLikePath('src/main.rs'), 'src/main.rs');
    expect(looksLikePath('REPORT.md'), 'REPORT.md');
    expect(looksLikePath('lib/x.dart:42'), 'lib/x.dart');
    expect(looksLikePath('lib/x.dart:42:7'), 'lib/x.dart');
    expect(looksLikePath('/etc/hosts'), '/etc/hosts');
    expect(looksLikePath('https://a.at/x'), null);
    expect(looksLikePath('cargo build'), null);
    expect(looksLikePath('v0.2.17'), null);
    expect(looksLikePath('--release'), null);
    expect(looksLikePath('/'), null);
    expect(looksLikePath('set_model'), null);
  });
}
