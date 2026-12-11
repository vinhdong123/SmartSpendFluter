import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:firebase_auth/firebase_auth.dart' as fb;
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as path;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite/sqflite.dart';

import '../core/utils/app_settings.dart';
import '../core/constants/categories.dart';
import '../core/utils/formatters.dart';
import '../models/user_model.dart';
import 'sqlite_database_service.dart';

part 'sync_receipts.dart';

class SyncException implements Exception {
  final String message;
  const SyncException(this.message);

  @override
  String toString() => message;
}

/// Gọi sau mỗi thao tác ghi dữ liệu cá nhân để đẩy thay đổi lên Firestore.
Future<T> markSynced<T>(Future<T> action) async {
  final result = await action;
  SyncService.instance.markDirty();
  return result;
}

/// Đồng bộ SQLite <-> Cloud Firestore.
///
/// * Dữ liệu cá nhân: `users/{uid}/{bảng}/{id}` (SQLite là bản làm việc, Firestore là bản sao lưu).
/// * Nhóm chia tiền: `groups/{gid}` (+ `expenses`, `settlements`) dùng chung giữa các thành viên.
///
/// Chỉ hoạt động khi người dùng đăng nhập bằng Firebase Auth.
class SyncService {
  SyncService._();
  static final SyncService instance = SyncService._();

  static const List<String> _tables = [
    'wallets',
    'budgets',
    'budget_items',
    'savings_goals',
    'goal_contributions',
    'transactions',
    'receipt_files',
    'debts',
    'debt_payments',
    'recurring_transactions',
    'bill_reminders',
    'category_settings',
  ];
  static const _extendedTables = {
    'receipt_files', 'recurring_transactions', 'bill_reminders', 'category_settings',
  };

  static const Duration _timeout = Duration(seconds: 15);

  /// Tăng lên khi dữ liệu local thay đổi do đồng bộ (để UI nạp lại).
  final ValueNotifier<int> revision = ValueNotifier<int>(0);
  final ValueNotifier<String> status = ValueNotifier<String>('Chưa bật đồng bộ');

  bool _active = false;
  String _uid = '';
  String _name = '';
  String _email = '';
  Timer? _timer;
  StreamSubscription<List<ConnectivityResult>>? _connectivity;
  Map<String, Map<String, String>> _synced = {};
  int _changeVersion = 0;
  Future<void> _dirtyWrite = Future<void>.value();
  Future<void> _syncQueue = Future<void>.value();

  Future<T> _serialize<T>(Future<T> Function() operation) {
    final result = _syncQueue.then((_) => operation());
    _syncQueue = result.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return result;
  }

  void _checkSession(String uid) {
    if (!_active || _uid != uid || _sqlite.uid != uid) {
      throw const SyncException('Phiên đồng bộ đã thay đổi.');
    }
  }

  bool get isActive => _active;
  FirebaseFirestore get _fs => FirebaseFirestore.instance;
  SQLiteDatabaseService get _sqlite => SQLiteDatabaseService.instance;

  bool _canSync(UserModel user) {
    try {
      final current = fb.FirebaseAuth.instance.currentUser;
      return current != null && current.uid == user.uid;
    } catch (_) {
      return false;
    }
  }

  String _now() {
    final n = DateTime.now();
    return '${two(n.hour)}:${two(n.minute)}';
  }

  String _describe(Object e) {
    if (e is TimeoutException) return 'Không có kết nối mạng';
    if (e is FirebaseException) {
      if (e.code == 'permission-denied') {
        return 'Firestore từ chối quyền truy cập – cần cập nhật Firestore Rules';
      }
      return e.message ?? e.code;
    }
    return '$e';
  }

  void _onWriteError(Object e) {
    status.value = 'Lỗi ghi Firestore: ${_describe(e)}';
  }

  // ================= LIFECYCLE ================= //

  void stop() {
    _timer?.cancel();
    _timer = null;
    _connectivity?.cancel();
    _connectivity = null;
    _active = false;
    _synced = {};
    status.value = 'Chưa bật đồng bộ';
  }

