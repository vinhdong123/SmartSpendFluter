import 'dart:io';

import 'package:excel/excel.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite/sqflite.dart' as sqflite;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:smart_spend/controllers/budget_controller.dart';
import 'package:smart_spend/controllers/group_debt_controller.dart';
import 'package:smart_spend/controllers/notification_controller.dart';
import 'package:smart_spend/controllers/report_controller.dart';
import 'package:smart_spend/controllers/settings_controller.dart';
import 'package:smart_spend/controllers/transaction_controller.dart';
import 'package:smart_spend/controllers/wallet_goal_controller.dart';
import 'package:smart_spend/core/constants/categories.dart';
import 'package:smart_spend/core/theme/app_theme.dart';
import 'package:smart_spend/core/utils/app_settings.dart';
import 'package:smart_spend/core/utils/formatters.dart';
import 'package:smart_spend/models/recurring_model.dart';
import 'package:smart_spend/models/report_models.dart';
import 'package:smart_spend/models/tx_filter.dart';
import 'package:smart_spend/models/user_model.dart';
import 'package:smart_spend/repositories/auth_repository.dart';
import 'package:smart_spend/services/export_service.dart';
import 'package:smart_spend/services/extra_queries.dart';
import 'package:smart_spend/services/social_queries.dart';
import 'package:smart_spend/services/sqlite_database_service.dart';
import 'package:smart_spend/views/auth/login_screen.dart';
import 'package:smart_spend/views/group_debt/add_group_expense_screen.dart';
import 'package:smart_spend/views/budget/budget_form_screen.dart';
import 'package:smart_spend/views/goals/savings_goals_screen.dart';
import 'package:smart_spend/views/settings/categories_screen.dart';
import 'package:smart_spend/views/settings/preferences_screen.dart';
import 'package:smart_spend/views/transaction/add_transaction_screen.dart';
import 'package:smart_spend/views/wallet/wallets_screen.dart';

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  final sqlite = SQLiteDatabaseService.instance;
  final transactions = TransactionController();
  final wallets = WalletController();
  const cash = 'Tiền mặt';
  const food = 'Ăn uống';
  const pathProvider = MethodChannel('plugins.flutter.io/path_provider');
  const password = '12345678';
  final firstDay = DateTime(2024, 2, 1);
  late Directory temp;
  var fixtureNumber = 0;

  setUpAll(() async {
    sqfliteFfiInit();
    sqflite.databaseFactory = createDatabaseFactoryFfi(noIsolate: true);
    temp = await Directory.systemTemp.createTemp('smart_spend_test_');
    await sqflite.databaseFactory.setDatabasesPath(temp.path);
    binding.defaultBinaryMessenger.setMockMethodCallHandler(
      pathProvider,
      (call) async => switch (call.method) {
        'getApplicationDocumentsDirectory' ||
        'getTemporaryDirectory' => temp.path,
        _ => throw MissingPluginException(call.method),
      },
    );
  });

  tearDownAll(() async {
    binding.defaultBinaryMessenger.setMockMethodCallHandler(pathProvider, null);
    await (await sqlite.database).close();
    await temp.delete(recursive: true);
  });

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    final uid = 'test_user_${++fixtureNumber}';
    sqlite.setCurrentUser(
      UserModel(
        uid: uid,
        fullName: 'Người dùng kiểm thử',
        email: '$uid@example.com',
        createdAt: firstDay,
      ),
    );
    await sqlite.readyDatabase;
    await Categories.load(uid);
    await AppSettings.load();
  });

  Future<int> cashBalance() async =>
      (await wallets.fetchWallets()).singleWhere((w) => w.name == cash).balance;

  Future<String> addExpense(
    int amount,
    DateTime date, {
    String wallet = cash,
    String? note,
    String? receiptPath,
  }) => transactions.addTransaction(
    title: '',
    amount: amount.toDouble(),
    isExpense: true,
    category: food,
    wallet: wallet,
    date: date,
    note: note,
    receiptPath: receiptPath,
  );

  test('Thêm tên offline và chia đều khoản chi có hai người ứng', () async {
    final groups = GroupDebtController();
    final id = await groups.createGroup('Đi chơi', ['Bình']);
    await groups.addMember(id, '  Chi  ');
    final group = (await groups.fetchGroup(id))!;
    final me = group.me!.id;
    final binh = group.members.singleWhere((member) => member.name == 'Bình').id;
    final chi = group.members.singleWhere((member) => member.name == 'Chi').id;
    final otherId = await groups.createGroup('Nhóm khác', ['Dũng']);
    final outsider = (await groups.fetchGroup(otherId))!.members.last.id;

    Future<void> addExpense(Map<String, int> contributions) => groups.addGroupExpense(
      groupId: id,
      description: 'Ăn trưa',
      amount: 301,
      paidBy: me,
      participants: [me, binh, chi],
      date: firstDay,
      contributions: contributions,
    );

    await expectLater(addExpense({me: 200, binh: 100}), throwsArgumentError);
    await expectLater(addExpense({me: 200, outsider: 101}), throwsArgumentError);
    expect((await groups.fetchGroup(id))!.expenses, isEmpty);
    await addExpense({me: 180, binh: 121});
    final saved = (await groups.fetchGroup(id))!;
    expect(saved.totalExpense, 301);
    expect(saved.expenses.single.paidAmounts, {me: 180, binh: 121});
    expect(saved.balances, {me: 79, binh: 21, chi: -100});
    expect(saved.suggestions.map((payment) => payment.amount), [79, 21]);
    for (final payment in saved.suggestions) {
      await groups.settle(id, payment);
    }
    expect((await groups.fetchGroup(id))!.suggestions, isEmpty);
  });

  test('Trả góp giữ ngày gốc cuối tháng và nhắc số tiền kỳ còn lại', () async {
    final debts = GroupDebtController();
    final notifications = NotificationController();
    await sqlite.addDebt(
      counterparty: 'HD Bank',
      isBorrowed: true,
      amount: 250,
      openedOn: DateTime(2024, 1, 1),
      dueOn: DateTime(2024, 1, 31),
      installmentAmount: 100,
    );
    final first = (await debts.fetchDebts()).single;
    expect(first.scheduledPayment, 100);
    await expectLater(debts.payDebt(first, 99, cash), throwsArgumentError);
    await debts.payDebt(first, 100, cash, first.dueOn);
    await expectLater(debts.payDebt(first, 100, cash), throwsStateError);
    final second = (await debts.fetchDebts()).single;
    expect(second.dueOn, DateTime(2024, 2, 29));
    expect(second.remaining, 150);
    await debts.payDebt(second, 100, cash, second.dueOn);

    final last = (await debts.fetchDebts()).single;
    expect(last.dueOn, DateTime(2024, 3, 31));
    expect(last.scheduledPayment, 50);
    final reminder = (await notifications.load()).singleWhere(
      (item) => item.debt?.id == last.id,
    );
    expect(reminder.subtitle, 'Kỳ này ${formatVND(50)} · Hạn 31/03');
    await debts.payDebt(last, 50, cash, last.dueOn);
    expect((await debts.fetchDebts()).single.isSettled, isTrue);
    expect((await notifications.load()).any((item) => item.debt != null), isFalse);
    expect((await debts.fetchPayments(last.id)).map((p) => p.amount), [50, 100, 100]);

    final lastExpense = (await sqlite.getAllTransactions()).singleWhere(
      (tx) => tx.amount == 50,
    );
    await sqlite.deleteTransaction(lastExpense.id);
    final restored = (await debts.fetchDebts()).single;
    expect(restored.dueOn, DateTime(2024, 3, 31));
    expect(restored.scheduledPayment, 50);
  });

  test('Khoản nợ trả một lần yêu cầu thanh toán toàn bộ', () async {
    final debts = GroupDebtController();
    await debts.addDebt(
      counterparty: 'An',
      isBorrowed: true,
      amount: 250,
      installmentAmount: 0,
    );
    final debt = (await debts.fetchDebts()).single;
    expect(debt.dueOn, isNull);
    await expectLater(debts.payDebt(debt, 100, cash), throwsArgumentError);
    await debts.payDebt(debt, 250, cash);
    expect((await debts.fetchDebts()).single.isSettled, isTrue);
    expect((await debts.fetchPayments(debt.id)).single.amount, 250);
  });

  test('QA-01 yêu cầu đặt lại mật khẩu cho địa chỉ chưa đăng ký', () async {
    const email = 'missing-qa@example.com';
    final auth = AuthRepository.instance;
    await expectLater(
      auth.requestPasswordReset(email),
      throwsA(isA<AuthException>()),
    );
    expect(await auth.resetLinkRemaining(email), isNull);
  });

  test('QA-02 đường dẫn ảnh hóa đơn bị mất được xử lý an toàn', () async {
    final source = await File('${temp.path}/qa_missing.png')
        .writeAsBytes([1, 2, 3]);
    final id = await addExpense(10, firstDay, receiptPath: source.path);
    final saved = (await transactions.receiptOf(id))!;
    await File(saved).delete();
    expect(await transactions.receiptOf(id), isNull);
    expect((await transactions.fetchTransactions()).single.id, id);
    expect(await source.exists(), isTrue);
  });

  test('QA-03 thay ảnh hóa đơn và giữ liên kết mới', () async {
    final first = await File('${temp.path}/qa_first.jpg').writeAsBytes([1, 2]);
    final second = await File('${temp.path}/qa_second.png')
        .writeAsBytes([3, 4]);
    final id = await addExpense(10, firstDay, receiptPath: first.path);
    final oldPath = await transactions.receiptOf(id);
    await sqlite.setReceipt(id, second.path);
    final newPath = (await transactions.receiptOf(id))!;
    expect(newPath, isNot(oldPath));
    expect(await File(newPath).readAsBytes(), [3, 4]);
    final db = await sqlite.readyDatabase;
    expect(
      await db.query(
        'attachments',
        where: 'transaction_id = ?',
        whereArgs: [id],
      ),
      hasLength(1),
    );
  });

  test('QA-04 xuất kỳ trống vẫn tạo XLSX hợp lệ', () async {
    final file = await ExportService.instance.build(
      pdf: false,
      periodLabel: 'Kỳ trống QA',
      income: 0,
      expense: 0,
      categories: [],
      transactions: [],
      persist: false,
    );
    final book = Excel.decodeBytes(await file.readAsBytes());
    expect(book['Tổng quan'].rows[2][1]?.value, IntCellValue(0));
    expect(book['Tổng quan'].rows[3][1]?.value, IntCellValue(0));
    expect(book['Giao dịch'].rows, hasLength(1));
  });

  test('QA-05 thời gian một ngày chỉ tính giao dịch trong ngày', () async {
    await addExpense(100, firstDay, note: 'Trong ngày');
    await addExpense(
      200,
      firstDay.add(const Duration(days: 1)),
      note: 'Ngày sau',
    );
    final report = await ReportController().load(
      ReportFilter(
        range: ReportRange.custom,
        customFrom: firstDay,
        customTo: firstDay,
      ),
    );
    expect(report.expense, 100);
    expect(report.transactions.single.title, 'Trong ngày');
  });

  test('QA-06 đổi tên danh mục cập nhật giao dịch đã gắn', () async {
    final categories = CategoryController();
    await categories.add('Xe buýt cũ', false, 'car');
    final original = Categories.expense.singleWhere(
      (c) => c.label == 'Xe buýt cũ',
    );
    final id = await transactions.addTransaction(
      title: 'Vé xe',
      amount: 12000,
      isExpense: true,
      category: original.label,
      wallet: cash,
      date: firstDay,
    );
    await categories.update(original, 'Xe buýt mới', 'car');
    final saved = (await transactions.fetchTransactions()).single;
    expect(saved.id, id);
    expect(saved.category, 'Xe buýt mới');
    expect(saved.amount, 12000);
  });

  test('QA-07 chuyển khoản chi sang ví khác cập nhật cả hai số dư', () async {
    await wallets.addWallet('Ví học', 'cash', 1000);
    final id = await addExpense(100, firstDay);
    await transactions.updateTransaction(
      id: id,
      title: 'Chi thử',
      amount: 100,
      isExpense: true,
      category: food,
      wallet: 'Ví học',
      date: firstDay,
    );
    final balances = {
      for (final w in await wallets.fetchWallets()) w.name: w.balance,
    };
    expect(balances[cash], 0);
    expect(balances['Ví học'], 900);
    expect((await transactions.fetchTransactions()).single.id, id);
  });

  test('QA-08 bỏ qua cảnh báo danh mục và mở lại danh sách', () async {
    final budget = BudgetController();
    await budget.saveCategoryLimit(food, 100, alertPct: 80);
    await addExpense(80, DateTime.now());
    final notifications = NotificationController();
    final item = (await budget.fetchOverview(1)).items.single;
    expect(
      (await notifications.load()).any(
        (n) => n.budget?.categoryCode == item.categoryCode,
      ),
      isTrue,
    );
    await notifications.dismissBudget(item);
    expect(
      (await NotificationController().load()).any(
        (n) => n.budget?.categoryCode == item.categoryCode,
      ),
      isFalse,
    );
    expect((await budget.fetchOverview(1)).items.single.spent, 80);
  });

  test('QA-09 xóa nhắc hóa đơn chưa thanh toán giữ nguyên lịch sử', () async {
    final bills = BillController();
    await bills.save(
      title: 'Internet QA',
      amount: 150000,
      dueOn: firstDay,
      repeatMonthly: false,
    );
    await bills.delete((await bills.fetch()).single.id);
    expect(await bills.fetch(), isEmpty);
    expect(await transactions.fetchTransactions(), isEmpty);
    expect(await cashBalance(), 0);
  });

  test('QA-10 lịch định kỳ tương lai chưa sinh giao dịch', () async {
    final recurring = RecurringController();
    final now = DateTime.now();
    final future = DateTime(now.year, now.month, now.day + 2);
    await recurring.save(
      isExpense: true,
      category: food,
      wallet: cash,
      amount: 30000,
      frequency: 'daily',
      startOn: future,
    );
    expect((await recurring.fetch()).single.nextOn, future);
    expect(await sqlite.processRecurring(), 0);
    expect(await transactions.fetchTransactions(), isEmpty);
  });

  test('QA-11 từ chối chia theo số tiền vượt tổng đúng 1 đồng', () async {
    final groups = GroupDebtController();
    final id = await groups.createGroup('Chia tiền QA', ['Bạn QA']);
    final group = (await groups.fetchGroup(id))!;
    final payee = group.members.singleWhere((m) => !m.isMe);
    final payer = group.me!.id;
    await expectLater(
      groups.addGroupExpense(
        groupId: id,
        description: 'Thử chia dư',
        amount: 100,
        paidBy: payer,
        participants: [payer, payee.id],
        date: firstDay,
        shares: {payer: 50, payee.id: 51},
      ),
      throwsArgumentError,
    );
    expect((await groups.fetchGroup(id))!.expenses, isEmpty);
  });

  test('Đăng ký cục bộ, từ chối email trùng và đăng nhập lại', () async {
    final auth = AuthRepository.instance;
    const email = 'local@example.com';
    final user = await auth.register(
      fullName: ' An ',
      email: ' LOCAL@example.com ',
      password: password,
    );
    expect(user.fullName, 'An');
    expect(user.email, email);
    final database = await sqlite.database;
    final row = (await database.query('users', where: 'id = ?', whereArgs: [user.uid])).single;
    expect(row['password_hash'], startsWith(r'pbkdf2-sha256-v1$'));
    expect(row['password_hash'], isNot(password));
    expect((await auth.getSavedSession())?.uid, user.uid);
    await expectLater(
      auth.register(fullName: 'Bình', email: email, password: password),
      throwsA(isA<AuthException>()),
    );

    await auth.logout();
    expect(await auth.getSavedSession(), isNull);
    await expectLater(
      auth.login(email: email, password: '87654321'),
      throwsA(isA<AuthException>()),
    );
    expect(await auth.getSavedSession(), isNull);
    expect((await auth.login(email: email, password: password)).uid, user.uid);
  });

  test('Thêm, sửa và xóa khoản chi 1 đồng cập nhật số dư ví', () async {
    await wallets.addWallet('Ví kiểm thử', 'cash', 100);
    expect(await wallets.nameExists(' ví KIỂM THỬ '), isTrue);
    Future<int> balance() async => (await wallets.fetchWallets())
        .singleWhere((w) => w.name == 'Ví kiểm thử')
        .balance;

    final id = await addExpense(1, firstDay, wallet: 'Ví kiểm thử');
    expect(await balance(), 99);
    expect((await transactions.fetchTransactions()).single.title, food);
    await transactions.updateTransaction(
      id: id,
      title: 'Ăn sáng',
      amount: 2,
      isExpense: true,
      category: food,
      wallet: 'Ví kiểm thử',
      date: firstDay,
    );
    expect(await balance(), 98);
    expect((await transactions.fetchTransactions()).single.title, 'Ăn sáng');
    await transactions.deleteTransaction(id);
    expect(await balance(), 100);
    expect(await transactions.fetchTransactions(), isEmpty);
  });

  test(
    'Ngân sách dưới ngưỡng, chạm ngưỡng, đúng hạn mức và vượt hạn mức',
    () async {
      final budget = BudgetController();
      final today = DateTime.now();
      await budget.saveTotalLimit(100);
      await budget.saveCategoryLimit(food, 100, alertPct: 80);
      for (final (amount, total, warning, over) in [
        (79, 79, false, false),
        (1, 80, true, false),
        (1, 81, true, false),
        (19, 100, true, false),
        (1, 101, true, true),
      ]) {
        await addExpense(amount, today);
        final overview = await budget.fetchOverview(1);
        final item = overview.items.single;
        expect(overview.totalSpent, total);
        expect(overview.remaining, 100 - total);
        expect(item.isWarning, warning, reason: 'Đã chi $total đồng');
        expect(item.isOver, over, reason: 'Đã chi $total đồng');
        final alert = await budget.alertAfterExpense(food, today);
        if (warning) {
          expect(alert, contains(over ? 'vượt ngân sách' : 'đã dùng $total%'));
        } else {
          expect(alert, isNull);
        }
      }
    },
  );

  test(
    'Chia đều có phần dư, từ chối tổng sai và ghi nhận thanh toán nhóm',
    () async {
      final groups = GroupDebtController();
      final id = await groups.createGroup('Chuyến đi', ['An', 'Bình']);
      final group = (await groups.fetchGroup(id))!;
      final payer = group.me!.id;
      final others = group.members
          .where((member) => !member.isMe)
          .map((member) => member.id)
          .toList();
      Future<void> split(List<String> members, {Map<String, int>? shares}) =>
          groups.addGroupExpense(
            groupId: id,
            description: 'Ăn trưa',
            amount: 100,
            paidBy: payer,
            participants: members,
            date: firstDay,
            shares: shares,
          );

      await expectLater(split([]), throwsArgumentError);
      await expectLater(
        split([payer], shares: {payer: 99}),
        throwsArgumentError,
      );
      await expectLater(
        split([payer], shares: {payer: 101}),
        throwsArgumentError,
      );
      expect((await groups.fetchGroup(id))!.expenses, isEmpty);
      await split([payer, ...others]);
      final balance = (await groups.fetchGroup(id))!;
      expect(balance.totalExpense, 100);
      expect(balance.balances, {payer: 66, for (final id in others) id: -33});
      for (final suggestion in balance.suggestions) {
        await groups.settle(id, suggestion);
      }
      expect((await groups.fetchGroup(id))!.suggestions, isEmpty);
      await split([], shares: {payer: 60, others.first: 40});
      expect((await groups.fetchGroup(id))!.balances[others.first], -40);
    },
  );

  test(
    'Trả nợ từ chối 0 và vượt 1 đồng, trả hết cập nhật lịch sử và số dư',
    () async {
      final debts = GroupDebtController();
      await debts.addDebt(
        counterparty: 'An',
        isBorrowed: true,
        amount: 100,
        walletName: cash,
      );
      final debt = (await debts.fetchDebts()).single;
      expect(await cashBalance(), 100);
      await expectLater(debts.payDebt(debt, 0, cash), throwsArgumentError);
      await expectLater(debts.payDebt(debt, 101, cash), throwsArgumentError);
      expect(await debts.fetchPayments(debt.id), isEmpty);
      expect(await cashBalance(), 100);

      await debts.payDebt(debt, 100, cash);
      expect((await debts.fetchDebts()).single.isSettled, isTrue);
      expect((await debts.fetchPayments(debt.id)).single.amount, 100);
      expect(await cashBalance(), 0);
    },
  );

  test(
    'Lịch sử và báo cáo gồm cả hai ngày biên và lọc theo ví, loại',
    () async {
      final lastDay = DateTime(2024, 2, 29, 23, 59);
      final firstId = await addExpense(10, firstDay, note: 'Cà phê');
      final lastId = await addExpense(20, lastDay, note: 'Cà phê tối');
      await addExpense(900, DateTime(2024, 1, 31));
      await addExpense(900, DateTime(2024, 3, 1));
      await addExpense(900, firstDay, wallet: 'Ngân hàng', note: 'Cà phê');
      await transactions.addTransaction(
        title: 'Lương',
        amount: 100,
        isExpense: false,
        category: 'Lương',
        wallet: cash,
        date: firstDay,
      );

      final all = await transactions.fetchTransactions();
      final history = transactions.filterTransactions(
        all,
        TxFilter(
          query: ' CÀ PHÊ ',
          from: firstDay,
          to: lastDay,
          wallet: cash,
          category: food,
          type: 1,
        ),
      );
      expect(history.map((t) => t.id), unorderedEquals([firstId, lastId]));
      expect(
        transactions.filterTransactions(
          all,
          const TxFilter(query: 'không tìm thấy'),
        ),
        isEmpty,
      );

      final report = await ReportController().load(
        ReportFilter(
          range: ReportRange.custom,
          customFrom: firstDay,
          customTo: lastDay,
          wallet: cash,
          type: 1,
        ),
      );
      expect(
        report.transactions.map((t) => t.id),
        unorderedEquals([firstId, lastId]),
      );
      expect(report.income, 100);
      expect(report.expense, 30);
      expect(report.categories.single.label, food);
      expect(report.categories.single.total, 30);

      Future<File> export({required bool pdf}) => ExportService.instance.build(
        pdf: pdf,
        periodLabel: 'Tháng 2',
        income: report.income,
        expense: report.expense,
        categories: report.categories,
        transactions: report.transactions,
        persist: false,
      );
      final workbook = Excel.decodeBytes(
        await (await export(pdf: false)).readAsBytes(),
      );
      expect(workbook['Tổng quan'].rows[3][1]?.value, IntCellValue(30));
      final details = workbook['Giao dịch'].rows.skip(1);
      expect(
        details.map((row) => row[4]?.value),
        unorderedEquals([IntCellValue(10), IntCellValue(20)]),
      );
      final pdf = await (await export(pdf: true)).readAsBytes();
      expect(String.fromCharCodes(pdf.take(5)), '%PDF-');
      const qaExport = String.fromEnvironment('SMARTSPEND_QA_REPORT_DIR');
      if (qaExport.isNotEmpty) {
        await File('$qaExport/smartspend_test_report.pdf').writeAsBytes(pdf);
      }
    },
  );

  test('Góp đúng mục tiêu tiết kiệm và rút một phần', () async {
    final goals = GoalController();
    await goals.addGoal('Quỹ khẩn cấp', 100, null);
    final goal = (await goals.fetchGoals()).single;
    expect(goal.saved, 0);
    await goals.contribute(goal.id, cash, 100, false);
    expect((await goals.fetchGoals()).single.isDone, isTrue);
    await goals.contribute(goal.id, cash, 1, true);
    final updated = (await goals.fetchGoals()).single;
    expect(updated.saved, 99);
    expect(updated.isDone, isFalse);
  });

  test('MT-08 nạp và rút cập nhật đúng hai ví, giữ nguyên báo cáo', () async {
    final goals = GoalController();
    final cashWallet = (await wallets.fetchWallets()).singleWhere(
      (w) => w.name == cash,
    );
    await wallets.setInitialBalance(cashWallet.id, 6600000);
    await goals.addGoal('Quỹ dự phòng', 1000000, null);
    final goal = (await goals.fetchGoals()).single;
    await goals.contribute(goal.id, cash, 200000, false);
    expect(await cashBalance(), 6400000);
    expect((await goals.fetchGoals()).single.saved, 200000);
    await wallets.updateWallet(cashWallet.id, cash, cashWallet.type, 6400000);
    expect(await cashBalance(), 6400000);
    await goals.contribute(goal.id, 'Ngân hàng', 50000, true);
    expect(
      (await wallets.fetchWallets())
          .singleWhere((w) => w.name == 'Ngân hàng')
          .balance,
      50000,
    );
    expect(await cashBalance(), 6400000);
    expect((await goals.fetchGoals()).single.saved, 150000);
    expect(await transactions.fetchTransactions(), isEmpty);
    await expectLater(
      goals.contribute(goal.id, cash, 150001, true),
      throwsStateError,
    );
    expect((await goals.fetchGoals()).single.saved, 150000);
    await expectLater(goals.archive(goal.id), throwsStateError);
    await goals.contribute(goal.id, cash, 150000, true);
    await goals.archive(goal.id);
    expect(await goals.fetchGoals(), isEmpty);
    expect(await cashBalance(), 6550000);
    expect(
      (await wallets.fetchWallets())
          .singleWhere((w) => w.name == 'Ngân hàng')
          .balance,
      50000,
    );
  });

  test('KĐ-05 hai tài khoản giữ lịch sử và ví độc lập', () async {
    final auth = AuthRepository.instance;
    final a = await auth.register(
      fullName: 'An',
      email: 'a@example.com',
      password: password,
    );
    sqlite.setCurrentUser(a);
    final id = await addExpense(50, firstDay);
    await auth.logout();
    final b = await auth.register(
      fullName: 'Bình',
      email: 'b@example.com',
      password: password,
    );
    sqlite.setCurrentUser(b);
    expect(await transactions.fetchTransactions(), isEmpty);
    expect(await cashBalance(), 0);
    await auth.logout();
    sqlite.setCurrentUser(await auth.login(email: a.email, password: password));
    expect((await transactions.fetchTransactions()).single.id, id);
    expect(await cashBalance(), -50);
  });

  test(
    'MK-05 MK-06 MK-09 mật khẩu cũ, đổi mật khẩu, yêu cầu hết hạn',
    () async {
      final auth = AuthRepository.instance;
      const email = 'matkhau@example.com';
      const newPassword = 'Smart111';
      await auth.register(fullName: 'An', email: email, password: password);
      await expectLater(
        auth.changePassword(
          email: email,
          currentPassword: 'wrong123',
          newPassword: newPassword,
        ),
        throwsA(
          isA<AuthException>().having(
            (e) => e.message,
            'message',
            contains('không đúng'),
          ),
        ),
      );
      expect(
        await auth.login(email: email, password: password),
        isA<UserModel>(),
      );
      await auth.changePassword(
        email: email,
        currentPassword: password,
        newPassword: newPassword,
      );
      await auth.logout();
      await expectLater(
        auth.login(email: email, password: password),
        throwsA(isA<AuthException>()),
      );
      expect(
        await auth.login(email: email, password: newPassword),
        isA<UserModel>(),
      );
      expect((await auth.requestPasswordReset(email)).canResetHere, isTrue);
      final prefs = await SharedPreferences.getInstance();
      await prefs.setInt(
        'reset_expiry_$email',
        DateTime(2000).millisecondsSinceEpoch,
      );
      await expectLater(
        auth.resetPasswordLocal(email: email, newPassword: password),
        throwsA(
          isA<AuthException>().having(
            (e) => e.message,
            'message',
            contains('hết hạn'),
          ),
        ),
      );
      expect(
        await auth.login(email: email, password: newPassword),
        isA<UserModel>(),
      );
      expect((await auth.requestPasswordReset(email)).canResetHere, isTrue);
      await auth.resetPasswordLocal(email: email, newPassword: password);
      await expectLater(
        auth.login(email: email, password: newPassword),
        throwsA(isA<AuthException>()),
      );
      expect(await auth.login(email: email, password: password), isA<UserModel>());
      final database = await sqlite.database;
      final row = (await database.query('users', where: 'email = ?', whereArgs: [email])).single;
      expect(row['password_hash'], startsWith(r'pbkdf2-sha256-v1$'));
      expect(row['password_hash'], isNot(password));
    },
  );

  test('VI-06 VI-10 đổi tên rồi xóa ví, giữ giao dịch gốc', () async {
    await wallets.addWallet('Ví chi riêng', 'cash', 2000000);
    final txId = await addExpense(100, firstDay, wallet: 'Ví chi riêng');
    final wallet = (await wallets.fetchWallets()).singleWhere(
      (w) => w.name == 'Ví chi riêng',
    );
    await wallets.updateWallet(
      wallet.id,
      'Ví đi học',
      wallet.type,
      wallet.balance,
    );
    final renamed = (await transactions.fetchTransactions()).single;
    expect(renamed.id, txId);
    expect(renamed.wallet, 'Ví đi học');
    await wallets.deleteWallet(wallet.id);
    expect(
      (await wallets.fetchWallets()).map((w) => w.id),
      isNot(contains(wallet.id)),
    );
    expect((await transactions.fetchTransactions()).single.id, txId);
    expect((await transactions.fetchTransactions()).single.wallet, 'Ví đi học');
  });

  test('DM-08 xóa danh mục đã dùng, đưa giao dịch về Khác', () async {
    final categories = CategoryController();
    await categories.add('Công cụ học tập', false, 'bag');
    final category = Categories.expense.singleWhere(
      (c) => c.label == 'Công cụ học tập',
    );
    final tx = await transactions.addTransaction(
      title: 'Mua thước',
      amount: 25000,
      isExpense: true,
      category: category.label,
      wallet: cash,
      date: firstDay,
    );
    await categories.delete(category);
    expect(
      Categories.expense.map((c) => c.code),
      isNot(contains(category.code)),
    );
    final saved = (await transactions.fetchTransactions()).single;
    expect(saved.id, tx);
    expect(saved.category, 'Khác');
    expect(saved.amount, 25000);
  });

  test(
    'NS-10 TB-07 ngoài kỳ không tăng ngân sách, tải lại không lặp cảnh báo',
    () async {
      final now = DateTime.now();
      final prior = DateTime(now.year, now.month, 0);
      final budget = BudgetController();
      await budget.saveCategoryLimit(food, 500000);
      await addExpense(500000, prior);
      expect((await budget.fetchOverview(1)).items.single.spent, 0);
      await addExpense(400000, now);
      final alerts = NotificationController();
      for (var i = 0; i < 3; i++) {
        expect(
          (await alerts.load()).where((n) => n.title == 'Ăn uống đã dùng 80%'),
          hasLength(1),
        );
      }
      expect((await budget.fetchOverview(1)).items.single.spent, 400000);
    },
  );

  test('CT-09 người trả là Bình được nhận đúng phần chi hộ', () async {
    final groups = GroupDebtController();
    final id = await groups.createGroup('Chuyến đi', ['Bình']);
    final group = (await groups.fetchGroup(id))!;
    final binh = group.members.singleWhere((member) => !member.isMe);
    await groups.addGroupExpense(
      groupId: id,
      description: 'Chi phí đi lại',
      amount: 300000,
      paidBy: binh.id,
      participants: group.members.map((m) => m.id).toList(),
      date: firstDay,
    );
    final settled = (await groups.fetchGroup(id))!;
    expect(settled.balances, {binh.id: 150000, group.me!.id: -150000});
    expect(settled.suggestions.single.toId, binh.id);
  });

  test(
    'CN-10 khoản nợ hôm qua quá hạn, hôm nay và ngày mai sắp đến hạn',
    () async {
      final now = DateTime.now();
      final groups = GroupDebtController();
      for (final (name, days) in [('An', -1), ('Bình', 0), ('Lan', 1)]) {
        await sqlite.addDebt(
          counterparty: name,
          isBorrowed: true,
          amount: 10,
          openedOn: DateTime(now.year, now.month, now.day - 2),
          dueOn: DateTime(now.year, now.month, now.day + days),
        );
      }
      final debts = {
        for (final d in await groups.fetchDebts()) d.counterparty: d,
      };
      expect(debts['An']!.isOverdue, isTrue);
      for (final name in ['Bình', 'Lan']) {
        expect(debts[name]!.isDueSoon, isTrue);
        expect(debts[name]!.isOverdue, isFalse);
      }
      expect(
        (await NotificationController().load()).map((n) => n.title),
        containsAll([
          'Khoản nợ An đã quá hạn',
          'Sắp đến hạn trả Bình',
          'Sắp đến hạn trả Lan',
        ]),
      );
    },
  );

  test(
    'HD-03 hóa đơn chưa có số tiền được đánh dấu đã trả, ví giữ nguyên',
    () async {
      final bills = BillController();
      await bills.save(
        title: 'Tiền mạng',
        amount: 0,
        dueOn: firstDay,
        repeatMonthly: false,
      );
      final bill = (await bills.fetch()).single;
      expect(bill.amount, 0);
      await bills.pay(bill, cash);
      expect(await bills.fetch(), isEmpty);
      expect(await transactions.fetchTransactions(), isEmpty);
      expect(await cashBalance(), 0);
    },
  );

  test(
    'DK-09 xóa lịch, giữ giao dịch đã sinh và ngừng giao dịch mới',
    () async {
      final recurring = RecurringController();
      final now = DateTime.now();
      await recurring.save(
        isExpense: true,
        category: food,
        wallet: cash,
        amount: 30000,
        frequency: 'daily',
        startOn: DateTime(now.year, now.month, now.day),
      );
      final rule = (await recurring.fetch()).single;
      final tx = (await transactions.fetchTransactions()).single;
      final db = await sqlite.readyDatabase;
      await db.update(
        'recurring_transactions',
        {'next_on': dbDate(now)},
        where: 'id = ?',
        whereArgs: [rule.id],
      );
      await recurring.delete(rule.id);
      expect(await recurring.fetch(), isEmpty);
      expect(await sqlite.processRecurring(), 0);
      expect((await transactions.fetchTransactions()).single.id, tx.id);
    },
  );

  test('BC-02 BC-08 kỳ trống và so sánh khi kỳ trước bằng 0', () async {
    final report = ReportController();
    final empty = await report.load(const ReportFilter());
    expect([empty.income, empty.expense], [0, 0]);
    expect(empty.transactions, isEmpty);
    expect(empty.categories, isEmpty);
    await addExpense(150000, DateTime.now());
    final comparison = await report.compare(0);
    expect(comparison.previous, 0);
    expect(comparison.difference, 150000);
    expect(comparison.percent, isNull);
    expect(comparison.deltas.single.percent, isNull);
  });

  test('Thanh toán hóa đơn một lần và dời lịch lặp qua cuối tháng', () async {
    final bills = BillController();
    await bills.save(
      title: 'Điện',
      amount: 40,
      dueOn: firstDay,
      repeatMonthly: false,
    );
    await bills.pay((await bills.fetch()).single, cash);
    expect(await bills.fetch(), isEmpty);
    expect(await cashBalance(), -40);

    await bills.save(
      title: 'Mạng',
      amount: 60,
      dueOn: DateTime(2024, 1, 31),
      repeatMonthly: true,
    );
    await bills.pay((await bills.fetch()).single, cash);
    expect((await bills.fetch()).single.dueOn, DateTime(2024, 2, 29));
    expect(await cashBalance(), -100);
    expect(
      (await transactions.fetchTransactions()).map((t) => t.amount),
      unorderedEquals([40, 60]),
    );
  });

  test('Định kỳ tạo các kỳ đến hạn một lần và bỏ qua lịch đã tắt', () async {
    final now = DateTime.now();
    final yesterday = DateTime(now.year, now.month, now.day - 1);
    final tomorrow = DateTime(now.year, now.month, now.day + 1);
    await sqlite.saveRecurring(
      isExpense: true,
      category: food,
      walletName: cash,
      amount: 10,
      frequency: 'daily',
      startOn: yesterday,
    );
    expect(await sqlite.processRecurring(), 2);
    expect(await sqlite.processRecurring(), 0);
    expect((await sqlite.getRecurring()).single.nextOn, tomorrow);
    await sqlite.saveRecurring(
      isExpense: true,
      category: food,
      walletName: cash,
      amount: 100,
      frequency: 'daily',
      startOn: yesterday,
      note: 'Tạm dừng',
    );
    final paused = (await sqlite.getRecurring()).singleWhere(
      (rule) => rule.note == 'Tạm dừng',
    );
    await sqlite.setRecurringActive(paused.id, false);
    expect(await sqlite.processRecurring(), 0);
    expect(await cashBalance(), -20);
  });

  test('Định kỳ ngày 31 trở về ngày 31 sau tháng Hai', () {
    final anchor = DateTime(2024, 1, 31);
    final february = RecurringModel.advance(anchor, 'monthly', anchor);
    expect(february, DateTime(2024, 2, 29));
    expect(
      RecurringModel.advance(february, 'monthly', anchor),
      DateTime(2024, 3, 31),
    );
  });

  test('Đính kèm hóa đơn sao chép dữ liệu ảnh và xóa cùng giao dịch', () async {
    final source = await File('${temp.path}/receipt.png')
        .writeAsBytes([1, 2, 3]);
    final id = await addExpense(10, firstDay, receiptPath: source.path);
    final attachment = File((await transactions.receiptOf(id))!);
    expect(attachment.path, isNot(source.path));
    expect(await attachment.readAsBytes(), await source.readAsBytes());
    await transactions.deleteTransaction(id);
    expect(await transactions.receiptOf(id), isNull);
    expect(await attachment.exists(), isFalse);
    expect(await source.exists(), isTrue);
  });

  Future<void> openForm(WidgetTester tester, Widget form) async {
    await tester.binding.setSurfaceSize(const Size(480, 1000));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.runAsync(() async {
      await tester.pumpWidget(
        MaterialApp(
          key: UniqueKey(),
          theme: AppTheme.lightTheme,
          home: const Scaffold(),
          initialRoute: '/form',
          routes: {'/form': (_) => form},
        ),
      );
      await wallets.fetchWallets();
    });
    await tester.pumpAndSettle();
  }

  Future<void> saveForm(WidgetTester tester, Finder form, Finder save) async {
    final route = ModalRoute.of(tester.element(form))!;
    await tester.runAsync(() async {
      await tester.tap(save);
      expect(await route.popped.timeout(const Duration(seconds: 5)), isTrue);
    });
    await tester.pumpAndSettle();
  }

  Future<void> press(WidgetTester tester, String label) async {
    final target = find.text(label);
    await tester.ensureVisible(target);
    await tester.tap(target);
    await tester.pumpAndSettle();
  }

  testWidgets('VI-02 VI-03 tạo ví có số dư đầu, chặn tên trống', (
    tester,
  ) async {
    await openForm(tester, const WalletFormScreen());
    final original = (await tester.runAsync(wallets.fetchWallets))!.length;
    await press(tester, 'Lưu ví');
    expect(find.text('Nhập tên ví'), findsOneWidget);
    expect((await tester.runAsync(wallets.fetchWallets))!.length, original);
    await tester.enterText(find.byType(TextField).first, 'Đi học');
    await tester.enterText(find.byType(TextField).last, '2000000');
    await saveForm(tester, find.byType(WalletFormScreen), find.text('Lưu ví'));
    final created = (await tester.runAsync(wallets.fetchWallets))!
        .singleWhere((w) => w.name == 'Đi học');
    expect(created.type, 'cash');
    expect(created.balance, 2000000);
  });

  testWidgets('DM-04 bỏ trống tên thì không lưu danh mục', (tester) async {
    final original = Categories.expense.length;
    await openForm(tester, const CategoryFormScreen(isIncome: false));
    await press(tester, 'Lưu danh mục');
    expect(find.text('Nhập tên danh mục'), findsOneWidget);
    expect(Categories.expense.length, original);
  });

  testWidgets('NS-05 hạn mức trống hoặc 0 bị từ chối', (tester) async {
    await openForm(tester, const BudgetFormScreen());
    await press(tester, 'Chọn danh mục');
    await press(tester, food);
    for (final amount in ['', '0']) {
      await tester.enterText(find.byType(TextField).first, amount);
      await press(tester, 'Lưu ngân sách');
      expect(find.text('Nhập hạn mức lớn hơn 0'), findsOneWidget);
    }
    final overview = await tester.runAsync(
      () => BudgetController().fetchOverview(1),
    );
    expect(overview!.items, isEmpty);
  });

  testWidgets('MT-03 mục tiêu 0 đồng bị từ chối', (tester) async {
    await openForm(tester, const CreateGoalScreen());
    await tester.enterText(find.byType(TextField).first, 'Laptop');
    await tester.enterText(find.byType(TextField).last, '0');
    await press(tester, 'Lưu mục tiêu');
    expect(find.text('Nhập số tiền lớn hơn 0'), findsOneWidget);
    expect(await tester.runAsync(GoalController().fetchGoals), isEmpty);
  });

  testWidgets('MT-06 rút vượt 1 đồng bị chặn và giữ số đã góp', (tester) async {
    final goals = GoalController();
    final goal = (await tester.runAsync(() async {
      await goals.addGoal('Laptop', 1000, null);
      final goal = (await goals.fetchGoals()).single;
      await goals.contribute(goal.id, cash, 100, false);
      return (await goals.fetchGoals()).single;
    }))!;
    await openForm(tester, DepositGoalScreen(goal: goal));
    await press(tester, 'Rút ra');
    await tester.enterText(find.byType(TextField).first, '101');
    await press(tester, 'Rút tiền');
    expect(find.text('Chỉ có thể rút tối đa 100đ'), findsOneWidget);
    expect((await tester.runAsync(goals.fetchGoals))!.single.saved, 100);
  });

  testWidgets('CD-02 đổi VND sang USD và giữ số gốc', (tester) async {
    await tester.runAsync(() => addExpense(25000, firstDay));
    await openForm(tester, const PreferencesScreen());
    await press(tester, 'USD – Đô la Mỹ');
    // Preferences trả giá trị bool sau khi lưu như các form khác.
    await saveForm(tester, find.byType(PreferencesScreen), find.text('Lưu'));
    final amount = (await tester.runAsync(transactions.fetchTransactions))!
        .single
        .amount;
    expect(amount, 25000);
    expect(formatVND(amount), '\$1.00');
    await openForm(tester, const PreferencesScreen());
    await press(tester, 'VND – Đồng Việt Nam');
    await saveForm(tester, find.byType(PreferencesScreen), find.text('Lưu'));
    expect(formatVND(amount), '25.000đ');
    expect(
      (await tester.runAsync(transactions.fetchTransactions))!.single.amount,
      25000,
    );
  });

  testWidgets('MTK-01 form vẫn thao tác được ở màn 360 dp với bàn phím', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.viewInsets = const FakeViewPadding(bottom: 240);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetViewInsets);
    for (final (screen, action) in [
      (const LoginScreen(), 'Đăng nhập'),
      (const AddTransactionScreen(), 'Lưu giao dịch'),
    ]) {
      await openForm(tester, screen);
      await tester.binding.setSurfaceSize(const Size(360, 640));
      await tester.pumpAndSettle();
      await tester.showKeyboard(find.byType(TextField).first);
      await tester.pumpAndSettle();
      final button = find.text(action);
      await tester.ensureVisible(button);
      expect(button.hitTestable(), findsOneWidget);
      expect(
        tester.takeException(),
        isNull,
        reason: '${screen.runtimeType} ở 360 dp',
      );
    }
  });

  testWidgets('GD-09 và biên tiền: chặn thiếu danh mục rồi lưu đúng 1 đồng', (
    tester,
  ) async {
    await openForm(tester, const AddTransactionScreen());
    final save = find.text('Lưu giao dịch');
    final amount = find.byType(TextField).first;
    await tester.tap(save);
    await tester.pumpAndSettle();
    expect(find.text('Nhập số tiền lớn hơn 0'), findsOneWidget);

    await tester.enterText(amount, '0');
    await tester.tap(save);
    await tester.pumpAndSettle();
    expect(find.text('Nhập số tiền lớn hơn 0'), findsOneWidget);
    expect(await tester.runAsync(transactions.fetchTransactions), isEmpty);

    await tester.enterText(amount, '1');
    await press(tester, 'Lưu giao dịch');
    expect(find.text('Vui lòng chọn danh mục'), findsOneWidget);
    expect(await tester.runAsync(transactions.fetchTransactions), isEmpty);
    await tester.ensureVisible(find.text('Chọn danh mục'));
    await tester.tap(find.text('Chọn danh mục'));
    await tester.pumpAndSettle();
    await tester.tap(find.text(food));
    await tester.pumpAndSettle();
    await saveForm(tester, find.byType(AddTransactionScreen), save);
    expect(find.byType(AddTransactionScreen), findsNothing);
    final saved = await tester.runAsync(transactions.fetchTransactions);
    expect(saved!.single.amount, 1);
    expect(await tester.runAsync(cashBalance), -1);
  });

  testWidgets('Form chia 100% lưu phần dư đúng một đồng', (tester) async {
    final groups = GroupDebtController();
    final group = (await tester.runAsync(() async {
      final id = await groups.createGroup('Chuyến đi', ['An']);
      return groups.fetchGroup(id);
    }))!;
    final payer = group.me!.id;
    final other = group.members.singleWhere((member) => !member.isMe).id;
    await openForm(tester, AddGroupExpenseScreen(group: group));
    final fields = find.byType(TextField);
    await tester.enterText(fields.at(0), '101');
    await tester.enterText(fields.at(1), 'Ăn trưa');
    await tester.tap(find.text('Theo %'));
    await tester.pumpAndSettle();
    await tester.enterText(fields.at(2), '50');
    await tester.enterText(fields.at(3), '50');
    await saveForm(
      tester,
      find.byType(AddGroupExpenseScreen),
      find.text('Lưu chi phí'),
    );

    expect(find.byType(AddGroupExpenseScreen), findsNothing);
    final updated = (await tester.runAsync(() => groups.fetchGroup(group.id)))!;
    expect(updated.totalExpense, 101);
    expect(updated.balances, {payer: 50, other: -50});
  });
}
