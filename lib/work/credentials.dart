import 'dart:convert';
import 'dart:io';

import 'package:cryptography/cryptography.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:rainclash/work/validation.dart';

final class WorkCredentials {
  WorkCredentials({required this.privateKey, this.presharedKey = ''}) {
    workKeyBytes(privateKey, 'PrivateKey');
    if (presharedKey.isNotEmpty) workKeyBytes(presharedKey, 'PresharedKey');
  }

  final String privateKey;
  final String presharedKey;

  Future<String> publicKey() async {
    final pair = await X25519().newKeyPairFromSeed(base64.decode(privateKey));
    try {
      return base64.encode((await pair.extractPublicKey()).bytes);
    } finally {
      pair.destroy();
    }
  }

  @override
  String toString() => 'WorkCredentials(<redacted>)';
}

final class WorkKeyStoreException implements Exception {
  const WorkKeyStoreException();

  @override
  String toString() => 'WorkKeyStoreException';
}

abstract interface class WorkKeyStore {
  Future<void> write(String reference, WorkCredentials credentials);
  Future<WorkCredentials?> read(String reference);
  Future<void> delete(String reference);
}

final class SystemWorkKeyStore implements WorkKeyStore {
  SystemWorkKeyStore({FlutterSecureStorage? storage})
    : _storage = storage ?? const FlutterSecureStorage(),
      _useSecretService = storage == null && Platform.isLinux;

  final FlutterSecureStorage _storage;
  final bool _useSecretService;
  static const _secretService = MethodChannel('com.rainclash/work-keystore');
  static final _reference = RegExp(r'^work\.[a-zA-Z0-9_-]{16,80}$');

  void _check(String reference) {
    if ((!Platform.isWindows && !Platform.isLinux) ||
        !_reference.hasMatch(reference)) {
      throw const WorkKeyStoreException();
    }
  }

  Future<String?> _read(String reference) => _useSecretService
      ? _secretService.invokeMethod<String>('read', {'key': reference})
      : _storage.read(key: reference);

  Future<void> _write(String reference, String value) => _useSecretService
      ? _secretService.invokeMethod<void>('write', {
          'key': reference,
          'value': value,
        })
      : _storage.write(key: reference, value: value);

  Future<void> _delete(String reference) => _useSecretService
      ? _secretService.invokeMethod<void>('delete', {'key': reference})
      : _storage.delete(key: reference);

  @override
  Future<void> write(String reference, WorkCredentials credentials) async {
    _check(reference);
    final value = json.encode({
      'version': 1,
      'privateKey': credentials.privateKey,
      'presharedKey': credentials.presharedKey,
    });
    var newReference = false;
    try {
      if (await _read(reference) != null) {
        throw const WorkKeyStoreException();
      }
      newReference = true;
      await _write(reference, value);
      if (await _read(reference) != value) {
        throw const WorkKeyStoreException();
      }
    } catch (_) {
      if (newReference) {
        try {
          await _delete(reference);
        } catch (_) {}
      }
      throw const WorkKeyStoreException();
    }
  }

  @override
  Future<WorkCredentials?> read(String reference) async {
    _check(reference);
    try {
      final value = await _read(reference);
      if (value == null) return null;
      final decoded = json.decode(value) as Map;
      if (decoded['version'] != 1) throw const WorkKeyStoreException();
      return WorkCredentials(
        privateKey: decoded['privateKey'] as String,
        presharedKey: decoded['presharedKey'] as String,
      );
    } catch (_) {
      throw const WorkKeyStoreException();
    }
  }

  @override
  Future<void> delete(String reference) async {
    _check(reference);
    try {
      await _delete(reference);
      if (await _read(reference) != null) {
        throw const WorkKeyStoreException();
      }
    } catch (_) {
      throw const WorkKeyStoreException();
    }
  }
}