  Future<void> start(UserModel user) async {
    stop();
    if (!_canSync(user)) {
      status.value = 'Chưa đồng bộ (đang dùng tài khoản cục bộ)';
      return;
    }
    _active = true;
    _uid = user.uid;
    _name = user.fullName;
    _email = user.email.trim().toLowerCase();
    status.value = 'Đang đồng bộ...';
    _connectivity = Connectivity().onConnectivityChanged.listen((connections) async {
      if (!_active || _uid != user.uid || !AppSettings.autoSync ||
          connections.every((result) => result == ConnectivityResult.none)) {
        return;
      }
      final prefs = await SharedPreferences.getInstance();
      if (prefs.getBool('sync_dirty_${user.uid}') == true ||
          prefs.getBool('sync_extended_v1_${user.uid}') != true) {
        _scheduleSync(user.uid);
      }
    }, onError: (Object _) {});

    // Hồ sơ công khai để người khác tìm theo email khi thêm vào nhóm.
    _fs
        .collection('users')
        .doc(_uid)
        .set({
          'email': _email,
          'displayName': _name,
          'updatedAt': DateTime.now().toIso8601String(),
        }, SetOptions(merge: true))
        .catchError(_onWriteError);

    final changed = await _serialize(() => _syncAll(user.uid));
    if (changed) revision.value++;
  }

  /// Nút "Đồng bộ ngay". Trả về thông báo lỗi hoặc null nếu thành công.
  Future<String?> syncNow() async {
    if (!_active) return 'Cần đăng nhập bằng tài khoản Firebase để đồng bộ.';
    final uid = _uid;
    final changed = await _serialize(() => _syncAll(uid, backup: true));
    if (changed) revision.value++;
    return status.value.startsWith('Lỗi') ? status.value : null;
  }

  /// Chỉ cho phép đồng bộ khi dùng Wi-Fi/Ethernet nếu người dùng bật "Chỉ đồng bộ khi dùng Wi-Fi".
  Future<bool> _networkAllowed() async {
    if (!AppSettings.wifiOnly) return true;
    try {
      final result = await Connectivity().checkConnectivity();
      return result.contains(ConnectivityResult.wifi) || result.contains(ConnectivityResult.ethernet);
    } catch (_) {
      return true;
    }
  }

  /// Còn thay đổi chưa được đẩy lên đám mây?
  Future<bool> hasPendingChanges() async {
    if (!_active) return false;
    await _dirtyWrite;
    final prefs = await SharedPreferences.getInstance();
    return prefs.getBool('sync_dirty_$_uid') ?? false;
  }

  /// Khôi phục dữ liệu từ đám mây (ghi đè dữ liệu cá nhân trên máy bằng bản đã sao lưu).
  Future<String?> restoreFromCloud() async {
    if (!_active) return 'Cần đăng nhập bằng tài khoản Firebase để khôi phục.';
    final uid = _uid;
    final changed = await _serialize(() => _syncAll(uid, restore: true));
    if (changed) revision.value++;
    return status.value.startsWith('Lỗi') ? status.value : null;
  }

  void markDirty() {
    if (!_active) return;
    final uid = _uid;
    _changeVersion++;
    _dirtyWrite = SharedPreferences.getInstance().then((p) async {
      await p.setBool('sync_dirty_$uid', true);
    });
    if (!AppSettings.autoSync) {
      status.value = 'Có thay đổi chưa sao lưu (đồng bộ tự động đang tắt)';
      return;
    }
    _scheduleSync(uid);
  }

  void _scheduleSync(String uid) {
    if (!_active || _uid != uid) return;
    _timer?.cancel();
    _timer = Timer(const Duration(milliseconds: 600), () async {
      if (!_active || _uid != uid || !AppSettings.autoSync) return;
      if (!await _networkAllowed()) {
        status.value = 'Đang chờ Wi-Fi để đồng bộ';
        return;
      }
      final changed = await _serialize(() => _syncAll(uid, includeGroups: false));
      if (changed) revision.value++;
    });
  }

  // ================= PERSONAL DATA ================= //

