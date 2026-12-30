import 'dart:async';
import 'dart:io';

import 'package:network_suite_shared/network_suite_shared_core.dart';
import 'package:path/path.dart' as p;

import '../models/capture_config.dart';
import '../models/capture_interface.dart';
import '../models/launch_adapter_config.dart';
import '../models/remote_host.dart';
import '../services/adapter_matcher.dart';
import '../services/remote_ssh_service.dart';
import '../services/tshark_service.dart';

/// Canonical TShark Interface version constant shared across CLI and Control Server.
const String tsharkInterfaceVersion = '0.8.0-Beta';

/// Callback signature for enumerating local OS network adapters.
typedef NetworkInterfaceLister = Future<List<NetworkInterface>> Function();

/// Pure-Dart CLI runner for **TShark Interface** (`tshark_interface_cli`),
/// exposing headless local/remote `tshark` packet capture, interface discovery,
/// adapter listing, and `gui` control commands for port `44109`.
class TSharkInterfaceCliRunner extends SuiteCliRunner {
  TSharkInterfaceCliRunner({
    TSharkService? tsharkService,
    RemoteSshService? remoteSshService,
    NetworkInterfaceLister? listNetworkInterfaces,
    SuiteRuntimeRegistry? runtimeRegistry,
    super.outSink,
    super.errSink,
    super.hasTerminal,
    super.environment,
  }) : _tsharkService = tsharkService ?? TSharkService(),
       _remoteSshService =
           remoteSshService ??
           RemoteSshService(tsharkService: tsharkService),
       _listNetworkInterfaces =
           listNetworkInterfaces ?? _defaultListNetworkInterfaces,
       _customRuntimeRegistry = runtimeRegistry,
       _shutdownHook = _ShutdownHook(),
       super(
         appId: 'tshark-interface',
         appName: 'TShark Interface',
         version: tsharkInterfaceVersion,
         executableName: 'tshark_interface_cli',
         description:
             'TShark Interface pure-Dart CLI worker — enumerate capture '
             'interfaces, run bounded local or remote SSH tshark captures, '
             'and control a running GUI instance.',
         defaultControlPort: SuiteControlPorts.tsharkInterface,
         supportedModes: const ['headless', 'connect'],
         onShutdown: null,
       ) {
    addCommand(_InterfacesCommand());
    addCommand(_CaptureCommand(_shutdownHook));
    addCommand(_RemoteCaptureCommand());
    addCommand(_StopCommand());
    addCommand(_AdaptersCommand());
    addCommand(_GuiCommand());
  }

  final TSharkService _tsharkService;
  final RemoteSshService _remoteSshService;
  final NetworkInterfaceLister _listNetworkInterfaces;
  final SuiteRuntimeRegistry? _customRuntimeRegistry;
  final _ShutdownHook _shutdownHook;

  TSharkService get tsharkService => _tsharkService;
  RemoteSshService get remoteSshService => _remoteSshService;
  NetworkInterfaceLister get listNetworkInterfaces => _listNetworkInterfaces;
  SuiteRuntimeRegistry get runtimeRegistry =>
      _customRuntimeRegistry ?? SuiteRuntimeRegistry();

  @override
  Future<void> Function()? get onShutdown => _shutdownHook.trigger;

  /// Triggers graceful stop of any active capture command (used by signals/tests).
  Future<void> requestGracefulShutdown() => _shutdownHook.trigger();

  static Future<List<NetworkInterface>> _defaultListNetworkInterfaces() {
    return NetworkInterface.list(
      includeLoopback: true,
      includeLinkLocal: false,
    );
  }
}

class _ShutdownHook {
  Future<void> Function()? _handler;

  void register(Future<void> Function()? handler) {
    _handler = handler;
  }

  Future<void> trigger() async {
    final fn = _handler;
    if (fn != null) {
      await fn();
    }
  }
}

