import 'dart:io';

import 'package:tshark_interface/cli/tshark_interface_cli_runner.dart';

Future<void> main(List<String> args) async {
  final runner = TSharkInterfaceCliRunner();
  runner.installSignalHandlers();
  try {
    exitCode = await runner.run(args);
  } finally {
    await runner.disposeSignalHandlers();
  }
}
