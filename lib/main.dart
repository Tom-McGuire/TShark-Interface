import 'dart:async';
import 'dart:io';
import 'dart:ui' show AppExitResponse;

import 'package:material_ui/material_ui.dart';
import 'package:network_suite_shared/network_suite_shared_core.dart'
    show
        SuiteControlPorts,
        SuiteControlServer,
        SuitePaths,
        SuiteRuntimeRegistry;
import 'package:path/path.dart' as p;
import 'package:provider/provider.dart';

import 'cli/tshark_interface_cli_runner.dart';
import 'models/capture_config.dart';
import 'models/capture_interface.dart';
import 'models/launch_adapter_config.dart';
import 'services/shared_device_database.dart';
import 'ui/theme/app_theme.dart';
import 'ui/views/capture_home_screen.dart';
import 'view_models/tshark_capture_view_model.dart';

String? _readArgValue(List<String> args, String flag) {
  for (var i = 0; i < args.length; i++) {
    final arg = args[i];
    if (arg == flag && i + 1 < args.length) {
      return args[i + 1].trim();
    }
    if (arg.startsWith('$flag=')) {
      return arg.substring(flag.length + 1).trim();
    }
  }
  return null;
}

Future<void> main([List<String> args = const []]) async {
  WidgetsFlutterBinding.ensureInitialized();

  final dataDir = _readArgValue(args, '--data-dir');
  if (dataDir != null && dataDir.isNotEmpty) {
    SuitePaths.setDataDirOverride(dataDir);
  }

  final launchAdapterConfig = LaunchAdapterConfig.fromArgs(args);
  final controlPortStr = _readArgValue(args, '--control-port');
  final controlPort =
      controlPortStr != null ? int.tryParse(controlPortStr) : null;
  final controlHost = _readArgValue(args, '--control-host') ?? '127.0.0.1';
  final controlToken =
      _readArgValue(args, '--control-token') ??
      Platform.environment['SCOUT_CONTROL_TOKEN'];

  final initialMode = await SharedDeviceDatabase.instance.getThemeMode();
  AppTheme.isDark = (initialMode == 'dark');

  runApp(
    TSharkInterfaceApp(
      launchAdapterConfig: launchAdapterConfig,
      controlPort: controlPort,
      controlHost: controlHost,
      controlToken: controlToken,
    ),
  );
}

class TSharkInterfaceApp extends StatefulWidget {
  const TSharkInterfaceApp({
    super.key,
    this.launchAdapterConfig,
    this.sharedDatabase,
    this.viewModel,
    this.controlPort,
    this.controlHost = '127.0.0.1',
    this.controlToken,
  });

  final LaunchAdapterConfig? launchAdapterConfig;
  final SharedDeviceDatabase? sharedDatabase;
  final TSharkCaptureViewModel? viewModel;
  final int? controlPort;
  final String controlHost;
  final String? controlToken;

  @override
  State<TSharkInterfaceApp> createState() => _TSharkInterfaceAppState();
}

