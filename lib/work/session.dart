import 'dart:convert';

import 'package:rainclash/core/controller.dart';
import 'package:rainclash/core/method.dart';
import 'package:rainclash/models/work_network.dart';
import 'package:rainclash/work/repository.dart';

enum WorkConnection { unknown, disabled, blocked, connecting, ready }

final class WorkReport {
  WorkReport(this.data) {
    if (generation < 0 ||
        core['blocked'] is! bool ||
        core['ready'] is! bool ||
        !{'disabled', 'unavailable', 'staged', 'open'}.contains(core['exit']) ||
        (data['failure'] != null && data['failure'] is! String)) {
      throw const FormatException('work_invalid_report');
    }
    final status = host;
    if (status != null) {
      if (status['address'] is! bool ||
          status['dns'] is! bool ||
          status['persisted'] is! bool) {
        throw const FormatException('work_invalid_report');
      }
      if (journal != null) {
        WorkTransition.fromJson(journal!);
        if (!{
          'prepared',
          'covering',
          'covered',
          'armed',
          'committing',
          'final',
          'open',
        }.contains(journal!['phase'])) {
          throw const FormatException('work_invalid_report');
        }
      }
    }
  }

  final Map<String, dynamic> data;
  Map<String, dynamic> get core =>
      Map<String, dynamic>.from(data['core'] as Map);
  Map<String, dynamic>? get host => data['host'] == null
      ? null
      : Map<String, dynamic>.from(data['host'] as Map);
  Map<String, dynamic>? get journal => host?['journal'] == null
      ? null
      : Map<String, dynamic>.from(host!['journal'] as Map);
  String? get failure => data['failure'] as String?;
  int get generation => core['generation'] as int;
  WorkConnection get connection {
    if (host == null || failure != null) return WorkConnection.unknown;
    if (core['blocked'] == true) return WorkConnection.blocked;
    if (core['ready'] == true &&
        host!['address'] == true &&
        host!['dns'] == true &&
        host!['persisted'] == true &&
        journal?['generation'] == generation &&
        journal?['phase'] == 'open' &&
        core['exit'] == 'open') {
      return WorkConnection.ready;
    }
    if (core['exit'] == 'open' || core['exit'] == 'staged') {
      return WorkConnection.connecting;
    }
    if (journal == null) return WorkConnection.disabled;
    final transition = WorkTransition.fromJson(journal!);
    if (journal!['phase'] == 'open' &&
        transition.b.isEmpty &&
        core['exit'] == 'disabled') {
      return WorkConnection.disabled;
    }
    return WorkConnection.blocked;
  }
}

abstract interface class WorkGateway {
  Future<Map<String, dynamic>> call(
    CoreMethod method,
    Map<String, Object?>? arguments,
  );
}

final class DesktopWorkGateway implements WorkGateway {
  const DesktopWorkGateway(this.core);
  final CoreController core;

  @override
  Future<Map<String, dynamic>> call(
    CoreMethod method,
    Map<String, Object?>? arguments,
  ) async {
    final result = await core.workPolicyCall(method, arguments: arguments);
    if (result == null) {
      throw const CoreMethodException(
        code: 'work_unknown',
        message: 'work_unknown',
      );
    }
    return result;
  }
}

final class WorkSessionController {
  WorkSessionController(this.repository, this.gateway, {required this.changed});

  final WorkNetworkRepository repository;
  final WorkGateway gateway;
  final void Function() changed;
  bool busy = false;
  bool safeMode = false;
  WorkReport? report;
  Object? error;
  int _revision = 0;
  int _connectionEpoch = 0;

  void invalidate() {
    _connectionEpoch++;
    _revision++;
    report = null;
    error = null;
    changed();
  }

  Future<void> refresh() async {
    final revision = ++_revision;
    try {
      final next = WorkReport(
        await gateway.call(CoreMethod.workPolicyStatus, null),
      );
      if (revision != _revision) return;
      report = next;
      error = null;
    } catch (failure) {
      if (revision != _revision) return;
      report = null;
      error = failure;
    }
    changed();
  }

  Future<void> activate(String networkId, {bool resume = false}) =>
      _transition(networkId, resume: resume);

  Future<void> disable() => _transition(null);

  Future<T> edit<T>(Future<T> Function() action) async {
    if (busy) throw StateError('work_busy');
    busy = true;
    changed();
    try {
      return await action();
    } finally {
      busy = false;
      changed();
    }
  }

  Future<void> resume() => _transition(null, resume: true);

  Future<void> _transition(String? networkId, {bool resume = false}) async {
    if (safeMode) throw StateError('work_safe_mode');
    if (busy) throw StateError('work_busy');
    busy = true;
    final epoch = _connectionEpoch;
    _revision++;
    error = null;
    changed();
    try {
      final dao = repository.database.workNetworksDao;
      final previous = await dao.intent();
      if (resume && networkId == null) {
        if (previous == null) throw StateError('work_intent_missing');
        networkId = previous.networkId;
      }
      final network = networkId == null ? null : await dao.get(networkId);
      if (networkId != null && network == null) {
        throw StateError('work_network_missing');
      }
      final registrations = network == null
          ? <WorkDeviceRegistration>[]
          : await dao.registrations(network.id);
      final device = registrations.isEmpty ? null : registrations.single;
      final credentials = device == null
          ? null
          : await repository.credentials(device);
      if (network != null && credentials == null) {
        throw StateError('work_key_missing');
      }
      final public = <String, Object?>{
        'network': network?.toJson(),
        'device': device?.toJson(),
        'secrets': {
          'privateKey': credentials?.privateKey ?? '',
          'presharedKey': credentials?.presharedKey ?? '',
        },
        'resume': resume,
        'intent': previous?.toJson(),
      };
      final prepared = await gateway.call(CoreMethod.workPolicyPrepare, public);
      if (epoch != _connectionEpoch) throw StateError('work_unknown');
      final transition = WorkTransition.fromJson(
        Map<String, Object?>.from(prepared['transition'] as Map),
      );
      final same = previous?.transition == transition;
      final intent = WorkIntent(
        transition: transition,
        endpoint: prepared['endpoint'] as String,
        requestedAtMillis: same
            ? previous!.requestedAtMillis
            : DateTime.now().millisecondsSinceEpoch,
        networkId: network?.id,
        deviceId: device?.id,
        networkRevision: network?.revision,
      );
      await dao.prepareIntent(intent);
      final committed = await dao.intent();
      if (committed != intent ||
          (network != null && await dao.get(network.id) != network)) {
        throw StateError('work_intent_changed');
      }
      final payload =
          jsonDecode(jsonEncode({...public, 'intent': committed!.toJson()}))
              as Map<String, dynamic>;
      final next = WorkReport(
        await gateway.call(CoreMethod.workPolicySubmit, payload),
      );
      if (epoch != _connectionEpoch) throw StateError('work_unknown');
      _revision++;
      report = next;
      if (report!.failure != null) throw StateError(report!.failure!);
    } catch (failure) {
      error = failure;
      await refresh();
      error = failure;
      rethrow;
    } finally {
      busy = false;
      changed();
    }
  }
}