int? _parseOptionalPositiveInt(String? raw, String flagName, {int min = 1}) {
  if (raw == null || raw.trim().isEmpty) return null;
  final parsed = int.tryParse(raw.trim());
  if (parsed == null) {
    throw SuiteCliException(
      exitCode: SuiteExitCode.usageError,
      code: 'INVALID_ARGUMENT',
      message: 'Invalid integer value for --$flagName: "$raw".',
    );
  }
  if (parsed < min) {
    throw SuiteCliException(
      exitCode: SuiteExitCode.usageError,
      code: 'INVALID_ARGUMENT',
      message: '--$flagName must be >= $min (got $parsed).',
    );
  }
  return parsed;
}

String? _nonEmpty(String? raw) {
  final trimmed = raw?.trim();
  return (trimmed != null && trimmed.isNotEmpty) ? trimmed : null;
}

Future<String> _resolveTSharkOrThrow(
  TSharkService service, {
  String? customPathOverride,
}) async {
  final explicit = _nonEmpty(customPathOverride);
  if (explicit != null) {
    if (!TSharkService.isValidTSharkExecutable(explicit)) {
      throw SuiteCliException(
        exitCode: SuiteExitCode.missingDependency,
        code: 'TSHARK_NOT_FOUND',
        message: 'Invalid or missing tshark executable at "$explicit".',
      );
    }
    return explicit;
  }

  final found = await service.findTSharkPath();
  if (found == null || found.trim().isEmpty) {
    throw const SuiteCliException(
      exitCode: SuiteExitCode.missingDependency,
      code: 'TSHARK_NOT_FOUND',
      message:
          'tshark executable not found. Install Wireshark/tshark or pass --tshark-path.',
    );
  }
  return found;
}

SuiteControlClient _resolveControlClient(TSharkInterfaceCliRunner runner) {
  return SuiteControlClient.resolve(
    appIdOrAlias: 'tshark-interface',
    hostOverride: runner.controlHost,
    portOverride: runner.controlPortOption,
    tokenOverride: runner.controlToken,
    runtimeRegistry: runner.runtimeRegistry,
    timeout: runner.timeoutDuration ?? const Duration(seconds: 5),
  );
}

CaptureInterface _resolveTargetInterface({
  required List<CaptureInterface> available,
  String? interfaceArg,
  String? adapterIp,
  String? adapterName,
}) {
  final explicit = _nonEmpty(interfaceArg);
  if (explicit != null) {
    final lower = explicit.toLowerCase();
    for (final iface in available) {
      if (iface.name == explicit ||
          iface.name.toLowerCase() == lower ||
          iface.index == explicit ||
          iface.friendlyName?.toLowerCase() == lower) {
        return iface;
      }
    }
    final fuzzy = AdapterMatcher.match(
      available,
      LaunchAdapterConfig(adapterName: explicit),
    );
    if (fuzzy != null) return fuzzy;

    // Allow explicit device names/indexes (e.g. lo, any, \Device\NPF_{...})
    // even when tshark -D did not enumerate them.
    return CaptureInterface(index: explicit, name: explicit);
  }

  final launchConfig = LaunchAdapterConfig(
    adapterIp: adapterIp,
    adapterName: adapterName,
  );
  if (launchConfig.hasAdapterOverride) {
    final matched = AdapterMatcher.match(available, launchConfig);
    if (matched != null) return matched;
    throw SuiteCliException(
      exitCode: SuiteExitCode.usageError,
      code: 'INTERFACE_NOT_FOUND',
      message:
          'No capture interface matched --adapter-ip/--adapter-name.',
    );
  }

  throw const SuiteCliException(
    exitCode: SuiteExitCode.usageError,
    code: 'MISSING_INTERFACE',
    message:
        'Missing required --interface <name|index> (or global --adapter-ip / --adapter-name).',
  );
}

class _InterfacesCommand extends SuiteCliCommand {
  _InterfacesCommand() {
    argParser.addOption(
      'tshark-path',
      valueHelp: 'path',
      help: 'Override path to the tshark executable.',
    );
  }