  Future<bool> _syncAll(
    String uid, {
    bool backup = false,
    bool restore = false,
    bool includeGroups = true,
  }) async {
    var changed = false;
    try {
      _checkSession(uid);
      await _dirtyWrite;
      final prefs = await SharedPreferences.getInstance();
      final dirtyKey = 'sync_dirty_$uid';
      final knownKey = 'sync_known_rows_$uid';
      final upgradeKey = 'sync_extended_v1_$uid';
      final dirty = prefs.getBool(dirtyKey) ?? false;
      final upgrade = prefs.getBool(upgradeKey) != true;
      final version = _changeVersion;
      if (_synced.isEmpty) {
        final known = jsonDecode(prefs.getString(knownKey) ?? '{}') as Map;
        _synced = {
          for (final entry in known.entries)
            entry.key as String: {for (final id in entry.value as List) id as String: ''},
        };
      }
      final db = await _sqlite.readyDatabase;
      final pushOnly = !includeGroups && dirty && !upgrade;
      var remote = pushOnly
          ? <String, Map<String, Map<String, dynamic>>>{}
          : await _fetchRemote(uid);
      _checkSession(uid);
      if (restore && remote.values.every((rows) => rows.isEmpty)) {
        throw const SyncException('Chưa có bản sao lưu trên Firestore.');
      }
      final applyRemote = restore || (!dirty && !backup);
      if (applyRemote && version == _changeVersion &&
          remote.values.any((rows) => rows.isNotEmpty)) {
        final before = _snapshot(await _localRows(db, uid));
        await _apply(remote, uid, preserveLocalExtensions: upgrade && !restore, version: version);
        final after = _snapshot(await _localRows(db, uid));
        changed = jsonEncode(before) != jsonEncode(after);
      }
      if (!restore && (dirty || backup || upgrade || remote.values.every((rows) => rows.isEmpty))) {
        if (upgrade && !dirty && !backup) _synced = _snapshot(remote);
        await _push(uid);
        if (!pushOnly && version == _changeVersion && (dirty || backup)) {
          final before = _snapshot(await _localRows(db, uid));
          remote = await _fetchRemote(uid);
          await _apply(remote, uid, preserveLocalExtensions: false, version: version);
          final after = _snapshot(await _localRows(db, uid));
          changed = jsonEncode(before) != jsonEncode(after);
        }
      } else if (version == _changeVersion) {
        _synced = _snapshot(remote);
      }
      _checkSession(uid);
      await prefs.setString(knownKey, jsonEncode({
        for (final entry in _synced.entries) entry.key: entry.value.keys.toList(),
      }));
      if (version == _changeVersion) {
        await prefs.setBool(dirtyKey, false);
        await prefs.setBool(upgradeKey, true);
      }
      final g = includeGroups ? await pullGroups() : (error: null, changed: false);
      changed = changed || g.changed;
      status.value = g.error == null ? 'Đã đồng bộ lúc ${_now()}' : 'Lỗi đồng bộ nhóm: ${g.error}';
    } catch (e) {
      if (_active && _uid == uid) status.value = 'Lỗi đồng bộ: ${_describe(e)}';
    }
    return changed;
  }

  Future<Map<String, Map<String, Map<String, dynamic>>>> _fetchRemote(String uid) async {
    final result = <String, Map<String, Map<String, dynamic>>>{};
    for (final t in _tables) {
      _checkSession(uid);
      final snap = await _fs.collection('users').doc(uid).collection(t)
          .get(const GetOptions(source: Source.server)).timeout(_timeout);
      result[t] = {
        for (final d in snap.docs)
          if (d.data()['deleted'] != true) d.id: Map<String, dynamic>.from(d.data()),
      };
    }
    return result;
  }

