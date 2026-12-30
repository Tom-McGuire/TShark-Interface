import 'package:flutter/services.dart';

/// UI-layer clipboard utility kept separate from pure-Dart services.
abstract final class ClipboardHelper {
  static Future<void> copy(String text) async {
    await Clipboard.setData(ClipboardData(text: text));
  }
}
