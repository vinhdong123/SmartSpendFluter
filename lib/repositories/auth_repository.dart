import 'package:firebase_auth/firebase_auth.dart' show FirebaseAuthException;
import 'package:google_sign_in/google_sign_in.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../models/user_model.dart';
import '../services/extra_queries.dart';
import '../services/firebase_auth_service.dart';
import '../services/local_storage_service.dart';
import '../services/sqlite_database_service.dart';

class AuthException implements Exception {
  final String message;
  const AuthException(this.message);

  @override
  String toString() => message;
}

class AuthRepository {
  AuthRepository._();
  static final AuthRepository instance = AuthRepository._();

  final FirebaseAuthService _firebaseAuth = FirebaseAuthService.instance;
  final LocalStorageService _localStorage = LocalStorageService.instance;

  /// Perform Registration (Firebase + Local Storage)
  Future<UserModel> register({
    required String fullName,
    required String email,
    required String password,
  }) async {
    final normalizedEmail = email.trim().toLowerCase();
    final normalizedName = fullName.trim();

    // Check if user exists locally
    final isLocalExists = await _localStorage.isLocalUserExists(normalizedEmail);
    if (isLocalExists) {
      throw const AuthException('Email này đã được đăng ký trên thiết bị.');
    }

    UserModel? user;

    // 1. Try Firebase Auth
    try {
      user = await _firebaseAuth.signUp(
        fullName: normalizedName,
        email: normalizedEmail,
        password: password,
      );
    } catch (e) {
      // Firebase throws e.g. email-already-in-use or weak-password
      final errorStr = e.toString();
      if (errorStr.contains('email-already-in-use')) {
        throw const AuthException('Email này đã được sử dụng ở Firebase.');
      } else if (errorStr.contains('weak-password')) {
        throw const AuthException('Mật khẩu quá yếu.');
      }
      // If Firebase core not initialized or network error, fallback to local creation
    }

    // 2. Create User Model if Firebase was bypassed/unavailable
    user ??= UserModel(
      uid: 'local_${DateTime.now().millisecondsSinceEpoch}',
      fullName: normalizedName,
      email: normalizedEmail,
      createdAt: DateTime.now(),
    );

    // 3. Save to Local Storage (both database record and active session)
    await _localStorage.saveLocalUser(user, password);
    await _localStorage.saveUserSession(user);

    return user;
  }

  /// Perform Login (Firebase + Local Storage)
  Future<UserModel> login({
    required String email,
    required String password,
  }) async {
    final normalizedEmail = email.trim().toLowerCase();

    // Demo account fallback check
    if (normalizedEmail == 'demo@smartspend.vn' && password == '12345678') {
      final demoUser = UserModel(
        uid: 'demo_user_id',
        fullName: 'Nguyễn Văn Demo',
        email: normalizedEmail,
        createdAt: DateTime.now(),
      );
      await _localStorage.saveUserSession(demoUser);
      return demoUser;
    }

    UserModel? user;

    // 1. Try Firebase Authentication first
    try {
      user = await _firebaseAuth.signIn(
        email: normalizedEmail,
        password: password,
      );
    } catch (e) {
      final errorStr = e.toString();
      if (errorStr.contains('user-not-found') || errorStr.contains('wrong-password') || errorStr.contains('invalid-credential')) {
        throw const AuthException('Email hoặc mật khẩu không chính xác.');
      }
    }

    // 2. If Firebase did not return a user, fallback to Local Storage authentication
    user ??= await _localStorage.loginLocal(normalizedEmail, password);

    if (user == null) {
      throw const AuthException('Email hoặc mật khẩu không chính xác.');
    }

    // 3. Save active session to Local Storage
    await _localStorage.saveUserSession(user);

    return user;
  }

  static const Duration resetLinkLifetime = Duration(minutes: 30);

  Future<UserModel?> loginWithGoogle() async {
    try {
      final user = await _firebaseAuth.signInWithGoogle();
      await _localStorage.saveUserSession(user);
      return user;
    } on GoogleSignInException catch (e) {
      if (e.code == GoogleSignInExceptionCode.canceled) return null;
      if (e.code == GoogleSignInExceptionCode.clientConfigurationError ||
          e.code == GoogleSignInExceptionCode.providerConfigurationError) {
        throw const AuthException('Đăng nhập Google chưa được cấu hình cho bản ứng dụng này.');
      }
      throw const AuthException('Không thể đăng nhập Google. Vui lòng thử lại.');
    } on FirebaseAuthException catch (e) {
      switch (e.code) {
        case 'popup-closed-by-user':
        case 'cancelled-popup-request':
          return null;
        case 'google-firebase-unavailable':
        case 'operation-not-allowed':
          throw const AuthException('Đăng nhập Google chưa được cấu hình cho bản ứng dụng này.');
        case 'operation-not-supported-in-this-environment':
          throw const AuthException('Thiết bị này chưa hỗ trợ đăng nhập Google.');
        case 'network-request-failed':
          throw const AuthException('Không có kết nối mạng. Vui lòng thử lại.');
        default:
          throw const AuthException('Không thể đăng nhập Google. Vui lòng thử lại.');
      }
    }
  }

