import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:tshark_interface/services/suite_handoff_service.dart';

void main() {
  late Directory tempDir;
  late File samplePcap;

  setUp(() {
    tempDir = Directory.systemTemp.createTempSync('suite_handoff_test_');
    samplePcap = File(p.join(tempDir.path, 'capture_01.pcapng'))
      ..writeAsBytesSync([0x0a, 0x0d, 0x0d, 0x0a]);
  });

  tearDown(() {
    if (tempDir.existsSync()) {
      tempDir.deleteSync(recursive: true);
    }
  });

  group('SuiteHandoffService', () {
    test('rejects non-pcap file extensions before launching anything', () async {
      final badFile = File(p.join(tempDir.path, 'evil.sh'))
        ..writeAsStringSync('#!/bin/sh\n');
      var launched = false;

      final service = SuiteHandoffService(
        registryBaseDir: tempDir.path,
        ipcSender: (_, _) async => false,
        processStarter: (_, _) async {
          launched = true;
        },
      );

      final result = await service.openCapture(
        SuiteHandoffTarget.packetInspector,
        badFile.path,
      );

      expect(result.success, isFalse);
      expect(result.message, contains('Unsupported capture format'));
      expect(launched, isFalse);
    });

    test('returns graceful error when capture file does not exist', () async {
      final service = SuiteHandoffService(
        registryBaseDir: tempDir.path,
        ipcSender: (_, _) async => false,
        processStarter: (_, _) async {},
      );

      final missingPath = p.join(tempDir.path, 'missing.pcap');
      final result = await service.openCapture(
        SuiteHandoffTarget.socketScout,
        missingPath,
      );

      expect(result.success, isFalse);
      expect(result.message, contains('not found'));
    });

    test('uses loopback IPC port 44106 for running Packet Inspector', () async {
      int? capturedPort;
      String? capturedPath;
      var processStarted = false;

      final service = SuiteHandoffService(
        registryBaseDir: tempDir.path,
        ipcSender: (filePath, port) async {
          capturedPath = filePath;
          capturedPort = port;
          return true;
        },
        processStarter: (_, _) async {
          processStarted = true;
        },
      );

      final result = await service.openCapture(
        SuiteHandoffTarget.packetInspector,
        samplePcap.path,
      );

      expect(result.success, isTrue);
      expect(result.usedIpc, isTrue);
      expect(capturedPort, 44106);
      expect(capturedPath, p.normalize(samplePcap.path));
      expect(processStarted, isFalse);
    });

    test(
      'falls back to installed_apps.json executable with --open-pcap when IPC is unavailable',
      () async {
        final fakeExe = File(p.join(tempDir.path, 'packet_scout'))
          ..writeAsStringSync('bin');
        File(p.join(tempDir.path, 'installed_apps.json')).writeAsStringSync(
          jsonEncode({
            'packet-scout': {
              'app_id': 'packet-scout',
              'version': '1.0.0',
              'install_path': tempDir.path,
              'executable_path': fakeExe.path,
              'installed_at': DateTime.now().toIso8601String(),
            },
          }),
        );

        String? launchedExe;
        List<String>? launchedArgs;

        final service = SuiteHandoffService(
          registryBaseDir: tempDir.path,
          ipcSender: (_, _) async => false,
          processStarter: (exe, args) async {
            launchedExe = exe;
            launchedArgs = args;
          },
        );

        final result = await service.openCapture(
          SuiteHandoffTarget.packetInspector,
          samplePcap.path,
        );

        expect(result.success, isTrue);
        expect(result.usedIpc, isFalse);
        expect(launchedExe, fakeExe.path);
        expect(launchedArgs, ['--open-pcap', p.normalize(samplePcap.path)]);
      },
    );

    test('resolves legacy packet-inspector registry key', () async {
      final fakeExe = File(p.join(tempDir.path, 'packet_inspector'))
        ..writeAsStringSync('bin');
      File(p.join(tempDir.path, 'installed_apps.json')).writeAsStringSync(
        jsonEncode({
          'packet-inspector': {
            'app_id': 'packet-inspector',
            'version': '0.9.0',
            'install_path': tempDir.path,
            'executable_path': fakeExe.path,
            'installed_at': DateTime.now().toIso8601String(),
          },
        }),
      );

      final service = SuiteHandoffService(
        registryBaseDir: tempDir.path,
        ipcSender: (_, _) async => false,
        processStarter: (_, _) async {},
      );

      expect(
        service.resolveExecutablePath(SuiteHandoffTarget.packetInspector),
        fakeExe.path,
      );
    });

    test('launches Socket Scout with --open-pcap from installed_apps.json',
        () async {
      final fakeExe = File(p.join(tempDir.path, 'socket_scout'))
        ..writeAsStringSync('bin');
      File(p.join(tempDir.path, 'installed_apps.json')).writeAsStringSync(
        jsonEncode({
          'socket-scout': {
            'app_id': 'socket-scout',
            'version': '1.0.0',
            'install_path': tempDir.path,
            'executable_path': fakeExe.path,
            'installed_at': DateTime.now().toIso8601String(),
          },
        }),
      );

      String? launchedExe;
      List<String>? launchedArgs;

      final service = SuiteHandoffService(
        registryBaseDir: tempDir.path,
        ipcSender: (_, _) async => false,
        processStarter: (exe, args) async {
          launchedExe = exe;
          launchedArgs = args;
        },
      );

      final result = await service.openCapture(
        SuiteHandoffTarget.socketScout,
        samplePcap.path,
      );

      expect(result.success, isTrue);
      expect(launchedExe, fakeExe.path);
      expect(launchedArgs, ['--open-pcap', p.normalize(samplePcap.path)]);
    });

    test('returns graceful error when target app is not installed', () async {
      final service = SuiteHandoffService(
        registryBaseDir: tempDir.path,
        ipcSender: (_, _) async => false,
        processStarter: (_, _) async {},
      );

      final result = await service.openCapture(
        SuiteHandoffTarget.socketScout,
        samplePcap.path,
      );

      expect(result.success, isFalse);
      expect(result.message, contains('Socket Scout'));
      expect(result.message, contains('not found'));
    });
  });
}