  @override
  String get name => 'interfaces';

  @override
  String get description =>
      'Enumerate local packet-capture interfaces via tshark -D.';

  @override
  Future<int> run() async {
    final r = suiteRunner as TSharkInterfaceCliRunner;

    if (r.forceConnect) {
      final client = _resolveControlClient(r);
      final env = await client.invokeAction('interfaces');
      if (!env.ok) {
        return emitFailure(
          exitCode: SuiteExitCode.runtimeError,
          code: env.error?.code ?? 'CONTROL_ACTION_FAILED',
          message: env.error?.message ?? 'Failed to query GUI interfaces.',
        );
      }
      return emitSuccess(env.data);
    }

    final tsharkPath = await _resolveTSharkOrThrow(
      r.tsharkService,
      customPathOverride: argResults?.option('tshark-path'),
    );
    final version = await r.tsharkService.getVersion(tsharkPath);
    final perm = await r.tsharkService.checkCapturePermissions(
      binaryPath: tsharkPath,
    );
    final interfaces = await r.tsharkService.getInterfaces(tsharkPath);

    return emitSuccess(
      {
        'tsharkPath': tsharkPath,
        'tsharkVersion': version,
        'permissionState': perm.state.name,
        if (perm.remediationCommand != null &&
            perm.remediationCommand!.isNotEmpty)
          'permissionRemediation': perm.remediationCommand,
        'interfaces': interfaces
            .map(
              (i) => {
                'index': i.index,
                'name': i.name,
                if (i.friendlyName != null) 'friendlyName': i.friendlyName,
                'displayName': i.displayName,
                'ipv4Addresses': i.ipv4Addresses,
              },
            )
            .toList(growable: false),
      },
      tableRenderer: (env) {
        final data = env.data as Map<String, dynamic>;
        final rows = (data['interfaces'] as List<dynamic>)
            .cast<Map<String, dynamic>>()
            .map(
              (i) => [
                i['index']?.toString() ?? '',
                i['name']?.toString() ?? '',
                i['friendlyName']?.toString() ?? '-',
                ((i['ipv4Addresses'] as List<dynamic>?) ?? const [])
                    .join(', '),
              ],
            )
            .toList(growable: false);
        final header =
            'tshark: ${data['tsharkPath']} (${data['tsharkVersion'] ?? 'unknown'})';
        if (rows.isEmpty) {
          return '$header\n(no capture interfaces found)';
        }
        return '$header\n${SuiteCliOutput.renderTable(headers: const ['Index', 'Name', 'Friendly Name', 'IPv4'], rows: rows)}';
      },
    );
  }
}

class _CaptureCommand extends SuiteCliCommand {
  _CaptureCommand(this._shutdownHook) {
    argParser
      ..addOption(
        'interface',
        abbr: 'i',
        valueHelp: 'name|index',
        help: 'Capture interface name, friendly name, or numeric index.',
      )
      ..addOption(
        'out',
        abbr: 'o',
        valueHelp: 'file.pcapng',
        help: 'Output PCAP/PCAPNG file path.',
      )
      ..addOption(
        'duration',
        abbr: 'd',
        valueHelp: 'sec',
        help: 'Stop capture automatically after N seconds.',
      )
      ..addOption(
        'packet-count',
        abbr: 'c',
        valueHelp: 'n',
        help: 'Stop capture automatically after N packets.',
      )
      ..addOption(
        'capture-filter',
        abbr: 'f',
        valueHelp: 'bpf',
        help: 'Berkeley Packet Filter (BPF) expression.',
      )
      ..addOption(
        'ring-files',
        valueHelp: 'n',
        help: 'Ring buffer maximum file count.',
      )
      ..addOption(
        'ring-mb',
        valueHelp: 'mb',
        help: 'Ring buffer rotation filesize in MB.',
      )
      ..addOption(
        'ring-minutes',
        valueHelp: 'min',
        help: 'Ring buffer rotation interval in minutes.',
      )
      ..addOption(
        'snaplen',
        valueHelp: 'bytes',
        help: 'Packet snapshot length in bytes (0 = full packet).',
      )
      ..addFlag(
        'no-promiscuous',
        negatable: false,
        help: 'Disable promiscuous mode (-p).',
      )
      ..addOption(
        'tshark-path',
        valueHelp: 'path',
        help: 'Override path to the tshark executable.',
      );
  }

