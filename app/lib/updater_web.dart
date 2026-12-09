const canSelfUpdate = false;

Future<String> appVersion() async => '';

Future<String> selfUpdate(String repo, String token) async => 'not available in the browser';

const guestApp = bool.fromEnvironment('GUEST');

Future<String> guestUpdate(Future<dynamic> Function(String) get, Future<List<int>> Function(String) bytes) async => 'not available in the browser';
