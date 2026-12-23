import 'dart:io';

import 'package:flutter/foundation.dart';

import 'proxy_failure.dart';

const proxyHost = '127.0.0.1';

typedef ProxyProcessRunner =
    Future<ProcessResult> Function(
      String executable,
      List<String> arguments, {
      bool runInShell,
    });

typedef ProxyExecutableChecker = Future<bool> Function(String executable);

@immutable
class ProxyCommand {
  final String executable;
  final List<String> args;
  final bool runInShell;
  final bool optional;

  ProxyCommand(
    this.executable,
    List<String> args, {
    this.runInShell = false,
    this.optional = false,
  }) : args = List.unmodifiable(args);
}

class ProxyCommandRunner {
  final ProxyProcessRunner _processRunner;

  ProxyCommandRunner(this._processRunner);

  Future<ProcessResult> process(
    String executable,
    List<String> arguments, {
    bool runInShell = false,
  }) {
    return _processRunner(executable, arguments, runInShell: runInShell);
  }

  Future<bool> run(Iterable<ProxyCommand> commands) async {
    return await runDetailed(commands) == null;
  }

  Future<ProxyFailure?> runDetailed(Iterable<ProxyCommand> commands) async {
    var executed = false;
    for (final command in commands) {
      executed = true;
      final failure = await _run(command);
      if (failure != null && !command.optional) {
        return failure;
      }
    }
    return executed
        ? null
        : const ProxyFailure('no proxy commands for this desktop');
  }

  Future<ProxyFailure?> _run(ProxyCommand command) async {
    final line = [command.executable, ...command.args].join(' ');
    try {
      final result = await process(
        command.executable,
        command.args,
        runInShell: command.runInShell,
      );
      if (result.exitCode == 0) {
        return null;
      }
      final stderr = '${result.stderr}'.trim();
      return ProxyFailure(
        '$line exited with ${result.exitCode}'
        '${stderr.isEmpty ? '' : ': $stderr'}',
      );
    } on ProcessException catch (error) {
      return ProxyFailure('$line could not start: ${error.message}');
    }
  }
}