  final _ShutdownHook _shutdownHook;

  @override
  String get name => 'capture';

  @override
  String get description =>
      'Run a bounded or ring-buffer local packet capture via tshark.';

  @override
  Future<int> run() async {
    final r = suiteRunner as TSharkInterfaceCliRunner;
    final args = argResults!;

    final ifaceArg = _nonEmpty(args.option('interface'));
    final outPath = _nonEmpty(args.option('out'));
    final durationSec = _parseOptionalPositiveInt(
      args.option('duration'),
      'duration',
    );
    final packetCount = _parseOptionalPositiveInt(
      args.option('packet-count'),
      'packet-count',
    );
    final captureFilter = args.option('capture-filter')?.trim() ?? '';
    final ringFiles = _parseOptionalPositiveInt(
      args.option('ring-files'),
      'ring-files',
      min: 2,
    );
    final ringMb = _parseOptionalPositiveInt(args.option('ring-mb'), 'ring-mb');
    final ringMinutes = _parseOptionalPositiveInt(
      args.option('ring-minutes'),
      'ring-minutes',
    );
    final snaplen =
        _parseOptionalPositiveInt(args.option('snaplen'), 'snaplen', min: 0) ??
        0;
    final promiscuous = !args.flag('no-promiscuous');

    if (r.forceConnect) {
      final client = _resolveControlClient(r);
      final env = await client.invokeAction('capture', {
        'interface': ?ifaceArg,
        'out': ?outPath,
        'duration': ?durationSec,
        'packetCount': ?packetCount,
        if (captureFilter.isNotEmpty) 'captureFilter': captureFilter,
        'ringFiles': ?ringFiles,
        'ringMb': ?ringMb,
        'ringMinutes': ?ringMinutes,
        if (snaplen > 0) 'snaplen': snaplen,
        'promiscuous': promiscuous,
      });
      if (!env.ok) {
        return emitFailure(
          exitCode: SuiteExitCode.runtimeError,
          code: env.error?.code ?? 'CONTROL_ACTION_FAILED',
          message: env.error?.message ?? 'Failed to start capture via GUI.',
        );
      }
      return emitSuccess(env.data);
    }

    if (outPath == null) {
      throw const SuiteCliException(
        exitCode: SuiteExitCode.usageError,
        code: 'MISSING_OUT',
        message: 'Missing required --out <file.pcapng> option.',
      );
    }

    final tsharkPath = await _resolveTSharkOrThrow(
      r.tsharkService,
      customPathOverride: args.option('tshark-path'),
    );

    final perm = await r.tsharkService.checkCapturePermissions(
      binaryPath: tsharkPath,
    );
    if (perm.state == CapturePermissionState.denied) {
      throw SuiteCliException(
        exitCode: SuiteExitCode.permissionDenied,
        code: 'CAPTURE_PERMISSION_DENIED',
        message: perm.summary,
        details: {
          'permissionState': perm.state.name,
          if (perm.remediationCommand != null)
            'remediation': perm.remediationCommand,
          if (perm.remediationSteps.isNotEmpty)
            'remediationSteps': perm.remediationSteps,
        },
      );
    }

    final available = await r.tsharkService.getInterfaces(tsharkPath);
    final targetInterface = _resolveTargetInterface(
      available: available,
      interfaceArg: ifaceArg,
      adapterIp: r.adapterIp,
      adapterName: r.adapterName,
    );

    final bool isRing =
        ringFiles != null || ringMb != null || ringMinutes != null;
    final CaptureMode mode;
    if (isRing) {
      mode = CaptureMode.ringBuffer;
    } else if (packetCount != null) {
      mode = CaptureMode.packetCount;
    } else if (durationSec != null) {
      mode = CaptureMode.timed;
    } else {
      mode = CaptureMode.manual;
    }

    final canonicalOut = p.canonicalize(outPath);
    final config = CaptureConfig(
      interface: targetInterface,
      outputDirectory: p.dirname(canonicalOut),
      filePrefix: p.basenameWithoutExtension(canonicalOut),
      createSubfolder: false,
      mode: mode,
      durationSeconds: durationSec,
      packetCountLimit: packetCount ?? 10000,
      ringFilesCount: ringFiles ?? 5,
      ringRotateFilesizeMb: ringMb ?? 100,
      ringRotateMinutes: ringMinutes ?? 10,
      ringRotateBySize: ringMb != null,
      captureFilter: captureFilter,
      snaplen: snaplen,
      promiscuous: promiscuous,
    );

    output.writeDiagnostic(
      'Starting tshark capture on ${targetInterface.name} -> $canonicalOut',
    );

    final result = await r.tsharkService.startCapture(
      tsharkPath: tsharkPath,
      config: config,
      detached: false,
      exactOutputPath: canonicalOut,
    );

    var stoppedBySignal = false;
    _shutdownHook.register(() async {
      stoppedBySignal = true;
      await r.tsharkService.stopCapture(result.pid);
    });

    int processExitCode = 0;
    try {
      final proc = result.process;
      if (proc != null) {
        final effectiveTimeout =
            r.timeoutDuration ??
            (durationSec != null ? Duration(seconds: durationSec + 15) : null);
        if (effectiveTimeout != null) {
          processExitCode = await proc.exitCode.timeout(
            effectiveTimeout,
            onTimeout: () async {
              await r.tsharkService.stopCapture(result.pid);
              return await proc.exitCode.timeout(
                const Duration(seconds: 5),
                onTimeout: () => -1,
              );
            },
          );
        } else {
          processExitCode = await proc.exitCode;
        }
      }
    } finally {
      _shutdownHook.register(null);
    }

    final stderrLines = List<String>.from(result.recentStderr);
    final joinedStderr = stderrLines.join('\n');

    if (processExitCode != 0 && !stoppedBySignal) {
      if (TSharkService.isPermissionError(joinedStderr)) {
        throw SuiteCliException(
          exitCode: SuiteExitCode.permissionDenied,
          code: 'CAPTURE_PERMISSION_DENIED',
          message:
              'tshark failed due to missing packet capture permissions.',
          details: {'stderr': stderrLines},
        );
      }
      throw SuiteCliException(
        exitCode: SuiteExitCode.runtimeError,
        code: 'CAPTURE_FAILED',
        message: joinedStderr.isNotEmpty
            ? 'tshark exited with code $processExitCode: $joinedStderr'
            : 'tshark exited with code $processExitCode.',
        details: {'exitCode': processExitCode, 'stderr': stderrLines},
      );
    }

    final bytesWritten = await r.tsharkService.getCaptureSizeBytes(
      mode == CaptureMode.ringBuffer ? result.targetDirectory : result.targetFilePath,
    );

    return emitSuccess({
      'pid': result.pid,
      'interface': targetInterface.name,
      'mode': mode.name,
      'outputPath': result.targetFilePath,
      'outputDirectory': result.targetDirectory,
      'sizeBytes': bytesWritten,
      'commandLine': result.commandLine,
      'stoppedBySignal': stoppedBySignal,
      if (stderrLines.isNotEmpty) 'stderr': stderrLines,
    });
  }
}