  Future<Map<String, Map<String, Map<String, Object?>>>> _localRows(DatabaseExecutor db, String uid) async {
    final queries = <String, String>{
      'wallets': 'SELECT * FROM wallets WHERE user_id = ?',
      'budgets': 'SELECT * FROM budgets WHERE user_id = ?',
      'budget_items':
          'SELECT bi.* FROM budget_items bi JOIN budgets b ON b.id = bi.budget_id WHERE b.user_id = ?',
      'savings_goals': 'SELECT * FROM savings_goals WHERE user_id = ?',
      'goal_contributions':
          'SELECT c.* FROM goal_contributions c JOIN savings_goals g ON g.id = c.goal_id WHERE g.user_id = ?',
      'transactions': 'SELECT * FROM transactions WHERE user_id = ?',
      'receipt_files': '''
          SELECT a.id, a.transaction_id, a.mime_type, a.created_at FROM attachments a
          JOIN transactions t ON t.id = a.transaction_id WHERE t.user_id = ?
        ''',
      'recurring_transactions': 'SELECT * FROM recurring_transactions WHERE user_id = ?',
      'bill_reminders': 'SELECT * FROM bill_reminders WHERE user_id = ?',
      'debts': 'SELECT * FROM debts WHERE user_id = ?',
      'debt_payments':
          'SELECT p.* FROM debt_payments p JOIN debts d ON d.id = p.debt_id WHERE d.user_id = ?',
    };
    final result = <String, Map<String, Map<String, Object?>>>{};
    for (final t in _tables) {
      if (t == 'category_settings') {
        final prefs = await SharedPreferences.getInstance();
        final data = prefs.getString(Categories.storageKey(uid));
        result[t] = {if (data != null) 'lists': {'data': data}};
        continue;
      }
      final rows = await db.rawQuery(queries[t]!, [uid]);
      result[t] = {for (final r in rows) (r['id'] as String): Map<String, Object?>.from(r)};
    }
    return result;
  }

  String _json(Map<String, Object?> row) =>
      jsonEncode(SplayTreeMap<String, Object?>.from(row)..remove('chunk_count'));

  Map<String, Map<String, String>> _snapshot(Map<String, Map<String, Map<String, Object?>>> rows) {
    return {
      for (final t in _tables)
        t: SplayTreeMap<String, String>.from({
          for (final e in rows[t]!.entries) e.key: _json(e.value),
        }),
    };
  }

  /// Chỉ cập nhật mốc đồng bộ sau khi Firestore xác nhận các ghi thay đổi.
  Future<void> _push(String uid) async {
    final db = await _sqlite.readyDatabase;
    final rows = await _localRows(db, uid);
    _checkSession(uid);
    final next = <String, Map<String, String>>{};

    var batch = _fs.batch();
    var count = 0;
    Future<void> flush() async {
      await batch.commit().timeout(_timeout);
      _checkSession(uid);
      batch = _fs.batch();
      count = 0;
    }

    for (final t in _tables) {
      final col = _fs.collection('users').doc(uid).collection(t);
      final prev = _synced[t] ?? const <String, String>{};
      final cur = <String, String>{};
      for (final e in rows[t]!.entries) {
        final j = _json(e.value);
        cur[e.key] = j;
        if (prev[e.key] != j) {
          if (t == 'receipt_files') {
            if (count > 0) await flush();
            await _uploadReceipt(db, uid, e.key, e.value);
          } else {
            batch.set(col.doc(e.key), e.value);
            if (++count >= 400) await flush();
          }
        }
      }
      for (final id in prev.keys) {
        if (!cur.containsKey(id)) {
          if (t == 'receipt_files') {
            await _deleteCloudReceipt(uid, id);
          } else {
            batch.delete(col.doc(id));
            if (++count >= 400) await flush();
          }
        }
      }
      next[t] = cur;
    }
    if (count > 0) await flush();
    _synced = next;
  }

