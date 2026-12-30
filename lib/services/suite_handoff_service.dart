import 'dart:convert';
import 'dart:io';

import 'package:network_suite_shared/network_suite_shared_core.dart'
    show SuiteControlPorts, SuitePaths;
import 'package:path/path.dart' as p;

import 'system_service.dart';

/// Companion Network Suite applications that can inspect captured PCAP files.
enum SuiteHandoffTarget {
  packetInspector(
    displayName: 'Packet Inspector',
    registryIds: ['packet-scout', 'packet-inspector'],
    executableNames: ['packet_scout', 'packet_inspector'],
    ipcPort: SuiteControlPorts.packetScout,
  ),
  socketScout(
    displayName: 'Socket Scout',
    registryIds: ['socket-scout'],
    executableNames: ['socket_scout'],
    ipcPort: null,
  );

  const SuiteHandoffTarget({
    required this.displayName,
    required this.registryIds,
    required this.executableNames,
    required this.ipcPort,
  });

  final String displayName;
  final List<String> registryIds;
  final List<String> executableNames;
  final int? ipcPort;
}

/// Result of attempting to hand off a capture file to a companion app.
class HandoffResult {
  const HandoffResult({
    required this.success,
    required this.message,
    this.usedIpc = false,
    this.resolvedExecutablePath,
  });

  final bool success;
  final String message;
  final bool usedIpc;
  final String? resolvedExecutablePath;
}

typedef IpcSenderFn = Future<bool> Function(String filePath, int port);
typedef ProcessStarterFn = Future<void> Function(
  String executable,
  List<String> arguments,
);
typedef PathExistsFn = bool Function(String path);

/// Discovers installed companion apps from the Network Suite registry
/// (`installed_apps.json`) and hands off local PCAP/PCAPNG captures via IPC or
/// `--open-pcap <path>`.
class SuiteHandoffService {
  SuiteHandoffService({
    String? registryBaseDir,
    IpcSenderFn? ipcSender,
    ProcessStarterFn? processStarter,
    PathExistsFn? fileExistsFn,
    PathExistsFn? directoryExistsFn,
    void Function(String message)? log,
  })  : _customRegistryBaseDir = registryBaseDir,
        _ipcSender = ipcSender ?? _defaultSendOpenPcapIpc,
        _processStarter = processStarter ?? _defaultStartProcess,
        _fileExists = fileExistsFn ?? ((path) => File(path).existsSync()),
        _directoryExists =
            directoryExistsFn ?? ((path) => Directory(path).existsSync()),
        _logger = log;

  final String? _customRegistryBaseDir;
  final IpcSenderFn _ipcSender;
  final ProcessStarterFn _processStarter;
  final PathExistsFn _fileExists;
  final PathExistsFn _directoryExists;
  final void Function(String message)? _logger;

  String get registryBaseDir =>
      _customRegistryBaseDir ?? SuitePaths.rootDataDir();

  String get registryFilePath => p.join(registryBaseDir, 'installed_apps.json');

  /// Resolves the installed executable path for [target] from
  /// `NetworkSuite/installed_apps.json`, falling back to scanning the
  /// registered `install_path` or `apps/<id>` folder.
  String? resolveExecutablePath(SuiteHandoffTarget target) {
    final registryFile = File(registryFilePath);
    if (registryFile.existsSync()) {
      try {
        final raw = registryFile.readAsStringSync();
        final decoded = jsonDecode(raw);
        if (decoded is Map<String, dynamic>) {
          for (final id in target.registryIds) {
            final entry = decoded[id];
            if (entry is! Map<String, dynamic>) continue;

            final exePath = (entry['executable_path'] as String?)?.trim();
            if (exePath != null &&
                exePath.isNotEmpty &&
                _executableExists(exePath)) {
              return exePath;
            }

            final installPath = (entry['install_path'] as String?)?.trim();
            if (installPath != null && installPath.isNotEmpty) {
              final discovered = _findExecutableInDirectory(
                installPath,
                target.executableNames,
              );
              if (discovered != null) return discovered;
            }
          }
        }
      } catch (e) {
        _logger?.call('SuiteHandoffService: failed to read registry: $e');
      }
    }

    // Fallback: check default NetworkSuite/apps/<id> directory
    for (final id in target.registryIds) {
      final candidateDir = p.join(registryBaseDir, 'apps', id);
      final discovered = _findExecutableInDirectory(
        candidateDir,
        target.executableNames,
      );
      if (discovered != null) return discovered;
    }

    return null;
  }