class _RemoteCaptureCommand extends SuiteCliCommand {
  _RemoteCaptureCommand() {
    argParser
      ..addOption(
        'ssh-host',
        valueHelp: 'host',
        help: 'Remote SSH hostname or IP address.',
      )
      ..addOption(
        'ssh-user',
        valueHelp: 'user',
        help: 'Remote SSH username.',
      )
      ..addOption(
        'ssh-port',
        valueHelp: 'port',
        defaultsTo: '22',
        help: 'Remote SSH TCP port.',
      )
      ..addOption(
        'ssh-password',
        valueHelp: 'secret',
        help: 'SSH password (or set TSHARK_SSH_PASSWORD env var).',
      )
      ..addOption(
        'ssh-key',
        valueHelp: 'path',
        help: 'Path to SSH private key file (PEM/OpenSSH).',
      )
      ..addFlag(
        'sudo',
        negatable: false,
        help: 'Run remote tshark with passwordless sudo (-n) on Linux/Unix.',
      )
      ..addOption(
        'remote-os',
        allowed: const ['auto', 'linux', 'windows'],
        defaultsTo: 'auto',
        help: 'Target remote operating system.',
      )
      ..addOption(
        'remote-interface',
        valueHelp: 'if',
        help: 'Remote network interface name or index.',
      )
      ..addOption(
        'out',
        abbr: 'o',
        valueHelp: 'file.pcapng',
        help: 'Remote output PCAP/PCAPNG file path.',
      )
      ..addOption(
        'duration',
        abbr: 'd',
        valueHelp: 'sec',
        help: 'Capture duration in seconds.',
      )
      ..addOption(
        'packet-count',
        abbr: 'c',
        valueHelp: 'n',
        help: 'Stop after N packets.',
      )
      ..addOption(
        'capture-filter',
        abbr: 'f',
        valueHelp: 'bpf',
        help: 'BPF capture filter expression.',
      )
      ..addOption(
        'ring-files',
        valueHelp: 'n',
        help: 'Ring buffer file count.',
      )
      ..addOption(
        'ring-mb',
        valueHelp: 'mb',
        help: 'Ring buffer file size in MB.',
      )
      ..addOption(
        'tshark-path',
        valueHelp: 'path',
        help: 'Custom remote tshark binary path.',
      );
  }

