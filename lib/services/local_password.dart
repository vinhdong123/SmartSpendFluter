import 'dart:convert';
import 'dart:isolate';
import 'dart:math';

import 'package:cryptography/cryptography.dart';

abstract final class LocalPassword {
  // Hồ sơ Firebase và người liên hệ có thể có trong SQLite mà không có mật khẩu cục bộ.
  static const disabled = '*';
  static const _format = 'pbkdf2-sha256-v1';
  static const _saltLength = 16;
  static const _digestLength = 32;
  static const _iterations = 600000;

  static Future<String> hash(String password) async {
    if (password.isEmpty) throw ArgumentError('Mật khẩu không được để trống.');
    final random = Random.secure();
    final salt = List<int>.generate(_saltLength, (_) => random.nextInt(256));
    final digest = await _derive(password, salt);
    return '$_format\$${base64UrlEncode(salt)}\$${base64UrlEncode(digest)}';
  }

  static Future<bool> verify(String password, String encoded) async {
    final parts = encoded.split(r'$');
    if (parts.length != 3 || parts.first != _format) return false;
    final List<int> salt;
    final List<int> expected;
    try {
      salt = base64Url.decode(parts[1]);
      expected = base64Url.decode(parts[2]);
    } on FormatException {
      return false;
    }
    if (salt.length != _saltLength || expected.length != _digestLength) {
      return false;
    }
    final actual = await _derive(password, salt);
    var difference = 0;
    for (var i = 0; i < _digestLength; i++) {
      difference |= expected[i] ^ actual[i];
    }
    return difference == 0;
  }

  static Future<List<int>> _derive(String password, List<int> salt) =>
      Isolate.run(() async {
        final algorithm = Pbkdf2(
          macAlgorithm: Hmac.sha256(),
          iterations: _iterations,
          bits: _digestLength * 8,
        );
        final key = await algorithm.deriveKey(
          secretKey: SecretKey(utf8.encode(password)),
          nonce: salt,
        );
        return key.extractBytes();
      });
}
