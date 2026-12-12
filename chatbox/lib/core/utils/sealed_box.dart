import 'dart:convert';

import 'package:chatbox/core/errors/app_exception.dart';
import 'package:chatbox/core/utils/crypto_key_utils.dart';
import 'package:cryptography/cryptography.dart';

/// Result of opening a sealed box: who sealed it (their identity public key,
/// Base64) and the plaintext.
typedef OpenedSeal = ({String senderPublicKey, String plaintext});

/// Authenticated sealed-sender box.
///
/// The relay only ever sees `{v, epk, n1, c1, n2, c2}`: a fresh ephemeral key
/// and two AES-256-GCM ciphertexts. The sender's identity key travels inside
/// `c1`; the body in `c2` is keyed with both the ephemeral and the sender's
/// static Diffie-Hellman result, so it only opens if the sealer really holds
/// the private key for the identity it claims.
class SealedBox {
  SealedBox._();

  static const int _version = 1;
  static const int _macLength = 16;
  static final List<int> _senderInfo = utf8.encode('nest-seal-v1-sender');
  static final List<int> _bodyInfo = utf8.encode('nest-seal-v1-body');

  static Future<String> seal({
    required String plaintext,
    required SimpleKeyPair senderIdentity,
    required String recipientPublicKey,
  }) async {
    final recipient = CryptoKeyUtils.decodePublicKey(recipientPublicKey);
    final ephemeral = await CryptoKeyUtils.generateX25519KeyPair();

    final d1 = await _dhBytes(ephemeral, recipient);
    final k1 = await _derive(d1, _senderInfo);
    final senderPub = await CryptoKeyUtils.encodePublicKey(senderIdentity);
    final box1 = await CryptoKeyUtils.encryptAesGcm(plaintext: senderPub, secretKey: k1);

    final d2 = await _dhBytes(senderIdentity, recipient);
    final k2 = await _derive([...d1, ...d2], _bodyInfo);
    final box2 = await CryptoKeyUtils.encryptAesGcm(plaintext: plaintext, secretKey: k2);

    return jsonEncode({
      'v': _version,
      'epk': await CryptoKeyUtils.encodePublicKey(ephemeral),
      'n1': base64Encode(box1.nonce),
      'c1': base64Encode([...box1.cipherText, ...box1.mac.bytes]),
      'n2': base64Encode(box2.nonce),
      'c2': base64Encode([...box2.cipherText, ...box2.mac.bytes]),
    });
  }

  static Future<OpenedSeal> open({
    required String sealed,
    required SimpleKeyPair recipientIdentity,
  }) async {
    try {
      final map = jsonDecode(sealed) as Map<String, dynamic>;
      if (map['v'] != _version) throw const FormatException('unknown seal version');
      final epk = CryptoKeyUtils.decodePublicKey(map['epk'] as String);

      final d1 = await _dhBytes(recipientIdentity, epk);
      final k1 = await _derive(d1, _senderInfo);
      final senderPub = await _decrypt(k1, map['n1'] as String, map['c1'] as String);

      final d2 = await _dhBytes(recipientIdentity, CryptoKeyUtils.decodePublicKey(senderPub));
      final k2 = await _derive([...d1, ...d2], _bodyInfo);
      final plaintext = await _decrypt(k2, map['n2'] as String, map['c2'] as String);

      return (senderPublicKey: senderPub, plaintext: plaintext);
    } catch (e) {
      throw SecurityException('Could not open sealed envelope', code: 'DECRYPT_FAILED');
    }
  }

  static Future<List<int>> _dhBytes(SimpleKeyPair local, SimplePublicKey remote) async {
    final secret = await CryptoKeyUtils.computeSharedSecret(
      localKeyPair: local,
      remotePublicKey: remote,
    );
    return secret.extractBytes();
  }

  static Future<SecretKey> _derive(List<int> ikm, List<int> info) {
    return CryptoKeyUtils.deriveMessageKey(sharedSecret: SecretKey(ikm), info: info);
  }

  static Future<String> _decrypt(SecretKey key, String nonceB64, String combinedB64) {
    final combined = base64Decode(combinedB64);
    if (combined.length < _macLength) throw const FormatException('ciphertext too short');
    final split = combined.length - _macLength;
    return CryptoKeyUtils.decryptAesGcm(
      ciphertext: combined.sublist(0, split),
      nonce: base64Decode(nonceB64),
      mac: combined.sublist(split),
      secretKey: key,
    );
  }
}