  @override
  String get name => 'remote-capture';

  @override
  String get description =>
      'Launch a detached tshark packet capture on a remote host over SSH.';

  @override
  Future<int> run() async {
    final r = suiteRunner as TSharkInterfaceCliRunner;
    final args = argResults!;

    final sshHost = _nonEmpty(args.option('ssh-host'));
    final sshUser = _nonEmpty(args.option('ssh-user'));
    final remoteIf = _nonEmpty(args.option('remote-interface'));
    final outPath = _nonEmpty(args.option('out'));

    if (sshHost == null) {
      throw const SuiteCliException(
        exitCode: SuiteExitCode.usageError,
        code: 'MISSING_SSH_HOST',
        message: 'Missing required --ssh-host <host> option.',
      );
    }
    if (sshUser == null) {
      throw const SuiteCliException(
        exitCode: SuiteExitCode.usageError,
        code: 'MISSING_SSH_USER',
        message: 'Missing required --ssh-user <user> option.',
      );
    }
    if (remoteIf == null) {
      throw const SuiteCliException(
        exitCode: SuiteExitCode.usageError,
        code: 'MISSING_REMOTE_INTERFACE',
        message: 'Missing required --remote-interface <if> option.',
      );
    }
    if (outPath == null) {
      throw const SuiteCliException(
        exitCode: SuiteExitCode.usageError,
        code: 'MISSING_OUT',
        message: 'Missing required --out <file.pcapng> option.',
      );
    }

    final sshPort =
        _parseOptionalPositiveInt(args.option('ssh-port'), 'ssh-port') ?? 22;
    final durationSec = _parseOptionalPositiveInt(
      args.option('duration'),
      'duration',
    );
    final packetCount = _parseOptionalPositiveInt(
      args.option('packet-count'),
      'packet-count',
    );
    final ringFiles = _parseOptionalPositiveInt(
      args.option('ring-files'),
      'ring-files',
      min: 2,
    );
    final ringMb = _parseOptionalPositiveInt(args.option('ring-mb'), 'ring-mb');
    final captureFilter = args.option('capture-filter')?.trim() ?? '';

    final osType = RemoteOsType.values.firstWhere(
      (o) => o.name == args.option('remote-os'),
      orElse: () => RemoteOsType.auto,
    );

    final password =
        args.option('ssh-password') ??
        Platform.environment['TSHARK_SSH_PASSWORD'] ??
        '';
    final keyPath = _nonEmpty(args.option('ssh-key'));
    final customRemoteTShark = _nonEmpty(args.option('tshark-path'));

    final host = RemoteHost(
      id: 'cli_${sshHost}_$sshPort',
      name: sshHost,
      host: sshHost,
      port: sshPort,
      username: sshUser,
      password: password,
      privateKeyPath: keyPath,
      osType: osType,
      useSudo: args.flag('sudo'),
      customTSharkPath: customRemoteTShark,
    );

    final bool isRing = ringFiles != null || ringMb != null;
    final CaptureMode mode;
    if (isRing) {
      mode = CaptureMode.ringBuffer;
    } else if (packetCount != null) {
      mode = CaptureMode.packetCount;
    } else if (durationSec != null) {
      mode = CaptureMode.timed;
    } else {
      mode = CaptureMode.manual;
    }

    final config = CaptureConfig(
      interface: CaptureInterface(index: remoteIf, name: remoteIf),
      outputDirectory: '',
      createSubfolder: false,
      mode: mode,
      durationSeconds: durationSec,
      packetCountLimit: packetCount ?? 10000,
      ringFilesCount: ringFiles ?? 5,
      ringRotateFilesizeMb: ringMb ?? 100,
      ringRotateBySize: ringMb != null,
      captureFilter: captureFilter,
    );

    final result = await r.remoteSshService.startRemoteCapture(
      host: host,
      config: config,
      exactRemoteOutputPath: outPath,
    );

    return emitSuccess({
      'sshHost': sshHost,
      'sshPort': sshPort,
      'sshUser': sshUser,
      'remoteInterface': remoteIf,
      'pid': result.pid,
      'mode': mode.name,
      'remoteOutputPath': result.targetFilePath,
      'remoteOutputDirectory': result.targetDirectory,
      'commandLine': result.commandLine,
    });
  }
}

