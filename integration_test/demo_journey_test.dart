import 'dart:io';

import 'package:excel/excel.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path_provider/path_provider.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:smart_spend/app.dart';
import 'package:smart_spend/controllers/wallet_goal_controller.dart';
import 'package:smart_spend/services/firebase_auth_service.dart';
import 'package:smart_spend/views/widgets/ui_kit.dart';
import 'package:sqflite/sqflite.dart';

import 'app_test.dart' as ui;

Future<void> waitFor(WidgetTester tester, Finder finder) async {
  final timeout = Stopwatch()..start();
  while (finder.evaluate().isEmpty &&
      timeout.elapsed < const Duration(seconds: 15)) {
    await tester.pump(const Duration(milliseconds: 100));
  }
  expect(finder, findsWidgets, reason: ui.messages(tester));
}

Future<void> press(WidgetTester tester, String label) async {
  final target = find.text(label).last;
  await waitFor(tester, target);
  await ui.tap(tester, target);
}

Future<void> tab(WidgetTester tester, String label) => ui.tap(
  tester,
  find.descendant(
    of: find.byType(BottomNavigationBar),
    matching: find.text(label),
  ),
);

Future<void> back(WidgetTester tester) =>
    ui.tap(tester, find.byIcon(Icons.chevron_left_rounded).first);

Future<void> settings(WidgetTester tester) async {
  await tab(tester, 'Trang chủ');
  final menu = find.byIcon(Icons.tune_rounded);
  await waitFor(tester, menu);
  await ui.tap(tester, menu);
}

