import 'package:central/main.dart';
import 'package:flutter_test/flutter_test.dart';

// --- tool runs of finished turns fold, text / answers / the running turn stay
void main() {
  test('fold', () {
    var n = 0;
    Map<String, Object?> ev(String t, [Map<String, Object?> more = const {}]) => {'n': n++, 't': t, 'ts': 0, ...more};
    final evs = [
      ev('user', {'text': 'go'}),
      ev('tool', {'id': 'a', 'name': 'Bash', 'input': {}}),
      ev('result', {'id': 'a', 'ok': true, 'text': 'x'}),
      ev('ask', {'rid': 'r1', 'tool': 'Edit'}),
      ev('ask_done', {'rid': 'r1', 'allow': true}),
      ev('tool', {'id': 'b', 'name': 'Edit', 'input': {}}),
      ev('result', {'id': 'b', 'ok': false, 'text': 'no'}),
      ev('tool', {'id': 'c', 'name': 'Bash', 'input': {}}),
      ev('text', {'text': 'mid'}),
      ev('tool', {'id': 'q', 'name': 'AskUserQuestion', 'input': {}}),
      ev('result', {'id': 'q', 'ok': true, 'text': 'answered'}),
      ev('ask', {'rid': 'r2', 'tool': 'Bash'}),
      ev('ask_done', {'rid': 'r2', 'allow': true}),
      ev('done', {'ok': true}),
      ev('user', {'text': 'again'}),
      ev('tool', {'id': 'd', 'name': 'Read', 'input': {}}),
    ];
    final rows = fold(items(evs));
    final g = rows[1] as Group;
    expect(g.tools.length, 3);
    expect(g.items.length, 4);
    expect(g.failed, 1);
    expect(g.names, 'Bash 2  Edit');
    expect(g.n, 1);
    // answered question stays, a lone allowed ask is no group
    expect(rows.whereType<Group>().length, 1);
    expect(rows.whereType<Item>().map((it) => it.ev['t']), ['user', 'text', 'tool', 'ask', 'done', 'user', 'tool']);
    expect(fold(items(evs.sublist(0, 13))).whereType<Group>(), isEmpty);
  });
}