  Future<void> _apply(
    Map<String, Map<String, Map<String, dynamic>>> remote,
    String uid, {
    required bool preserveLocalExtensions,
    required int version,
  }) async {
    final db = await _sqlite.readyDatabase;
    final receiptPaths = <String, String>{};
    for (final entry in remote['receipt_files']!.entries) {
      receiptPaths[entry.key] = await _restoreReceipt(db, uid, entry.key, entry.value);
    }
    _checkSession(uid);
    if (version != _changeVersion) return;
    await db.transaction((txn) async {
      _checkSession(uid);
      if (version != _changeVersion) return;
      final local = await _localRows(txn, uid);

      for (final t in _tables) {
        if (t == 'category_settings') continue;
        final table = t == 'receipt_files' ? 'attachments' : t;
        for (final entry in remote[t]!.entries) {
          final existing = local[t]![entry.key];
          final row = Map<String, Object?>.from(entry.value);
          if (t == 'receipt_files') {
            row.remove('chunk_count');
            row['file_uri'] = receiptPaths[entry.key]!;
          }
          if (existing != null) {
            if (_json(existing) == _json(row)) continue;
            final updated = Map<String, Object?>.from(row)..remove('id');
            await txn.update(table, updated, where: 'id = ?', whereArgs: [entry.key]);
          } else {
            await txn.insert(table, row, conflictAlgorithm: ConflictAlgorithm.ignore);
          }
        }
      }

      for (final t in _tables.reversed) {
        if (t == 'wallets' || t == 'category_settings') continue;
        if (preserveLocalExtensions && _extendedTables.contains(t)) continue;
        final table = t == 'receipt_files' ? 'attachments' : t;
        for (final id in local[t]!.keys) {
          if (!remote[t]!.containsKey(id)) {
            await txn.delete(table, where: 'id = ?', whereArgs: [id]);
          }
        }
      }
    });
    _checkSession(uid);
    if (version != _changeVersion) return;
    final categories = remote['category_settings']!['lists']?['data'] as String?;
    if (categories != null || !preserveLocalExtensions) {
      final prefs = await SharedPreferences.getInstance();
      final key = Categories.storageKey(uid);
      if (categories == prefs.getString(key)) return;
      if (categories == null) {
        await prefs.remove(key);
      } else {
        await prefs.setString(key, categories);
      }
      _checkSession(uid);
      await Categories.load(uid);
    }
  }

  // ================= SHARED GROUPS ================= //

  Future<String> _groupDigest(Database db) async {
    final buffer = StringBuffer();
    for (final t in const [
      'expense_groups',
      'group_members',
      'group_expenses',
      'group_expense_shares',
      'group_settlements',
    ]) {
      buffer.write(jsonEncode(await db.query(t, orderBy: 'id')));
    }
    return buffer.toString();
  }

  /// Tải các nhóm mà người dùng là thành viên về SQLite.
  Future<({String? error, bool changed})> pullGroups() async {
    if (!_active) return (error: null, changed: false);
    try {
      final db = await _sqlite.readyDatabase;
      final before = await _groupDigest(db);

      final qs = await _fs
          .collection('groups')
          .where('memberUids', arrayContains: _uid)
          .get(const GetOptions(source: Source.server))
          .timeout(_timeout);

      final remoteIds = <String>{};
      for (final doc in qs.docs) {
        remoteIds.add(doc.id);
        final expenses = await doc.reference.collection('expenses')
            .get(const GetOptions(source: Source.server)).timeout(_timeout);
        final settlements = await doc.reference.collection('settlements')
            .get(const GetOptions(source: Source.server)).timeout(_timeout);
        await _applyGroup(db, doc.id, doc.data(), expenses.docs, settlements.docs);
      }
      await _pushMissingGroups(db, remoteIds);

      final after = await _groupDigest(db);
      return (error: null, changed: before != after);
    } catch (e) {
      return (error: _describe(e), changed: false);
    }
  }

  Future<void> _ensureUser(DatabaseExecutor txn, String id, String? email, String? name) async {
    final existing = await txn.query('users', columns: ['id'], where: 'id = ?', whereArgs: [id], limit: 1);
    if (existing.isNotEmpty) return;

    var mail = (email ?? '').trim().toLowerCase();
    if (mail.isEmpty) {
      mail = id.startsWith('contact_') ? '$id@contacts.smartspend.local' : '$id@remote.smartspend.local';
    } else {
      final dup = await txn.query('users', columns: ['id'], where: 'LOWER(email) = ?', whereArgs: [mail], limit: 1);
      if (dup.isNotEmpty) mail = '$id@remote.smartspend.local';
    }
    await txn.insert('users', {
      'id': id,
      'email': mail,
      'display_name': (name == null || name.trim().isEmpty) ? 'Thành viên' : name.trim(),
      'password_hash': '*',
    });
  }

