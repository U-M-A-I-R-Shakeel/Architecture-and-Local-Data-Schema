import 'dart:convert';
import 'dart:typed_data';

import 'package:pointycastle/api.dart';
import 'package:pointycastle/block/aes.dart';
import 'package:pointycastle/block/modes/gcm.dart';
import 'package:pointycastle/digests/sha256.dart';
import 'package:pointycastle/macs/hmac.dart';

/// Protects the user's own tickets in local storage.
///
/// * **Ticket ID:** AES-256-GCM. Whoever knows a ticket's id can cancel it,
///   so it isn't stored readable. The nonce comes from the id itself, so the
///   same id always encrypts the same way and can still be looked up.
/// * **Seal:** HMAC-SHA256 over the ticket's other fields. Editing the row
///   (status, number, office, ...) breaks the seal.
class TicketCipher {
  TicketCipher(Uint8List deviceKey)
    : _idKey = _hmac(deviceKey, utf8.encode('ticket-id')),
      _nonceKey = _hmac(deviceKey, utf8.encode('ticket-nonce')),
      _sealKey = _hmac(deviceKey, utf8.encode('ticket-seal'));

  final Uint8List _idKey, _nonceKey, _sealKey;

  /// Marks an encrypted id.
  static const prefix = 'enc1:';
  static const _nonceLength = 12;

  static Uint8List _hmac(Uint8List key, List<int> data) => (HMac(
    SHA256Digest(),
    64,
  )..init(KeyParameter(key))).process(Uint8List.fromList(data));

  GCMBlockCipher _gcm(bool encrypt, Uint8List nonce) =>
      GCMBlockCipher(AESEngine())..init(
        encrypt,
        AEADParameters(KeyParameter(_idKey), 128, nonce, Uint8List(0)),
      );

  String encryptId(String id) {
    final plain = utf8.encode(id);
    final nonce = Uint8List.sublistView(
      _hmac(_nonceKey, plain),
      0,
      _nonceLength,
    );
    return prefix +
        base64Url.encode([...nonce, ..._gcm(true, nonce).process(plain)]);
  }

  /// The id, or `null` if [stored] wasn't encrypted with this phone's key or
  /// has been changed.
  String? decryptId(String stored) {
    if (!stored.startsWith(prefix)) return null;
    try {
      final bytes = base64Url.decode(stored.substring(prefix.length));
      final nonce = Uint8List.sublistView(bytes, 0, _nonceLength);
      final secret = Uint8List.sublistView(bytes, _nonceLength);
      return utf8.decode(_gcm(false, nonce).process(secret));
    } on FormatException {
      return null;
    } on InvalidCipherTextException {
      return null;
    } on RangeError {
      return null;
    } on ArgumentError {
      return null;
    }
  }

  /// [fields] in a fixed order; only `null`, numbers and text.
  String seal(List<Object?> fields) =>
      base64Url.encode(_hmac(_sealKey, utf8.encode(jsonEncode(fields))));
}
