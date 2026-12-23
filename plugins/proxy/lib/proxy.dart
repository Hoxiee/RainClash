import 'dart:convert';
import 'dart:io';

import 'proxy_platform_interface.dart';
import 'src/linux_proxy.dart';
import 'src/macos_proxy.dart';
import 'src/proxy_command.dart';
import 'src/proxy_failure.dart';
import 'src/windows_proxy.dart';

export 'src/linux_proxy.dart' show LinuxProxyBackend, LinuxProxyCommands;
export 'src/proxy_command.dart' show ProxyExecutableChecker, ProxyProcessRunner;
export 'src/proxy_failure.dart' show ProxyFailure;

Future<ProcessResult> _runProxyProcess(
  String executable,
  List<String> arguments, {
  bool runInShell = false,
}) {
  return Process.run(
    executable,
    arguments,
    runInShell: runInShell,
    stdoutEncoding: null,
    stderrEncoding: const Utf8Codec(allowMalformed: true),
  );
}

class Proxy {
  static const int _minPort = 1;
  static const int _maxPort = 65535;
  static const _nativeFailure = ProxyFailure('native could not apply it');

  late final LinuxProxy _linuxProxy;
  late final MacosProxy _macosProxy;

  Proxy({
    ProxyProcessRunner? processRunner,
    ProxyExecutableChecker? executableChecker,
  }) {
    final commandRunner = ProxyCommandRunner(processRunner ?? _runProxyProcess);
    _linuxProxy = LinuxProxy(
      commandRunner: commandRunner,
      executableChecker: executableChecker,
    );
    _macosProxy = MacosProxy(commandRunner: commandRunner);
  }

  Future<bool> startProxy(
    int port, [
    List<String> bypassDomain = const [],
  ]) async {
    return await startProxyDetailed(port, bypassDomain) == null;
  }

  Future<ProxyFailure?> startProxyDetailed(
    int port, [
    List<String> bypassDomain = const [],
  ]) async {
    if (port < _minPort || port > _maxPort) {
      return ProxyFailure(
        'invalid proxy port $port: must be between 1 and 65535',
      );
    }
    return switch (Platform.operatingSystem) {
      'macos' => await _macosProxy.startDetailed(port, bypassDomain),
      'linux' => await _linuxProxy.startDetailed(
        port,
        bypassDomain,
        desktop: Platform.environment['XDG_CURRENT_DESKTOP'],
        homeDir: Platform.environment['HOME'],
      ),
      'windows' =>
        await ProxyPlatform.instance.startProxy(
              port,
              windowsBypassList(bypassDomain),
            )
            ? null
            : _nativeFailure,
      String() => ProxyFailure(
        'no system proxy backend for ${Platform.operatingSystem}',
      ),
    };
  }

  Future<bool> stopProxy() async {
    return await stopProxyDetailed() == null;
  }

  Future<ProxyFailure?> stopProxyDetailed() async {
    return switch (Platform.operatingSystem) {
      'macos' => await _macosProxy.stopDetailed(),
      'linux' => await _linuxProxy.stopDetailed(
        desktop: Platform.environment['XDG_CURRENT_DESKTOP'],
        homeDir: Platform.environment['HOME'],
      ),
      'windows' =>
        await ProxyPlatform.instance.stopProxy() ? null : _nativeFailure,
      String() => ProxyFailure(
        'no system proxy backend for ${Platform.operatingSystem}',
      ),
    };
  }
}