  Future<void> _applyGroup(
    Database db,
    String gid,
    Map<String, dynamic> data,
    List<QueryDocumentSnapshot<Map<String, dynamic>>> expenseDocs,
    List<QueryDocumentSnapshot<Map<String, dynamic>>> settlementDocs,
  ) async {
    final ownerUid = (data['ownerUid'] as String?) ?? _uid;
    final members = [
      for (final m in (data['members'] as List?) ?? const []) Map<String, dynamic>.from(m as Map),
    ];

    await db.transaction((txn) async {
      // Chủ nhóm + nhóm
      String? ownerName;
      String? ownerEmail;
      for (final m in members) {
        if (m['uid'] == ownerUid) {
          ownerName = m['name'] as String?;
          ownerEmail = m['email'] as String?;
        }
      }
      await _ensureUser(txn, ownerUid, ownerEmail, ownerName ?? 'Chủ nhóm');

      final groupName = (data['name'] as String?) ?? 'Nhóm';
      final g = await txn.query('expense_groups', columns: ['id'], where: 'id = ?', whereArgs: [gid], limit: 1);
      if (g.isEmpty) {
        await txn.insert('expense_groups', {'id': gid, 'owner_id': ownerUid, 'name': groupName});
      } else {
        await txn.update('expense_groups', {'name': groupName}, where: 'id = ?', whereArgs: [gid]);
      }

      // Thành viên
      for (final m in members) {
        final mid = m['id'] as String;
        final uid = m['uid'] as String?;
        final userId = (uid != null && uid.isNotEmpty) ? uid : 'contact_$mid';
        final name = (m['name'] as String?) ?? 'Thành viên';

        final byId = await txn.query('group_members', columns: ['id'], where: 'id = ?', whereArgs: [mid], limit: 1);
        if (byId.isNotEmpty) {
          if (userId != _uid) {
            await txn.update('group_members', {'display_name': name}, where: 'id = ?', whereArgs: [mid]);
          }
          continue;
        }
        final byUser = await txn.query(
          'group_members',
          columns: ['id'],
          where: 'group_id = ? AND user_id = ?',
          whereArgs: [gid, userId],
          limit: 1,
        );
        if (byUser.isNotEmpty) continue;

        await _ensureUser(txn, userId, m['email'] as String?, name);
        await txn.insert('group_members', {
          'id': mid,
          'group_id': gid,
          'user_id': userId,
          'display_name': name,
        });
      }

      // Khoản chi
      final remoteExpenseIds = <String>{};
      for (final d in expenseDocs) {
        final e = d.data();
        remoteExpenseIds.add(d.id);
        final contributors = e['payerAmounts'];
        final row = {
          'group_id': gid,
          'paid_by_member_id': e['paidByMemberId'],
          'payer_amounts': contributors is Map ? jsonEncode(contributors) : null,
          'description': e['description'],
          'amount': (e['amount'] as num).toInt(),
          'occurred_on': e['occurredOn'],
        };
        final existing = await txn.query('group_expenses', columns: ['id'], where: 'id = ?', whereArgs: [d.id], limit: 1);
        if (existing.isEmpty) {
          await txn.insert('group_expenses', {'id': d.id, ...row});
        } else {
          await txn.update('group_expenses', row, where: 'id = ?', whereArgs: [d.id]);
        }
        await txn.delete('group_expense_shares', where: 'expense_id = ?', whereArgs: [d.id]);
        final shares = Map<String, dynamic>.from((e['shares'] as Map?) ?? const {});
        for (final s in shares.entries) {
          await txn.insert('group_expense_shares', {
            'id': 'ges_${d.id}_${s.key}',
            'expense_id': d.id,
            'member_id': s.key,
            'share_amount': (s.value as num).toInt(),
          });
        }
      }
      final localExpenses = await txn.query('group_expenses', columns: ['id'], where: 'group_id = ?', whereArgs: [gid]);
      for (final r in localExpenses) {
        final id = r['id'] as String;
        if (!remoteExpenseIds.contains(id)) {
          await txn.delete('group_expense_shares', where: 'expense_id = ?', whereArgs: [id]);
          await txn.delete('group_expenses', where: 'id = ?', whereArgs: [id]);
        }
      }

      // Thanh toán nội bộ
      final remoteSettlementIds = <String>{};
      for (final d in settlementDocs) {
        final s = d.data();
        remoteSettlementIds.add(d.id);
        final existing = await txn.query('group_settlements', columns: ['id'], where: 'id = ?', whereArgs: [d.id], limit: 1);
        if (existing.isEmpty) {
          await txn.insert('group_settlements', {
            'id': d.id,
            'group_id': gid,
            'from_member_id': s['fromMemberId'],
            'to_member_id': s['toMemberId'],
            'amount': (s['amount'] as num).toInt(),
            'occurred_on': s['occurredOn'],
          });
        }
      }
      final localSettlements = await txn.query('group_settlements', columns: ['id'], where: 'group_id = ?', whereArgs: [gid]);
      for (final r in localSettlements) {
        final id = r['id'] as String;
        if (!remoteSettlementIds.contains(id)) {
          await txn.delete('group_settlements', where: 'id = ?', whereArgs: [id]);
        }
      }
    });
  }