class _TSharkInterfaceAppState extends State<TSharkInterfaceApp>
    with WidgetsBindingObserver {
  StreamSubscription<void>? _dbSub;
  String _themeMode = AppTheme.isDark ? 'dark' : 'light';
  late final TSharkCaptureViewModel _viewModel;
  late final bool _ownsViewModel;
  SuiteControlServer? _controlServer;

  SharedDeviceDatabase get _db =>
      widget.sharedDatabase ?? SharedDeviceDatabase.instance;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _ownsViewModel = widget.viewModel == null;
    _viewModel = widget.viewModel ??
        TSharkCaptureViewModel(
          initialAdapterConfig: widget.launchAdapterConfig,
        );
    _syncTheme();
    _dbSub = _db.onDatabaseChanged.listen((_) {
      _syncTheme();
    });
    if (!Platform.environment.containsKey('FLUTTER_TEST')) {
      unawaited(_startControlServer());
    }
  }

  Future<void> _startControlServer() async {
    final server = SuiteControlServer(
      appId: 'tshark-interface',
      version: tsharkInterfaceVersion,
      port: widget.controlPort ?? SuiteControlPorts.tsharkInterface,
      host: widget.controlHost,
      mode: 'gui',
      authToken: widget.controlToken,
      runtimeRegistry: SuiteRuntimeRegistry(),
      onStatus: () {
        final active = _viewModel.activeSession;
        return {
          'tsharkPath': _viewModel.tsharkPath,
          'tsharkVersion': _viewModel.tsharkVersion,
          'hasTShark': _viewModel.hasLocalTShark,
          'permissionState': _viewModel.capturePermission?.state.name,
          'isCapturing': _viewModel.isCapturing,
          'selectedInterface': _viewModel.selectedInterface?.name,
          'interfaceCount': _viewModel.interfaces.length,
          if (active != null)
            'activeSession': {
              'pid': active.pid,
              'interfaceName': active.interfaceName,
              'targetFilePath': active.targetFilePath,
              'outputDirectory': active.outputDirectory,
              'mode': active.mode.name,
              'sizeBytes': _viewModel.currentCaptureSizeBytes,
              'elapsedSec': _viewModel.elapsed.inSeconds,
            },
          'remoteActiveCount': _viewModel.remoteSessions.length,
        };
      },
      onCapabilities: () => {
        'appId': 'tshark-interface',
        'version': tsharkInterfaceVersion,
        'mode': 'gui',
        'defaultControlPort': SuiteControlPorts.tsharkInterface,
        'actions': const ['interfaces', 'capture', 'stop'],
      },
      onResults: () {
        final active = _viewModel.activeSession;
        return {
          'isCapturing': _viewModel.isCapturing,
          if (active != null)
            'activeSession': {
              'pid': active.pid,
              'interfaceName': active.interfaceName,
              'targetFilePath': active.targetFilePath,
              'outputDirectory': active.outputDirectory,
              'sizeBytes': _viewModel.currentCaptureSizeBytes,
            },
          'history': _viewModel.history
              .take(50)
              .map((h) => h.toJson())
              .toList(growable: false),
        };
      },
      onAction: (actionName, params) async {
        switch (actionName) {
          case 'interfaces':
            await _viewModel.refreshInterfaces();
            return {
              'tsharkPath': _viewModel.tsharkPath,
              'tsharkVersion': _viewModel.tsharkVersion,
              'permissionState': _viewModel.capturePermission?.state.name,
              'interfaces': _viewModel.interfaces
                  .map(
                    (i) => {
                      'index': i.index,
                      'name': i.name,
                      if (i.friendlyName != null)
                        'friendlyName': i.friendlyName,
                      'displayName': i.displayName,
                      'ipv4Addresses': i.ipv4Addresses,
                    },
                  )
                  .toList(growable: false),
            };
          case 'capture':
            final ifaceParam = (params['interface'] as String?)?.trim();
            if (ifaceParam != null && ifaceParam.isNotEmpty) {
              final lower = ifaceParam.toLowerCase();
              CaptureInterface? match;
              for (final i in _viewModel.interfaces) {
                if (i.name == ifaceParam ||
                    i.name.toLowerCase() == lower ||
                    i.index == ifaceParam ||
                    i.friendlyName?.toLowerCase() == lower) {
                  match = i;
                  break;
                }
              }
              if (match != null) {
                _viewModel.setSelectedInterface(match);
              }
            }
            final outParam = (params['out'] as String?)?.trim();
            if (outParam != null && outParam.isNotEmpty) {
              _viewModel.setOutputDirectory(p.dirname(outParam));
              _viewModel.setFilePrefix(p.basenameWithoutExtension(outParam));
              _viewModel.setCreateSubfolder(false);
            }
            final filter = (params['captureFilter'] as String?)?.trim();
            if (filter != null) {
              _viewModel.setCaptureFilter(filter);
            }
            final packetCount = (params['packetCount'] as num?)?.toInt();
            final ringFiles = (params['ringFiles'] as num?)?.toInt();
            final ringMb = (params['ringMb'] as num?)?.toInt();
            if (ringFiles != null || ringMb != null) {
              _viewModel.setMode(CaptureMode.ringBuffer);
              if (ringFiles != null) _viewModel.setRingFilesCount(ringFiles);
              if (ringMb != null) {
                _viewModel.setRingRotateBySize(true);
                _viewModel.setRingRotateFilesizeMb(ringMb);
              }
            } else if (packetCount != null) {
              _viewModel.setMode(CaptureMode.packetCount);
              _viewModel.setPacketCountLimit(packetCount);
            }
            final started = await _viewModel.startCapture();
            final session = _viewModel.activeSession;
            return {
              'started': started,
              if (session != null) 'pid': session.pid,
              if (session != null) 'targetFilePath': session.targetFilePath,
              if (!started && _viewModel.errorMessage != null)
                'error': _viewModel.errorMessage,
            };
          case 'stop':
            await _viewModel.stopCapture();
            return {'isCapturing': _viewModel.isCapturing, 'stopped': true};
          default:
            throw ArgumentError('Unknown action: $actionName');
        }
      },
      onShutdown: () async {
        await _teardownRuntime();
        exit(0);
      },
    );

    try {
      await server.start();
      _controlServer = server;
    } catch (e) {
      debugPrint('SuiteControlServer startup warning: $e');
    }
  }

  Future<void> _teardownRuntime() async {
    try {
      await _controlServer?.stop();
      _controlServer = null;
    } catch (_) {}
    try {
      if (_viewModel.localActiveSession != null) {
        await _viewModel.stopCapture();
      }
    } catch (_) {}
  }

  @override
  Future<AppExitResponse> didRequestAppExit() async {
    await _teardownRuntime();
    return AppExitResponse.exit;
  }

  Future<void> _syncTheme() async {
    final mode = await _db.getThemeMode();
    if (!mounted) return;
    if (mode != _themeMode || (mode == 'dark') != AppTheme.isDark) {
      setState(() {
        _themeMode = mode;
        AppTheme.isDark = (mode == 'dark');
      });
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _dbSub?.cancel();
    unawaited(_controlServer?.stop());
    if (_ownsViewModel) {
      _viewModel.dispose();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final app = MaterialApp(
      title: 'T-Shark Interface',
      debugShowCheckedModeBanner: false,
      themeMode: AppTheme.isDark ? ThemeMode.dark : ThemeMode.light,
      theme: AppTheme.lightTheme(),
      darkTheme: AppTheme.darkTheme(),
      home: KeyedSubtree(
        key: ValueKey(_themeMode),
        child: const CaptureHomeScreen(),
      ),
    );

    return MultiProvider(
      providers: [
        ChangeNotifierProvider<TSharkCaptureViewModel>.value(
          value: _viewModel,
        ),
      ],
      child: app,
    );
  }
}