Future<int> walletBalance() async => (await WalletController().fetchWallets())
    .singleWhere((wallet) => wallet.name == ui.cash)
    .balance;

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  final originalPaths = PathProviderPlatform.instance;
  late Directory temp;
  const share = MethodChannel('dev.fluttercommunity.plus/share');
  final files = <File>[];

  setUpAll(() async {
    temp = await (await getTemporaryDirectory()).createTemp('smartspend_demo_');
    PathProviderPlatform.instance = ui.TestFileDirectories(temp.path);
    await databaseFactory.setDatabasesPath(temp.path);
    SharedPreferences.setMockInitialValues({});
    expect(FirebaseAuthService.instance.isFirebaseAvailable, isFalse);
    binding.defaultBinaryMessenger.setMockMethodCallHandler(share, (
      call,
    ) async {
      if (call.method != 'shareFiles') throw UnsupportedError(call.method);
      files.add(
        File(((call.arguments as Map)['paths'] as List).single as String),
      );
      return 'dev.fluttercommunity.plus/share/success';
    });
  });

  tearDownAll(() async {
    binding.defaultBinaryMessenger.setMockMethodCallHandler(share, null);
    await (await ui.sqlite.database).close();
    PathProviderPlatform.instance = originalPaths;
    await temp.delete(recursive: true);
  });

  testWidgets('DL-08 Quản lý chi tiêu tháng từ mở ứng dụng đến xuất báo cáo', (
    tester,
  ) async {
    await tester.pumpWidget(const SmartSpendApp());
    await tester.pumpAndSettle();
    await press(tester, 'Bắt đầu');
    await press(tester, 'Chưa có tài khoản? Đăng ký');
    await ui.fillRegister(tester, 'demo-thang@example.com');
    await ui.submitRegister(tester);
    await waitFor(tester, find.text('Tổng số dư'));
    debugPrint('DEMO-01 Đã mở app và đăng ký tài khoản cục bộ.');

    await settings(tester);
    await press(tester, 'Quản lý ví');
    await press(tester, ui.cash);
    await ui.enter(tester, 1, '2000000');
    await press(tester, 'Lưu thay đổi');
    await waitFor(tester, find.text('2.000.000đ'));
    await back(tester);
    await press(tester, 'Quản lý danh mục');
    await press(tester, 'Thêm danh mục');
    await ui.enter(tester, 0, 'Chi phí đi lại');
    await press(tester, 'Lưu danh mục');
    await waitFor(tester, find.text('Chi phí đi lại'));
    await back(tester);
    await back(tester);
    await waitFor(tester, find.text('Tổng số dư'));
    expect(await walletBalance(), 2000000);
    debugPrint(
      'DEMO-02 Đã đặt số dư ví Tiền mặt 2.000.000đ và tạo danh mục Chi phí đi lại.',
    );

    await tab(tester, 'Ngân sách');
    await ui.tap(
      tester,
      find.widgetWithIcon(SquareIconButton, Icons.add_rounded),
    );
    await press(tester, 'Chọn danh mục');
    await press(tester, ui.food);
    await ui.enter(tester, 0, '500000');
    await press(tester, 'Lưu ngân sách');
    await waitFor(tester, find.text(ui.food));
    await tab(tester, 'Trang chủ');
    await ui.tap(tester, find.byType(FloatingActionButton));
    await press(tester, 'Thu nhập');
    await ui.enter(tester, 0, '5000000');
    await ui.enter(tester, 1, 'Lương tháng');
    await ui.selectCategory(tester, 'Lương');
    await press(tester, ui.submitTransaction);
    await waitFor(tester, find.text('7.000.000đ'));
    await ui.addExpense(tester, 400000, note: 'Chi tiền ăn trong tuần');
    await waitFor(tester, find.text('6.600.000đ'));
    await ui.dismissMessage(tester);
    await ui.tap(tester, find.byIcon(Icons.notifications_none_rounded));
    await waitFor(tester, find.text('Ăn uống đã dùng 80%'));
    await back(tester);
    await tab(tester, 'Lịch sử');
    await ui.tap(tester, find.byIcon(Icons.search_rounded));
    await ui.enter(tester, 0, 'Chi tiền ăn');
    await press(tester, 'Áp dụng bộ lọc');
    await waitFor(tester, find.text('Chi tiền ăn trong tuần'));
    expect(find.text('Lương tháng'), findsNothing);
    debugPrint(
      'DEMO-03 Thu 5.000.000đ, chi 400.000đ, số dư 6.600.000đ, cảnh báo ngân sách 80% và lọc lịch sử đạt.',
    );

    await tab(tester, 'Ngân sách');
    await press(tester, 'Mục tiêu tiết kiệm');
    await press(tester, 'Tạo mục tiêu');
    await ui.enter(tester, 0, 'Quỹ dự phòng');
    await ui.enter(tester, 1, '1000000');
    await press(tester, 'Lưu mục tiêu');
    await press(tester, 'Quỹ dự phòng');
    final beforeSavings = await walletBalance();
    await ui.enter(tester, 0, '200000');
    await press(tester, 'Nạp tiền');
    await waitFor(tester, find.text('20%'));
    final afterSavings = await walletBalance();
    expect(beforeSavings, 6600000);
    expect(afterSavings, 6400000);
    debugPrint(
      'DEMO-04 Mục tiêu đạt 20%. Số dư ví trước khi nạp $beforeSavings, sau khi nạp $afterSavings.',
    );
    await ui.dismissMessage(tester);
    await back(tester);

    await tab(tester, 'Nhóm & Nợ');
    await ui.tap(
      tester,
      find.widgetWithIcon(SquareIconButton, Icons.add_rounded),
    );
    await ui.enter(tester, 0, 'Chuyến đi cuối tuần');
    await press(tester, 'Tạo nhóm');
    await waitFor(tester, find.text('Thêm thành viên'));
    await ui.enter(tester, 0, 'Bình');
    await press(tester, 'Thêm vào nhóm');
    await waitFor(tester, find.text('Bình'));
    await ui.dismissMessage(tester);
    await back(tester);
    await press(tester, 'Chuyến đi cuối tuần');
    await waitFor(tester, find.text('Bình'));
    await press(tester, 'Thêm chi phí nhóm');
    await ui.enter(tester, 0, '300000');
    await ui.enter(tester, 1, 'Tiền đi chung');
    await press(tester, 'Nhiều người ứng tiền');
    await ui.enter(tester, 2, '250000');
    await ui.enter(tester, 3, '50000');
    await waitFor(tester, find.text('150.000đ'));
    expect(find.text('150.000đ'), findsNWidgets(2));
    await press(tester, 'Lưu chi phí');
    await waitFor(tester, find.textContaining('2 người ứng tiền'));
    await press(tester, 'Xem chi tiết & cân đối công nợ');
    await press(tester, 'Ghi nhận thanh toán');
    await ui.confirm(tester, 'Ghi nhận');
    await waitFor(tester, find.text('Không còn khoản nào cần thanh toán.'));
    await ui.dismissMessage(tester);
    await back(tester);
    await back(tester);
    debugPrint(
      'DEMO-05 Thêm Bình bằng tên, hai người ứng 300.000đ, chia đều và tất toán chênh lệch 100.000đ.',
    );

    await press(tester, 'Khoản nợ');
    await press(tester, 'Thêm khoản nợ');
    await ui.enter(tester, 0, 'Lan');
    await ui.enter(tester, 1, '300000');
    await press(tester, 'Trả hằng tháng');
    await ui.enter(tester, 2, '100000');
    await press(tester, 'Không ghi vào ví');
    await press(tester, ui.cash);
    await press(tester, 'Lưu khoản nợ');
    await press(tester, 'Nợ Lan');
    expect(find.text('Số tiền kỳ này'), findsOneWidget);
    await press(tester, 'Ghi nhận thanh toán');
    await waitFor(tester, find.text('Lần 1'));
    expect((await ui.groups.fetchDebts()).single.remaining, 200000);
    await ui.dismissMessage(tester);
    await back(tester);

    await settings(tester);
    await press(tester, 'Nhắc nhở hóa đơn');
    await press(tester, 'Thêm nhắc nhở');
    await ui.enter(tester, 0, 'Hóa đơn internet');
    await ui.enter(tester, 1, '150000');
    await press(tester, 'Lặp lại hàng tháng');
    await press(tester, 'Lưu nhắc nhở');
    await press(tester, 'Hóa đơn internet');
    await press(tester, 'Đánh dấu đã thanh toán');
    await press(tester, ui.cash);
    await waitFor(tester, find.text('Chưa có hóa đơn nào cần nhắc'));
    await ui.dismissMessage(tester);
    await back(tester);
    await press(tester, 'Sao lưu & đồng bộ');
    expect(find.text('Chưa bật đồng bộ'), findsOneWidget);
    await back(tester);
    await back(tester);
    debugPrint(
      'DEMO-06 Đã trả 100.000đ tiền nợ, dư nợ 200.000đ. Thanh toán hóa đơn 150.000đ đạt.',
    );

    await tab(tester, 'Báo cáo');
    await waitFor(tester, find.text('5.300.000đ'));
    await waitFor(tester, find.text('650.000đ'));
    await ui.tap(
      tester,
      find.widgetWithIcon(SquareIconButton, Icons.file_download_outlined),
    );
    await press(tester, 'Excel (.xlsx)');
    await press(tester, 'Xuất & chia sẻ');
    await waitFor(tester, find.textContaining('Đã lưu:'));
    final book = Excel.decodeBytes(await files.first.readAsBytes());
    expect(book['Tổng quan'].rows[2][1]?.value, IntCellValue(5300000));
    expect(book['Tổng quan'].rows[3][1]?.value, IntCellValue(650000));
    await ui.dismissMessage(tester);
    await press(tester, 'PDF');
    await press(tester, 'Xuất & chia sẻ');
    await waitFor(tester, find.textContaining('Đã lưu:'));
    expect(files, hasLength(2));
    expect(
      String.fromCharCodes((await files.last.readAsBytes()).take(5)),
      '%PDF-',
    );
    debugPrint(
      'DEMO-07 Báo cáo tổng thu 5.300.000đ, tổng chi 650.000đ. Tệp Excel và PDF được tạo.',
    );

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpAndSettle();
    await tester.pumpWidget(const SmartSpendApp());
    await tester.pumpAndSettle();
    await press(tester, 'Bắt đầu');
    await waitFor(tester, find.text('6.450.000đ'));
    expect((await ui.transactions.fetchTransactions()).length, 5);
    debugPrint(
      'DEMO-08 Mở lại giao diện, phiên và số dư 6.450.000đ vẫn được giữ.',
    );
  });
}
