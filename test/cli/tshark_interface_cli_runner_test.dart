import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:network_suite_shared/network_suite_shared_core.dart';
import 'package:path/path.dart' as p;
import 'package:tshark_interface/cli/tshark_interface_cli_runner.dart';
import 'package:tshark_interface/models/capture_config.dart';
import 'package:tshark_interface/models/capture_interface.dart';
import 'package:tshark_interface/models/remote_host.dart';
import 'package:tshark_interface/services/remote_ssh_service.dart';
import 'package:tshark_interface/services/tshark_service.dart';

class _FakeTSharkService extends TSharkService {
  _FakeTSharkService({
    this.foundPath = '/usr/bin/tshark',
    this.permissionResult = const CapturePermissionResult(
      tool: CaptureTool.tshark,
      state: CapturePermissionState.granted,
      summary: 'Capture permissions granted.',
    ),
  });

  final String? foundPath;
  final CapturePermissionResult permissionResult;
  final List<CaptureInterface> fakeInterfaces = const [
    CaptureInterface(
      index: '1',
      name: 'eth0',
      friendlyName: 'Ethernet',
      ipv4Addresses: ['192.168.1.50'],
    ),
    CaptureInterface(
      index: '2',
      name: 'lo',
      friendlyName: 'Loopback',
      ipv4Addresses: ['127.0.0.1'],
    ),
  ];

  CaptureConfig? lastCaptureConfig;
  String? lastExactOutputPath;
  int? lastStoppedPid;

  @override
  Future<String?> findTSharkPath() async => foundPath;

  @override
  Future<String?> getVersion(String tsharkPath) async =>
      'TShark (Wireshark) 4.2.4';

  @override
  Future<CapturePermissionResult> checkCapturePermissions({
    String? binaryPath,
  }) async => permissionResult;

  @override
  Future<List<CaptureInterface>> getInterfaces(String tsharkPath) async =>
      fakeInterfaces;

  @override
  Future<CaptureProcessResult> startCapture({
    required String tsharkPath,
    required CaptureConfig config,
    bool detached = false,
    String? exactOutputPath,
    void Function(int exitCode)? onProcessExit,
  }) async {
    lastCaptureConfig = config;
    lastExactOutputPath = exactOutputPath;

    final outPath = exactOutputPath ??
        p.join(config.outputDirectory, '${config.filePrefix}.pcapng');
    return CaptureProcessResult(
      pid: 4242,
      targetDirectory: p.dirname(outPath),
      targetFilePath: outPath,
      commandLine: '$tsharkPath ${buildArguments(config, outPath).join(' ')}',
      process: null,
    );
  }

  @override
  Future<int> getCaptureSizeBytes(String filePathOrDir) async => 2048;

  @override
  Future<bool> stopCapture(int pid) async {
    lastStoppedPid = pid;
    return true;
  }
}

class _FakeRemoteSshService extends RemoteSshService {
  _FakeRemoteSshService({super.tsharkService});

  RemoteHost? lastHost;
  CaptureConfig? lastConfig;
  String? lastExactRemoteOutputPath;

  @override
  Future<CaptureProcessResult> startRemoteCapture({
    required RemoteHost host,
    required CaptureConfig config,
    String? exactRemoteOutputPath,
  }) async {
    lastHost = host;
    lastConfig = config;
    lastExactRemoteOutputPath = exactRemoteOutputPath;
    final out = exactRemoteOutputPath ?? '/tmp/remote.pcapng';
    return CaptureProcessResult(
      pid: 9876,
      targetDirectory: p.dirname(out),
      targetFilePath: out,
      commandLine: 'ssh ${host.username}@${host.host} "tshark -i ${config.interface.name} -w $out"',
    );
  }
}

Map<String, dynamic> _decodeJson(StringBuffer buf) {
  return jsonDecode(buf.toString().trim()) as Map<String, dynamic>;
}

