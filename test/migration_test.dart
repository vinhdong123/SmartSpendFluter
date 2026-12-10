import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite/sqflite.dart' as sqflite;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:smart_spend/services/sqlite_database_service.dart';

void main() {
  test('DL-01 nâng cấp SQLite v2 lên v5 giữ nhóm, khoản chi và khoản nợ cũ', () async {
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
      },
    );
    final group = {'id': 'g1', 'owner_id': 'u1', 'name': 'Chuyến đi'};
    final entry = {'id': 't1', 'user_id': 'u1', 'amount': 25000};
    final debt = {'id': 'd1', 'principal_amount': 100000, 'due_on': '2024-01-31'};
    final expense = {'id': 'e1', 'paid_by_member_id': 'm1', 'amount': 200000};
    await old.insert('expense_groups', group);
    await old.insert('transactions', entry);
    await old.insert('debts', debt);
    await old.insert('group_expenses', expense);
    await old.close();

    final migrated = await SQLiteDatabaseService.instance.database;
    addTearDown(migrated.close);
    expect(await migrated.getVersion(), 5);
    expect(await migrated.query('group_expenses'), [{...expense, 'payer_amounts': null}]);
    expect(await migrated.query('debts'), [{...debt, 'installment_amount': null}]);
    expect(await migrated.query('transactions'), [entry]);
    expect(await migrated.query('expense_groups'), [
      {...group, 'description': null},
    ]);
    expect(await migrated.query('bill_reminders'), isEmpty);
    expect(await migrated.query('recurring_transactions'), isEmpty);
  });
}
