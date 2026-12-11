import 'dart:io';
import 'dart:math';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart' as firebase;
import 'package:firebase_core/firebase_core.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:smart_spend/controllers/group_debt_controller.dart';
import 'package:smart_spend/controllers/settings_controller.dart';
import 'package:smart_spend/controllers/transaction_controller.dart';
import 'package:smart_spend/core/constants/categories.dart';
import 'package:smart_spend/core/utils/app_settings.dart';
import 'package:smart_spend/firebase_options.dart';
import 'package:smart_spend/models/user_model.dart';
import 'package:smart_spend/services/extra_queries.dart';
import 'package:smart_spend/services/sqlite_database_service.dart';
import 'package:smart_spend/services/sync_service.dart';
import 'package:sqflite/sqflite.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  const live = bool.fromEnvironment('SMARTSPEND_LIVE_QA');
  const emulated = bool.fromEnvironment('SMARTSPEND_QA_EMULATORS');
  const server = GetOptions(source: Source.server);
  const deadline = Duration(seconds: 25);
  final sqlite = SQLiteDatabaseService.instance;
  final sync = SyncService.instance;
  Directory? temp;
  final password = 'Qa!${Random.secure().nextInt(1 << 32)}_2026';
  final suffix =
      '${DateTime.now().microsecondsSinceEpoch}-${Random.secure().nextInt(1 << 20)}';

  setUpAll(() async {
    if (!live) return;
    await Firebase.initializeApp(
      options: DefaultFirebaseOptions.currentPlatform,
    );
    final auth = firebase.FirebaseAuth.instance;
    if (emulated) {
      // Forward both Firebase ports with adb reverse before running this test.
      await auth.useAuthEmulator('127.0.0.1', 9099, automaticHostMapping: false);
      FirebaseFirestore.instance.useFirestoreEmulator(
        '127.0.0.1',
        8080,
        automaticHostMapping: false,
      );
    }
    expect(
      auth.currentUser,
      isNull,
      reason: 'Use an isolated Android profile for live cloud QA.',
    );
    temp = await (await getTemporaryDirectory()).createTemp(
      'smartspend_live_qa_',
    );
    await databaseFactory.setDatabasesPath(temp!.path);
    SharedPreferences.setMockInitialValues({});
    AppSettings.autoSync = false;
  });

  tearDownAll(() async {
    final directory = temp;
    if (directory == null) return;
    sync.stop();
    await (await sqlite.database).close();
    await directory.delete(recursive: true);
  });

  Future<UserModel> selectAccount(String email, {bool create = false}) async {
    sync.stop();
    final auth = firebase.FirebaseAuth.instance;
    final result =
        await (create
                ? auth.createUserWithEmailAndPassword(
                    email: email,
                    password: password,
                  )
                : auth.signInWithEmailAndPassword(
                    email: email,
                    password: password,
                  ))
            .timeout(deadline);
    final uid = result.user!.uid;
    final user = UserModel(
      uid: uid,
      fullName: 'SmartSpend QA',
      email: email,
      createdAt: DateTime.now(),
    );
    sqlite.setCurrentUser(user);
    await sqlite.readyDatabase;
    await Future<void>.delayed(Duration.zero);
    return user;
  }

  Future<void> cleanup(UserModel? account, {String? groupId}) async {
    if (account == null) return;
    final auth = firebase.FirebaseAuth.instance;
    sync.stop();
    try {
      await FirebaseFirestore.instance.enableNetwork();
      if (auth.currentUser?.uid != account.uid) {
        await auth
            .signInWithEmailAndPassword(
              email: account.email,
              password: password,
            )
            .timeout(deadline);
      }
      final fs = FirebaseFirestore.instance;
      final userRef = fs.collection('users').doc(account.uid);
      final batch = fs.batch();
      for (final name in [
        'transactions', 'wallets', 'category_settings', 'recurring_transactions',
        'bill_reminders', 'receipt_files', 'receipt_chunks',
      ]) {
        final rows = await userRef
            .collection(name)
            .get(server)
            .timeout(deadline);
        for (final row in rows.docs) {
          batch.delete(row.reference);
        }
      }
      if (groupId != null) batch.delete(fs.collection('groups').doc(groupId));
      batch.delete(userRef);
      await batch.commit().timeout(deadline);
    } finally {
      if (auth.currentUser?.uid == account.uid) {
        await auth.currentUser!.delete().timeout(deadline);
        await auth.signOut();
      }
    }
  }

  testWidgets('DB-11 Thử lại ghi Firestore sau khi ngắt kết nối', (
    tester,
  ) async {
    final fs = FirebaseFirestore.instance;
    UserModel? account;
    try {
      account = await selectAccount(
        'smartspend-qa-offline-$suffix@example.com',
        create: true,
      );
      expect(await sync.syncNow(), isNull);
      final transactions = TransactionController();
      await fs.disableNetwork();
      final id = await transactions.addTransaction(
        title: 'QA thử lại',
        amount: 25000,
        isExpense: false,
        category: 'Lương',
        wallet: 'Tiền mặt',
        date: DateTime.now(),
      );
      expect(await sync.syncNow(), isNotNull);
      expect(await sync.hasPendingChanges(), isTrue);
      await fs.enableNetwork();
      expect(await sync.syncNow(), isNull);
      final rows = await fs
          .collection('users')
          .doc(account.uid)
          .collection('transactions')
          .get(server);
      expect(rows.docs.map((doc) => doc.id), [id]);
      expect(rows.docs.single.data()['amount'], 25000);
      expect(await sync.hasPendingChanges(), isFalse);
    } finally {
      await fs.enableNetwork();
      await cleanup(account);
    }
  }, skip: !live);

  testWidgets('Firestore lưu và khôi phục danh mục, lịch, hóa đơn và ảnh', (_) async {
    UserModel? account;
    String? originalReceipt;
    String? restoredReceipt;
    try {
      account = await selectAccount('smartspend-qa-full-$suffix@example.com', create: true);
      await Categories.load(account.uid);
      expect(await sync.syncNow(), isNull);
      await CategoryController().add('Danh mục thử', false, 'car');
      final future = DateTime.now().add(const Duration(days: 40));
      await RecurringController().save(
        isExpense: true, category: 'Danh mục thử', wallet: 'Tiền mặt',
        amount: 15000, frequency: 'monthly', startOn: future,
      );
      await BillController().save(title: 'Hóa đơn thử', amount: 25000, dueOn: future, repeatMonthly: true);
      final bytes = List<int>.generate(600 * 1024, (i) => i % 251);
      final image = await File('${temp!.path}/qa.png').writeAsBytes(bytes);
      final id = await TransactionController().addTransaction(
        title: 'Ảnh thử', amount: 19000, isExpense: true, category: 'Danh mục thử',
        wallet: 'Tiền mặt', date: DateTime.now(), receiptPath: image.path,
      );
      originalReceipt = await sqlite.getReceiptPath(id);
      expect(await sync.syncNow(), isNull);
      final cloud = FirebaseFirestore.instance.collection('users').doc(account.uid);
      expect((await cloud.collection('receipt_chunks').get(server)).size, 2);
      expect((await cloud.collection('category_settings').doc('lists').get(server)).exists, isTrue);

      final db = await sqlite.readyDatabase;
      await db.delete('attachments');
      await db.delete('bill_reminders');
      await db.delete('recurring_transactions');
      await db.delete('transactions');
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(Categories.storageKey(account.uid));
      await Categories.load(account.uid);
      expect(await sync.restoreFromCloud(), isNull);
      expect(Categories.labelExists('Danh mục thử'), isTrue);
      expect((await sqlite.getRecurring()).single.category, 'Danh mục thử');
      expect((await sqlite.getBills()).single.title, 'Hóa đơn thử');
      restoredReceipt = await sqlite.getReceiptPath(id);
      expect(restoredReceipt, isNot(originalReceipt));
      expect(await File(restoredReceipt!).readAsBytes(), bytes);

      await sqlite.removeReceipt(id);
      await BillController().delete((await sqlite.getBills()).single.id);
      await RecurringController().delete((await sqlite.getRecurring()).single.id);
      await CategoryController().delete(Categories.expense.singleWhere((c) => c.label == 'Danh mục thử'));
      expect(await sync.syncNow(), isNull);
      for (final name in ['receipt_files', 'receipt_chunks', 'bill_reminders', 'recurring_transactions']) {
        expect((await cloud.collection(name).get(server)).docs, isEmpty);
      }
    } finally {
      for (final receipt in [originalReceipt, restoredReceipt]) {
        if (receipt != null && await File(receipt).exists()) await File(receipt).delete();
      }
      await cleanup(account);
    }
  }, skip: !live);

  testWidgets('NH-09 Tài khoản được mời nhìn thấy nhóm Firestore', (
    tester,
  ) async {
    UserModel? owner;
    UserModel? guest;
    String? groupId;
    final groups = GroupDebtController();
    final fs = FirebaseFirestore.instance;
    try {
      guest = await selectAccount(
        'smartspend-qa-guest-$suffix@example.com',
        create: true,
      );
      await fs.waitForPendingWrites().timeout(deadline);
      expect(
        await fs
            .collection('users')
            .doc(guest.uid)
            .get(server)
            .then((s) => s.exists),
        isTrue,
      );
      owner = await selectAccount(
        'smartspend-qa-owner-$suffix@example.com',
        create: true,
      );
      groupId = await groups.createGroup('Nhóm QA $suffix', []);
      await fs.waitForPendingWrites().timeout(deadline);
      expect(await groups.addMemberByEmail(groupId, guest.email), isNotEmpty);
      await fs.waitForPendingWrites().timeout(deadline);

      await selectAccount(guest.email);
      final result = await groups.syncGroups();
      expect(result.error, isNull);
      expect(
        (await groups.fetchGroups()).any((group) => group.id == groupId),
        isTrue,
      );
    } finally {
      try {
        await cleanup(owner, groupId: groupId);
      } finally {
        await cleanup(guest);
      }
    }
  }, skip: !live);
}
