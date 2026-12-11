import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite/sqflite.dart' as sqflite;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:smart_spend/services/sqlite_database_service.dart';

void main() {
  test('DL-01 nâng cấp SQLite v2 lên v6 giữ dữ liệu và băm mật khẩu cũ', () async {
    sqfliteFfiInit();
    final factory = createDatabaseFactoryFfi(noIsolate: true);
    sqflite.databaseFactory = factory;
    final temp = await Directory.systemTemp.createTemp('smartspend_migration_');
    addTearDown(() => temp.delete(recursive: true));
    await factory.setDatabasesPath(temp.path);

    // Fixture đại diện cho các bảng đã có trước khi v3 bổ sung lịch và mô tả nhóm.
    final old = await sqflite.openDatabase(
      '${temp.path}/smart_spend.db',
      version: 2,
      onCreate: (db, _) async {
        await db.execute(
          'CREATE TABLE expense_groups (id TEXT PRIMARY KEY, owner_id TEXT NOT NULL, name TEXT NOT NULL)',
        );
        await db.execute(
          'CREATE TABLE transactions (id TEXT PRIMARY KEY, user_id TEXT NOT NULL, amount INTEGER NOT NULL)',
        );
        await db.execute(
          'CREATE TABLE debts (id TEXT PRIMARY KEY, principal_amount INTEGER NOT NULL, due_on TEXT)',
        );
        await db.execute(
          'CREATE TABLE group_expenses (id TEXT PRIMARY KEY, paid_by_member_id TEXT NOT NULL, amount INTEGER NOT NULL)',
        );
        await db.execute(
          'CREATE TABLE users (id TEXT PRIMARY KEY, email TEXT NOT NULL, display_name TEXT NOT NULL, password_hash TEXT NOT NULL, created_at TEXT NOT NULL)',
        );
      },
    );
    final group = {'id': 'g1', 'owner_id': 'u1', 'name': 'Chuyến đi'};
    final entry = {'id': 't1', 'user_id': 'u1', 'amount': 25000};
    final debt = {'id': 'd1', 'principal_amount': 100000, 'due_on': '2024-01-31'};
    final expense = {'id': 'e1', 'paid_by_member_id': 'm1', 'amount': 200000};
    const legacyPassword = 'Mật khẩu cũ 123';
    for (final (id, password) in [
      ('local_1', legacyPassword),
      ('local_2', legacyPassword),
      ('firebase_1', '*'),
      ('default_user', '123456'),
    ]) {
      await old.insert('users', {
        'id': id,
        'email': '$id@example.com',
        'display_name': id,
        'password_hash': password,
        'created_at': '2024-01-01T00:00:00Z',
      });
    }
    await old.insert('expense_groups', group);
    await old.insert('transactions', entry);
    await old.insert('debts', debt);
    await old.insert('group_expenses', expense);
    await old.close();

    final migrated = await SQLiteDatabaseService.instance.database;
    addTearDown(migrated.close);
    expect(await migrated.getVersion(), 6);
    expect(await migrated.query('group_expenses'), [{...expense, 'payer_amounts': null}]);
    expect(await migrated.query('debts'), [{...debt, 'installment_amount': null}]);
    expect(await migrated.query('transactions'), [entry]);
    expect(await migrated.query('expense_groups'), [
      {...group, 'description': null},
    ]);
    expect(await migrated.query('bill_reminders'), isEmpty);
    expect(await migrated.query('recurring_transactions'), isEmpty);
    final credentials = {
      for (final row in await migrated.query('users'))
        row['id']: row['password_hash'] as String,
    };
    for (final id in ['local_1', 'local_2']) {
      expect(credentials[id], startsWith(r'pbkdf2-sha256-v1$'));
      expect(credentials[id], isNot(legacyPassword));
    }
    expect(credentials['local_1'], isNot(credentials['local_2']));
    expect(credentials['firebase_1'], '*');
    expect(credentials['default_user'], '*');
    final service = SQLiteDatabaseService.instance;
    expect((await service.getUserByEmailAndPassword('LOCAL_1@example.com', legacyPassword))?.uid, 'local_1');
    expect(await service.getUserByEmailAndPassword('local_1@example.com', 'sai'), isNull);
    expect(await service.getUserByEmailAndPassword('firebase_1@example.com', '*'), isNull);
  });
}