  /// Nhóm tạo trước khi bật đồng bộ (chỉ có ở local) -> đưa lên Firestore.
  Future<void> _pushMissingGroups(Database db, Set<String> remoteIds) async {
    final mine = await db.query('expense_groups', columns: ['id'], where: 'owner_id = ?', whereArgs: [_uid]);
    for (final r in mine) {
      final gid = r['id'] as String;
      if (remoteIds.contains(gid)) continue;
      await upsertGroup(gid, create: true);
      final expenses = await db.query('group_expenses', columns: ['id'], where: 'group_id = ?', whereArgs: [gid]);
      for (final e in expenses) {
        await upsertExpense(gid, e['id'] as String);
      }
      final settlements = await db.query('group_settlements', columns: ['id'], where: 'group_id = ?', whereArgs: [gid]);
      for (final s in settlements) {
        await upsertSettlement(gid, s['id'] as String);
      }
    }
  }

  Future<void> upsertGroup(String gid, {bool create = false}) async {
    if (!_active) return;
    try {
      final db = await _sqlite.readyDatabase;
      final g = await db.query('expense_groups', where: 'id = ?', whereArgs: [gid], limit: 1);
      if (g.isEmpty) return;
      final rows = await db.rawQuery('''
        SELECT m.id, m.user_id, m.display_name, u.email
        FROM group_members m JOIN users u ON u.id = m.user_id
        WHERE m.group_id = ? ORDER BY m.rowid
      ''', [gid]);

      final members = <Map<String, Object?>>[];
      final uids = <String>[];
      for (final r in rows) {
        final userId = r['user_id'] as String;
        final real = !userId.startsWith('contact_');
        final isMe = userId == _uid;
        var email = isMe ? _email : r['email'] as String?;
        if (email != null && email.endsWith('.smartspend.local')) email = null;
        members.add({
          'id': r['id'],
          'uid': real ? userId : null,
          'name': isMe ? _name : r['display_name'],
          'email': real ? email : null,
        });
        if (real) uids.add(userId);
      }

      final ref = _fs.collection('groups').doc(gid);
      if (create) {
        ref.set({
          'name': g.first['name'],
          'ownerUid': g.first['owner_id'],
          'memberUids': uids,
          'members': members,
          'createdAt': DateTime.now().toIso8601String(),
        }).catchError(_onWriteError);
      } else {
        ref.set({
          'name': g.first['name'],
          'members': members,
          'memberUids': FieldValue.arrayUnion(uids),
        }, SetOptions(merge: true)).catchError(_onWriteError);
      }
    } catch (e) {
      status.value = 'Lỗi đồng bộ nhóm: ${_describe(e)}';
    }
  }

