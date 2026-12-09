// --- small time formats used all over the app
String two(int n) => n.toString().padLeft(2, '0');

String hm(DateTime d) => '${two(d.hour)}:${two(d.minute)}';

// --- today just the time, else with the date: 14:02 / 03.12. 14:02
String stamp(int ms) {
  final d = DateTime.fromMillisecondsSinceEpoch(ms), now = DateTime.now();
  return d.year == now.year && d.month == now.month && d.day == now.day ? hm(d) : '${two(d.day)}.${two(d.month)}. ${hm(d)}';
}