class _StopCommand extends SuiteCliCommand {
  _StopCommand() {
    argParser.addOption(
      'pid',
      valueHelp: 'pid',
      help: 'Local tshark/dumpcap PID to stop directly (headless mode).',
    );
  }

  @override
  String get name => 'stop';

  @override
  String get description =>
      'Stop an active capture in a running GUI (--connect) or by local --pid.';

  @override
  Future<int> run() async {
    final r = suiteRunner as TSharkInterfaceCliRunner;
    final pidVal = _parseOptionalPositiveInt(argResults?.option('pid'), 'pid');

    if (pidVal != null && !r.forceConnect) {
      final stopped = await r.tsharkService.stopCapture(pidVal);
      return emitSuccess({'pid': pidVal, 'stopped': stopped});
    }

    final client = _resolveControlClient(r);
    final env = await client.invokeAction('stop', {
      'pid': ?pidVal,
    });
    if (!env.ok) {
      return emitFailure(
        exitCode: SuiteExitCode.runtimeError,
        code: env.error?.code ?? 'STOP_FAILED',
        message: env.error?.message ?? 'Failed to stop capture via GUI.',
      );
    }
    return emitSuccess(env.data);
  }
}

class _AdaptersCommand extends SuiteCliCommand {
  @override
  String get name => 'adapters';