  /// Validates [filePath] against the PCAP extension whitelist and opens it
  /// in [target] via loopback IPC (if running and supported) or by spawning
  /// the installed binary with `--open-pcap <path>`.
  Future<HandoffResult> openCapture(
    SuiteHandoffTarget target,
    String filePath,
  ) async {
    final cleanPath = filePath.trim();
    if (!SystemService.isValidPcapFile(cleanPath)) {
      return HandoffResult(
        success: false,
        message:
            'Unsupported capture format. Only .pcap, .pcapng, and .cap files can be opened in ${target.displayName}.',
      );
    }

    if (!_fileExists(cleanPath)) {
      return HandoffResult(
        success: false,
        message: 'Capture file not found on disk: $cleanPath',
      );
    }

    final normalizedPath = p.normalize(cleanPath);

    // 1. Prefer live loopback IPC when the target supports it and is running.
    if (target.ipcPort != null) {
      try {
        final delivered = await _ipcSender(normalizedPath, target.ipcPort!);
        if (delivered) {
          return HandoffResult(
            success: true,
            usedIpc: true,
            message: 'Opened capture in running ${target.displayName} instance.',
          );
        }
      } catch (e) {
        _logger?.call('SuiteHandoffService: IPC attempt failed: $e');
      }
    }

    // 2. Resolve installed binary from NetworkSuite/installed_apps.json.
    final exePath = resolveExecutablePath(target);
    if (exePath == null) {
      return HandoffResult(
        success: false,
        message:
            '${target.displayName} was not found in the Network Suite registry. Install it via Net App Launcher to enable direct handoff.',
      );
    }

    // 3. Launch target process with --open-pcap <path>.
    try {
      await _processStarter(exePath, ['--open-pcap', normalizedPath]);
      return HandoffResult(
        success: true,
        resolvedExecutablePath: exePath,
        message: 'Launched ${target.displayName} with ${p.basename(normalizedPath)}.',
      );
    } catch (e) {
      return HandoffResult(
        success: false,
        resolvedExecutablePath: exePath,
        message: 'Failed to launch ${target.displayName}: $e',
      );
    }
  }

  bool _executableExists(String path) {
    if (_fileExists(path)) return true;
    if (Platform.isMacOS &&
        path.toLowerCase().endsWith('.app') &&
        _directoryExists(path)) {
      return true;
    }
    return false;
  }

  String? _findExecutableInDirectory(
    String dirPath,
    List<String> candidateNames,
  ) {
    if (!_directoryExists(dirPath)) return null;
    final dir = Directory(dirPath);
    if (!dir.existsSync()) return null;

    if (Platform.isWindows) {
      for (final name in candidateNames) {
        final candidate = p.join(dirPath, '$name.exe');
        if (_fileExists(candidate)) return candidate;
      }
    } else if (Platform.isMacOS) {
      try {
        for (final entity in dir.listSync(followLinks: false)) {
          if (entity is Directory &&
              entity.path.toLowerCase().endsWith('.app')) {
            return entity.path;
          }
        }
      } catch (_) {}
    } else {
      for (final name in candidateNames) {
        final candidate = p.join(dirPath, name);
        if (_fileExists(candidate)) return candidate;
      }
    }
    return null;
  }

  static Future<bool> _defaultSendOpenPcapIpc(
    String filePath,
    int port,
  ) async {
    Socket? socket;
    try {
      socket = await Socket.connect(
        InternetAddress.loopbackIPv4,
        port,
        timeout: const Duration(milliseconds: 1200),
      );
      final payload = jsonEncode(<String, dynamic>{
        'command': 'open_pcap',
        'filePath': filePath,
      });
      socket.write('$payload\n');
      await socket.flush();
      await socket.close();
      return true;
    } catch (_) {
      socket?.destroy();
      return false;
    }
  }

  static Future<void> _defaultStartProcess(
    String executable,
    List<String> arguments,
  ) async {
    if (Platform.isMacOS && executable.toLowerCase().endsWith('.app')) {
      await Process.start(
        'open',
        ['-a', executable, '--args', ...arguments],
        mode: ProcessStartMode.detached,
      );
      return;
    }
    await Process.start(
      executable,
      arguments,
      mode: ProcessStartMode.detached,
    );
  }
}