void main() {
  group('TSharkInterfaceCliRunner', () {
    test('version and capabilities emit valid envelopes with port 44109', () async {
      final out = StringBuffer();
      final err = StringBuffer();
      final runner = TSharkInterfaceCliRunner(
        tsharkService: _FakeTSharkService(),
        outSink: out,
        errSink: err,
        hasTerminal: false,
      );

      final vCode = await runner.run(['version', '--json']);
      expect(vCode, SuiteExitCode.ok);
      final vJson = _decodeJson(out);
      expect(vJson['ok'], isTrue);
      expect(vJson['appId'], 'tshark-interface');
      expect(vJson['data']['defaultControlPort'], 44109);

      out.clear();
      final cCode = await runner.run(['capabilities', '--json']);
      expect(cCode, SuiteExitCode.ok);
      final cJson = _decodeJson(out);
      final cmdNames = (cJson['data']['commands'] as List<dynamic>)
          .map((c) => (c as Map<String, dynamic>)['name'])
          .toList();
      expect(
        cmdNames,
        containsAll([
          'version',
          'capabilities',
          'interfaces',
          'capture',
          'remote-capture',
          'stop',
          'adapters',
          'gui',
        ]),
      );
    });

    test('interfaces returns tsharkPath, tsharkVersion, and interfaces[]', () async {
      final out = StringBuffer();
      final runner = TSharkInterfaceCliRunner(
        tsharkService: _FakeTSharkService(),
        outSink: out,
        errSink: StringBuffer(),
        hasTerminal: false,
      );

      final code = await runner.run(['interfaces', '--json']);
      expect(code, SuiteExitCode.ok);
      final env = _decodeJson(out);
      expect(env['ok'], isTrue);
      expect(env['data']['tsharkPath'], '/usr/bin/tshark');
      expect(env['data']['tsharkVersion'], 'TShark (Wireshark) 4.2.4');
      final ifaces = env['data']['interfaces'] as List<dynamic>;
      expect(ifaces.length, 2);
      expect(ifaces.first['name'], 'eth0');
      expect(ifaces.first['ipv4Addresses'], ['192.168.1.50']);
    });

    test('interfaces exits with code 5 when tshark is missing', () async {
      final out = StringBuffer();
      final runner = TSharkInterfaceCliRunner(
        tsharkService: _FakeTSharkService(foundPath: null),
        outSink: out,
        errSink: StringBuffer(),
        hasTerminal: false,
      );

      final code = await runner.run(['interfaces', '--json']);
      expect(code, SuiteExitCode.missingDependency);
      expect(code, 5);
      final env = _decodeJson(out);
      expect(env['ok'], isFalse);
      expect(env['error']['code'], 'TSHARK_NOT_FOUND');
    });

    test('capture exits with code 5 when tshark is missing', () async {
      final out = StringBuffer();
      final runner = TSharkInterfaceCliRunner(
        tsharkService: _FakeTSharkService(foundPath: null),
        outSink: out,
        errSink: StringBuffer(),
        hasTerminal: false,
      );

      final code = await runner.run([
        'capture',
        '--interface',
        'eth0',
        '--out',
        '/tmp/test.pcapng',
        '--duration',
        '2',
      ]);
      expect(code, 5);
      expect(_decodeJson(out)['error']['code'], 'TSHARK_NOT_FOUND');
    });

    test('capture exits with code 4 when capture permissions are denied', () async {
      final out = StringBuffer();
      final runner = TSharkInterfaceCliRunner(
        tsharkService: _FakeTSharkService(
          permissionResult: const CapturePermissionResult(
            tool: CaptureTool.tshark,
            state: CapturePermissionState.denied,
            summary: 'Missing CAP_NET_RAW on dumpcap.',
            remediationCommand:
                'sudo setcap cap_net_raw,cap_net_admin=eip /usr/bin/dumpcap',
          ),
        ),
        outSink: out,
        errSink: StringBuffer(),
        hasTerminal: false,
      );

      final code = await runner.run([
        'capture',
        '--interface',
        'eth0',
        '--out',
        '/tmp/test.pcapng',
        '--duration',
        '2',
      ]);
      expect(code, SuiteExitCode.permissionDenied);
      expect(code, 4);
      final env = _decodeJson(out);
      expect(env['ok'], isFalse);
      expect(env['error']['code'], 'CAPTURE_PERMISSION_DENIED');
    });

    test('capture passes bounded duration, filter, and exact output path', () async {
      final fakeTShark = _FakeTSharkService();
      final out = StringBuffer();
      final runner = TSharkInterfaceCliRunner(
        tsharkService: fakeTShark,
        outSink: out,
        errSink: StringBuffer(),
        hasTerminal: false,
      );

      final targetOut = p.join(Directory.systemTemp.path, 'cli_bounded.pcapng');
      final code = await runner.run([
        'capture',
        '--interface',
        '2',
        '--out',
        targetOut,
        '--duration',
        '5',
        '--capture-filter',
        'udp port 6454',
      ]);

      expect(code, SuiteExitCode.ok);
      expect(fakeTShark.lastCaptureConfig?.interface.name, 'lo');
      expect(fakeTShark.lastCaptureConfig?.mode, CaptureMode.timed);
      expect(fakeTShark.lastCaptureConfig?.totalTimedSeconds, 5);
      expect(fakeTShark.lastCaptureConfig?.captureFilter, 'udp port 6454');
      expect(fakeTShark.lastExactOutputPath, p.canonicalize(targetOut));

      final env = _decodeJson(out);
      expect(env['ok'], isTrue);
      expect(env['data']['interface'], 'lo');
      expect(env['data']['sizeBytes'], 2048);
    });

    test('capture supports ring-buffer options (--ring-files & --ring-mb)', () async {
      final fakeTShark = _FakeTSharkService();
      final out = StringBuffer();
      final runner = TSharkInterfaceCliRunner(
        tsharkService: fakeTShark,
        outSink: out,
        errSink: StringBuffer(),
        hasTerminal: false,
      );

      final code = await runner.run([
        'capture',
        '--interface',
        'eth0',
        '--out',
        p.join(Directory.systemTemp.path, 'ring.pcapng'),
        '--ring-files',
        '4',
        '--ring-mb',
        '25',
        '--duration',
        '10',
      ]);

      expect(code, SuiteExitCode.ok);
      expect(fakeTShark.lastCaptureConfig?.mode, CaptureMode.ringBuffer);
      expect(fakeTShark.lastCaptureConfig?.ringFilesCount, 4);
      expect(fakeTShark.lastCaptureConfig?.ringRotateFilesizeMb, 25);
      expect(fakeTShark.lastCaptureConfig?.ringRotateBySize, isTrue);
      expect(fakeTShark.lastCaptureConfig?.durationSeconds, 10);
    });

    test('remote-capture delegates to RemoteSshService with exact path', () async {
      final fakeTShark = _FakeTSharkService();
      final fakeSsh = _FakeRemoteSshService(tsharkService: fakeTShark);
      final out = StringBuffer();
      final runner = TSharkInterfaceCliRunner(
        tsharkService: fakeTShark,
        remoteSshService: fakeSsh,
        outSink: out,
        errSink: StringBuffer(),
        hasTerminal: false,
      );

      final code = await runner.run([
        'remote-capture',
        '--ssh-host',
        '10.0.0.5',
        '--ssh-user',
        'netadmin',
        '--remote-interface',
        'ens18',
        '--out',
        '/tmp/remote_test.pcapng',
        '--duration',
        '30',
        '--capture-filter',
        'not port 22',
        '--sudo',
      ]);

      expect(code, SuiteExitCode.ok);
      expect(fakeSsh.lastHost?.host, '10.0.0.5');
      expect(fakeSsh.lastHost?.username, 'netadmin');
      expect(fakeSsh.lastHost?.useSudo, isTrue);
      expect(fakeSsh.lastConfig?.interface.name, 'ens18');
      expect(fakeSsh.lastConfig?.totalTimedSeconds, 30);
      expect(fakeSsh.lastConfig?.captureFilter, 'not port 22');
      expect(fakeSsh.lastExactRemoteOutputPath, '/tmp/remote_test.pcapng');

      final env = _decodeJson(out);
      expect(env['ok'], isTrue);
      expect(env['data']['pid'], 9876);
      expect(env['data']['remoteOutputPath'], '/tmp/remote_test.pcapng');
    });

    test('stop --pid stops local process headlessly', () async {
      final fakeTShark = _FakeTSharkService();
      final out = StringBuffer();
      final runner = TSharkInterfaceCliRunner(
        tsharkService: fakeTShark,
        outSink: out,
        errSink: StringBuffer(),
        hasTerminal: false,
      );

      final code = await runner.run(['stop', '--pid', '12345']);
      expect(code, SuiteExitCode.ok);
      expect(fakeTShark.lastStoppedPid, 12345);
      expect(_decodeJson(out)['data']['stopped'], isTrue);
    });

    test('adapters enumerates OS network interfaces', () async {
      final out = StringBuffer();
      final runner = TSharkInterfaceCliRunner(
        tsharkService: _FakeTSharkService(),
        outSink: out,
        errSink: StringBuffer(),
        hasTerminal: false,
      );

      final code = await runner.run(['adapters', '--json']);
      expect(code, SuiteExitCode.ok);
      final env = _decodeJson(out);
      expect(env['ok'], isTrue);
      expect(env['data'], isA<List<dynamic>>());
    });

    test('gui status, results, stop --connect, and shutdown talk to SuiteControlServer', () async {
      var stopCalled = false;
      var shutdownCalled = false;

      final server = SuiteControlServer(
        appId: 'tshark-interface',
        version: tsharkInterfaceVersion,
        port: 0,
        mode: 'gui',
        onStatus: () => {'isCapturing': true, 'selectedInterface': 'eth0'},
        onResults: () => {'isCapturing': true, 'history': const []},
        onAction: (action, params) async {
          if (action == 'stop') {
            stopCalled = true;
            return {'stopped': true, 'isCapturing': false};
          }
          throw ArgumentError('Unexpected action: $action');
        },
        onShutdown: () {
          shutdownCalled = true;
        },
      );
      final boundPort = await server.start();
      addTearDown(() => server.stop());

      final out = StringBuffer();
      final runner = TSharkInterfaceCliRunner(
        tsharkService: _FakeTSharkService(),
        outSink: out,
        errSink: StringBuffer(),
        hasTerminal: false,
      );

      final statusCode = await runner.run([
        '--control-port',
        '$boundPort',
        'gui',
        'status',
      ]);
      expect(statusCode, SuiteExitCode.ok);
      expect(_decodeJson(out)['data']['selectedInterface'], 'eth0');

      out.clear();
      final resultsCode = await runner.run([
        '--control-port',
        '$boundPort',
        'gui',
        'results',
      ]);
      expect(resultsCode, SuiteExitCode.ok);
      expect(_decodeJson(out)['data']['history'], isA<List<dynamic>>());

      out.clear();
      final stopCode = await runner.run([
        '--connect',
        '--control-port',
        '$boundPort',
        'stop',
      ]);
      expect(stopCode, SuiteExitCode.ok);
      expect(stopCalled, isTrue);
      expect(_decodeJson(out)['data']['stopped'], isTrue);

      out.clear();
      final shutdownCode = await runner.run([
        '--control-port',
        '$boundPort',
        'gui',
        'shutdown',
      ]);
      expect(shutdownCode, SuiteExitCode.ok);
      expect(shutdownCalled, isTrue);
    });
  });
}