  /// Yêu cầu đặt lại mật khẩu.
  /// * Tài khoản Firebase: gửi email chứa liên kết đặt lại.
  /// * Tài khoản tạo ngoại tuyến trên máy này: cho phép đặt lại ngay trong ứng dụng
  ///   (liên kết có hiệu lực 30 phút).
  Future<({bool emailed, bool canResetHere})> requestPasswordReset(String email) async {
    final normalized = email.trim().toLowerCase();
    var emailed = false;
    try {
      emailed = await _firebaseAuth.sendPasswordReset(normalized);
    } catch (_) {
      // Không có mạng / Firebase lỗi -> thử đặt lại cục bộ.
    }

    final localUid = await SQLiteDatabaseService.instance.getLocalUserUid(normalized);
    final canResetHere = localUid != null && localUid.startsWith('local_');
    if (!emailed && !canResetHere) {
      throw const AuthException(
        'Không tìm thấy tài khoản hoặc không thể gửi email lúc này. Kiểm tra email và kết nối mạng.',
      );
    }
    if (canResetHere) {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setInt(
        'reset_expiry_$normalized',
        DateTime.now().add(resetLinkLifetime).millisecondsSinceEpoch,
      );
    }
    return (emailed: emailed, canResetHere: canResetHere);
  }

  /// Thời gian còn lại của liên kết đặt lại cục bộ (null nếu hết hạn / chưa có).
  Future<Duration?> resetLinkRemaining(String email) async {
    final prefs = await SharedPreferences.getInstance();
    final expiry = prefs.getInt('reset_expiry_${email.trim().toLowerCase()}');
    if (expiry == null) return null;
    final left = DateTime.fromMillisecondsSinceEpoch(expiry).difference(DateTime.now());
    return left.isNegative ? null : left;
  }

  Future<void> resetPasswordLocal({required String email, required String newPassword}) async {
    final remaining = await resetLinkRemaining(email);
    if (remaining == null) {
      throw const AuthException('Liên kết đặt lại đã hết hạn. Vui lòng yêu cầu lại.');
    }
    await SQLiteDatabaseService.instance.updateLocalPassword(email, newPassword);
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove('reset_expiry_${email.trim().toLowerCase()}');
  }

  /// Đổi mật khẩu khi đã đăng nhập.
  Future<void> changePassword({
    required String email,
    required String currentPassword,
    required String newPassword,
  }) async {
    final normalized = email.trim().toLowerCase();
    if (normalized == 'demo@smartspend.vn') {
      throw const AuthException('Không thể đổi mật khẩu của tài khoản demo.');
    }
    var firebaseDone = false;
    try {
      firebaseDone = await _firebaseAuth.changePassword(
        currentPassword: currentPassword,
        newPassword: newPassword,
      );
    } catch (e) {
      final text = e.toString();
      if (text.contains('wrong-password') || text.contains('invalid-credential')) {
        throw const AuthException('Mật khẩu hiện tại không đúng.');
      }
      if (text.contains('weak-password')) throw const AuthException('Mật khẩu mới quá yếu.');
      if (text.contains('requires-recent-login')) {
        throw const AuthException('Phiên đăng nhập đã cũ. Hãy đăng xuất và đăng nhập lại rồi thử lại.');
      }
      // Lỗi mạng -> không đổi để hai nơi không bị lệch mật khẩu.
      throw const AuthException('Không thể đổi mật khẩu lúc này. Kiểm tra kết nối mạng và thử lại.');
    }

    if (!firebaseDone) {
      final ok = await _localStorage.loginLocal(normalized, currentPassword);
      if (ok == null) throw const AuthException('Mật khẩu hiện tại không đúng.');
    }
    await SQLiteDatabaseService.instance.updateLocalPassword(normalized, newPassword);
  }

  /// Get current session
  Future<UserModel?> getSavedSession() async {
    // Check local session
    final localSession = await _localStorage.getUserSession();
    if (localSession != null) {
      return localSession;
    }
    // Check firebase session
    return _firebaseAuth.getCurrentUser();
  }

  /// Logout
  Future<void> logout() async {
    await _firebaseAuth.signOut();
    await _localStorage.clearUserSession();
  }
}