  Future<void> upsertExpense(String gid, String expenseId) async {
    if (!_active) return;
    try {
      final db = await _sqlite.readyDatabase;
      final rows = await db.query('group_expenses', where: 'id = ?', whereArgs: [expenseId], limit: 1);
      if (rows.isEmpty) return;
      final shareRows = await db.query('group_expense_shares', where: 'expense_id = ?', whereArgs: [expenseId]);
      final e = rows.first;
      final contributors = e['payer_amounts'] as String?;
      _fs.collection('groups').doc(gid).collection('expenses').doc(expenseId).set({
        'description': e['description'],
        'amount': e['amount'],
        'paidByMemberId': e['paid_by_member_id'],
        if (contributors != null) 'payerAmounts': jsonDecode(contributors),
        'occurredOn': e['occurred_on'],
        'shares': {for (final s in shareRows) (s['member_id'] as String): s['share_amount']},
        'createdBy': _uid,
      }).catchError(_onWriteError);
    } catch (e) {
      status.value = 'Lỗi đồng bộ nhóm: ${_describe(e)}';
    }
  }

  Future<void> deleteExpense(String gid, String expenseId) async {
    if (!_active) return;
    _fs.collection('groups').doc(gid).collection('expenses').doc(expenseId).delete().catchError(_onWriteError);
  }

  Future<void> upsertSettlement(String gid, String settlementId) async {
    if (!_active) return;
    try {
      final db = await _sqlite.readyDatabase;
      final rows = await db.query('group_settlements', where: 'id = ?', whereArgs: [settlementId], limit: 1);
      if (rows.isEmpty) return;
      final s = rows.first;
      _fs.collection('groups').doc(gid).collection('settlements').doc(settlementId).set({
        'fromMemberId': s['from_member_id'],
        'toMemberId': s['to_member_id'],
        'amount': s['amount'],
        'occurredOn': s['occurred_on'],
      }).catchError(_onWriteError);
    } catch (e) {
      status.value = 'Lỗi đồng bộ nhóm: ${_describe(e)}';
    }
  }

  /// Thêm người dùng SmartSpend khác (theo email) vào nhóm. Trả về tên người được thêm.
  Future<String> addUserToGroup(String gid, String rawEmail) async {
    if (!_active) {
      throw const SyncException('Cần đăng nhập bằng tài khoản Firebase (có mạng) để thêm người dùng vào nhóm.');
    }
    final email = rawEmail.trim().toLowerCase();
    if (email == _email) throw const SyncException('Đó là tài khoản của bạn.');

    QuerySnapshot<Map<String, dynamic>> qs;
    try {
      qs = await _fs
          .collection('users')
          .where('email', isEqualTo: email)
          .limit(1)
          .get(const GetOptions(source: Source.server))
          .timeout(_timeout);
    } catch (e) {
      throw SyncException(_describe(e));
    }
    if (qs.docs.isEmpty) {
      throw const SyncException(
        'Không tìm thấy tài khoản SmartSpend với email này. Người đó cần đăng nhập app (có mạng) ít nhất một lần.',
      );
    }

    final doc = qs.docs.first;
    final theirUid = doc.id;
    final theirName = (doc.data()['displayName'] as String?)?.trim().isNotEmpty == true
        ? (doc.data()['displayName'] as String).trim()
        : email.split('@').first;

    final db = await _sqlite.readyDatabase;
    final dup = await db.query(
      'group_members',
      columns: ['id'],
      where: 'group_id = ? AND user_id = ?',
      whereArgs: [gid, theirUid],
      limit: 1,
    );
    if (dup.isNotEmpty) throw SyncException('$theirName đã ở trong nhóm.');

    await db.transaction((txn) async {
      await _ensureUser(txn, theirUid, email, theirName);
      await txn.insert('group_members', {
        'id': 'gm_${DateTime.now().microsecondsSinceEpoch}',
        'group_id': gid,
        'user_id': theirUid,
        'display_name': theirName,
      });
    });
    await upsertGroup(gid);
    return theirName;
  }
}