  @override
  String get description =>
      'List local OS network adapters and their IPv4/IPv6 addresses.';

  @override
  Future<int> run() async {
    final r = suiteRunner as TSharkInterfaceCliRunner;
    final ifaces = await r.listNetworkInterfaces();
    final rows = ifaces
        .map((iface) {
          final ipv4 = iface.addresses
              .where((a) => a.type == InternetAddressType.IPv4)
              .map((a) => a.address)
              .toList(growable: false);
          final ipv6 = iface.addresses
              .where((a) => a.type == InternetAddressType.IPv6)
              .map((a) => a.address)
              .toList(growable: false);
          return {
            'name': iface.name,
            'index': iface.index,
            'ipv4': ipv4,
            'ipv6': ipv6,
            'isLoopback': iface.addresses.any((a) => a.isLoopback),
          };
        })
        .toList(growable: false);

    return emitSuccess(
      rows,
      tableRenderer: (env) {
        final list = (env.data as List<dynamic>).cast<Map<String, dynamic>>();
        if (list.isEmpty) return '(no network adapters found)';
        return SuiteCliOutput.renderTable(
          headers: const ['Name', 'IPv4', 'IPv6', 'Loopback'],
          rows: list
              .map(
                (m) => [
                  m['name'].toString(),
                  ((m['ipv4'] as List<dynamic>).join(', ')),
                  ((m['ipv6'] as List<dynamic>).join(', ')),
                  m['isLoopback'] == true ? 'yes' : 'no',
                ],
              )
              .toList(growable: false),
        );
      },
    );
  }
}

class _GuiCommand extends SuiteCliCommand {
  _GuiCommand() {
    addSubcommand(_GuiStatusCommand());
    addSubcommand(_GuiResultsCommand());
    addSubcommand(_GuiShutdownCommand());
  }

  @override
  String get name => 'gui';

  @override
  String get description =>
      'Inspect or control a running TShark Interface GUI instance (port 44109).';
}

class _GuiStatusCommand extends SuiteCliCommand {
  @override
  String get name => 'status';

  @override
  String get description => 'Query GET /status from the running GUI instance.';

  @override
  Future<int> run() async {
    final r = suiteRunner as TSharkInterfaceCliRunner;
    final client = _resolveControlClient(r);
    final env = await client.getStatus();
    if (!env.ok) {
      return emitFailure(
        exitCode: SuiteExitCode.controlUnreachable,
        code: env.error?.code ?? 'CONTROL_ERROR',
        message: env.error?.message ?? 'GUI status query failed.',
      );
    }
    return emitSuccess(env.data);
  }
}

class _GuiResultsCommand extends SuiteCliCommand {
  @override
  String get name => 'results';

  @override
  String get description => 'Query GET /results from the running GUI instance.';

  @override
  Future<int> run() async {
    final r = suiteRunner as TSharkInterfaceCliRunner;
    final client = _resolveControlClient(r);
    final env = await client.getResults();
    if (!env.ok) {
      return emitFailure(
        exitCode: SuiteExitCode.controlUnreachable,
        code: env.error?.code ?? 'CONTROL_ERROR',
        message: env.error?.message ?? 'GUI results query failed.',
      );
    }
    return emitSuccess(env.data);
  }
}

class _GuiShutdownCommand extends SuiteCliCommand {
  @override
  String get name => 'shutdown';

  @override
  String get description =>
      'Send POST /shutdown to gracefully stop the running GUI instance.';

  @override
  Future<int> run() async {
    final r = suiteRunner as TSharkInterfaceCliRunner;
    final client = _resolveControlClient(r);
    final env = await client.shutdown();
    if (!env.ok) {
      return emitFailure(
        exitCode: SuiteExitCode.controlUnreachable,
        code: env.error?.code ?? 'CONTROL_ERROR',
        message: env.error?.message ?? 'GUI shutdown request failed.',
      );
    }
    return emitSuccess(env.data);
  }
}
