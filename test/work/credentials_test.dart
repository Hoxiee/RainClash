@TestOn('windows || linux')
library;

import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:rainclash/work/credentials.dart';

import 'fixture.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const reference = 'work.0123456789abcdef';

  test('device identity matches the RFC 7748 Alice X25519 vector', () async {
    List<int> bytes(String hex) => [
      for (var index = 0; index < hex.length; index += 2)
        int.parse(hex.substring(index, index + 2), radix: 16),
    ];
    final credentials = WorkCredentials(
      privateKey: base64Encode(
        bytes(
          '77076d0a7318a57d3c16c17251b26645df4c2f87ebc0992ab177fba51db92c2a',
        ),
      ),
    );
    expect(
      await credentials.publicKey(),
      base64Encode(
        bytes(
          '8520f0098930a754748b7ddcb43ef75a0dbf3a0d26381af4eba4a98eaa9b4e6a',
        ),
      ),
    );
  });

  test(
    'system keystore persists, verifies and deletes only its own reference',
    () async {
      FlutterSecureStorage.setMockInitialValues({});
      final store = SystemWorkKeyStore(storage: const FlutterSecureStorage());
      final credentials = WorkCredentials(
        privateKey: workPrivateKey,
        presharedKey: workPresharedKey,
      );
      await store.write(reference, credentials);
      expect((await store.read(reference))!.privateKey, workPrivateKey);
      expect((await store.read(reference))!.presharedKey, workPresharedKey);
      await expectLater(
        store.write(reference, credentials),
        throwsA(isA<WorkKeyStoreException>()),
      );
      await store.delete(reference);
      expect(await store.read(reference), isNull);
    },
  );

  test(
    'Linux reports a closed Secret Service channel without falling back',
    () async {
      const channel = MethodChannel('com.rainclash/work-keystore');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      final calls = <String>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call.method);
        throw PlatformException(code: 'work_keystore', message: workPrivateKey);
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      await expectLater(
        SystemWorkKeyStore().write(
          reference,
          WorkCredentials(privateKey: workPrivateKey),
        ),
        throwsA(isA<WorkKeyStoreException>()),
      );
      expect(calls, ['read']);
    },
    skip: !Platform.isLinux,
  );

  test(
    'backend failures expose no channel error details or credentials',
    () async {
      final store = SystemWorkKeyStore(storage: _UnavailableStorage());
      for (final operation in [
        () => store.read(reference),
        () =>
            store.write(reference, WorkCredentials(privateKey: workPrivateKey)),
        () => store.delete(reference),
      ]) {
        try {
          await operation();
          fail('locked backend accepted');
        } on WorkKeyStoreException catch (error) {
          expect(error.toString(), isNot(contains(workPrivateKey)));
        }
      }
    },
  );

  for (final fault in ['write', 'readback', 'corrupt']) {
    test('removes a newly stored key after $fault failure', () async {
      final storage = _FaultStorage(fault);
      final store = SystemWorkKeyStore(storage: storage);
      await expectLater(
        store.write(reference, WorkCredentials(privateKey: workPrivateKey)),
        throwsA(isA<WorkKeyStoreException>()),
      );
      expect(storage.values, isEmpty);
      expect(storage.deleted, [reference]);
    });
  }

  test(
    'a rejected write preserves an existing key and other references',
    () async {
      final storage = _FaultStorage('none');
      storage.values[reference] = 'existing';
      storage.values['another'] = 'unrelated';
      await expectLater(
        SystemWorkKeyStore(
          storage: storage,
        ).write(reference, WorkCredentials(privateKey: workPrivateKey)),
        throwsA(isA<WorkKeyStoreException>()),
      );
      expect(storage.values, {reference: 'existing', 'another': 'unrelated'});
      expect(storage.deleted, isEmpty);
    },
  );
}

final class _FaultStorage extends FlutterSecureStorage {
  _FaultStorage(this.fault);

  final String fault;
  final values = <String, String>{};
  final deleted = <String>[];
  var written = false;

  @override
  Future<String?> read({
    required String key,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async {
    if (written && fault == 'readback') {
      throw PlatformException(code: 'locked', message: workPrivateKey);
    }
    if (written && fault == 'corrupt') return 'corrupt';
    return values[key];
  }

  @override
  Future<void> write({
    required String key,
    required String? value,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async {
    values[key] = value!;
    written = true;
    if (fault == 'write') {
      throw PlatformException(code: 'unknown_result', message: workPrivateKey);
    }
  }

  @override
  Future<void> delete({
    required String key,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async {
    deleted.add(key);
    values.remove(key);
  }
}

final class _UnavailableStorage extends FlutterSecureStorage {
  @override
  Future<String?> read({
    required String key,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async => throw PlatformException(code: 'locked', message: workPrivateKey);

  @override
  Future<void> delete({
    required String key,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async => throw PlatformException(code: 'locked', message: workPrivateKey);
}
