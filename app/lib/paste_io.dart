import 'dart:typed_data';

// --- no browser: images come in through the keyboard (content insertion)
void Function() listenImages(void Function(String mime, Uint8List bytes) on, void Function(String name, Uint8List bytes) onFile) => () {};
