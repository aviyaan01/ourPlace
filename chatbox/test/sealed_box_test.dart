import 'dart:convert';

import 'package:chatbox/core/errors/app_exception.dart';
import 'package:chatbox/core/utils/crypto_key_utils.dart';
import 'package:chatbox/core/utils/sealed_box.dart';
import 'package:chatbox/services/encryption_service.dart';
import 'package:chatbox/services/secure_storage_service.dart';
import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late SimpleKeyPair a;
  late SimpleKeyPair b;
  late SimpleKeyPair c;
  late String aPub;
  late String bPub;

  setUp(() async {
    a = await CryptoKeyUtils.generateX25519KeyPair();
    b = await CryptoKeyUtils.generateX25519KeyPair();
    c = await CryptoKeyUtils.generateX25519KeyPair();
    aPub = await CryptoKeyUtils.encodePublicKey(a);
    bPub = await CryptoKeyUtils.encodePublicKey(b);
  });

  test('seal then open returns plaintext and sender public key', () async {
    final sealed = await SealedBox.seal(plaintext: 'hello', senderIdentity: a, recipientPublicKey: bPub);
    final opened = await SealedBox.open(sealed: sealed, recipientIdentity: b);
    expect(opened.plaintext, 'hello');
    expect(opened.senderPublicKey, aPub);
  });

  test('sealed string reveals nothing', () async {
    final sealed = await SealedBox.seal(plaintext: 'hello', senderIdentity: a, recipientPublicKey: bPub);
    expect(sealed, isNot(contains('hello')));
    expect(sealed, isNot(contains(aPub)));
    expect((jsonDecode(sealed) as Map).keys.toSet(), {'v', 'epk', 'n1', 'c1', 'n2', 'c2'});
  });

  test('third party cannot open', () async {
    final sealed = await SealedBox.seal(plaintext: 'hello', senderIdentity: a, recipientPublicKey: bPub);
    await expectLater(
      SealedBox.open(sealed: sealed, recipientIdentity: c),
      throwsA(isA<SecurityException>().having((e) => e.code, 'code', 'DECRYPT_FAILED')),
    );
  });

  test('tampered body fails', () async {
    final sealed = await SealedBox.seal(plaintext: 'hello', senderIdentity: a, recipientPublicKey: bPub);
    final map = Map<String, dynamic>.from(jsonDecode(sealed) as Map);
    final bytes = base64Decode(map['c2'] as String);
    bytes[0] ^= 0x01;
    map['c2'] = base64Encode(bytes);
    await expectLater(
      SealedBox.open(sealed: jsonEncode(map), recipientIdentity: b),
      throwsA(isA<SecurityException>().having((e) => e.code, 'code', 'DECRYPT_FAILED')),
    );
  });

  test('two seals of same text differ', () async {
    final s1 = await SealedBox.seal(plaintext: 'hello', senderIdentity: a, recipientPublicKey: bPub);
    final s2 = await SealedBox.seal(plaintext: 'hello', senderIdentity: a, recipientPublicKey: bPub);
    expect(s1, isNot(s2));
  });

  test('garbage input fails closed', () async {
    await expectLater(
      SealedBox.open(sealed: 'not json', recipientIdentity: b),
      throwsA(isA<SecurityException>().having((e) => e.code, 'code', 'DECRYPT_FAILED')),
    );
  });

  test('EncryptionService.seal/open round trip with loaded identity keys', () async {
    final alice = StandardE2EEEncryptionService(secureStorage: InMemorySecureStorageService());
    final bob = StandardE2EEEncryptionService(secureStorage: InMemorySecureStorageService());
    await alice.initializeUserKeys('acc_alice');
    await bob.initializeUserKeys('acc_bob');
    final sealed = await alice.seal('hi bob', await bob.getPublicIdentityKey());
    final opened = await bob.open(sealed);
    expect(opened.plaintext, 'hi bob');
    expect(opened.senderPublicKey, await alice.getPublicIdentityKey());
  });
}
