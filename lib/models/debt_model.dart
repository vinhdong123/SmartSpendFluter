import 'recurring_model.dart';

class DebtModel {
  final String id;
  final String counterparty;
  final bool isBorrowed; // true: mình đi vay, false: mình cho vay
  final int principal;
  final int paid;
  final DateTime openedOn;
  final DateTime? _firstDueOn;
  // null: khoản cũ cho nhập tự do, 0: trả một lần, > 0: mức trả mỗi tháng.
  final int? installmentAmount;
  final String? note;

  const DebtModel({
    required this.id,
    required this.counterparty,
    required this.isBorrowed,
    required this.principal,
    required this.paid,
    required this.openedOn,
    DateTime? dueOn,
    this.installmentAmount,
    this.note,
  }) : _firstDueOn = dueOn;

  int get remaining => principal - paid < 0 ? 0 : principal - paid;
  bool get isSettled => remaining <= 0;
  double get ratio => principal <= 0 ? 0 : (paid / principal).clamp(0.0, 1.0);
  bool get isMonthly => (installmentAmount ?? 0) > 0;

  int? get scheduledPayment {
    final installment = installmentAmount;
    if (installment == null) return null;
    if (installment == 0) return remaining;
    return (installment - paid % installment).clamp(0, remaining);
  }

  DateTime? get dueOn {
    if (!isMonthly || _firstDueOn == null) return _firstDueOn;
    if (isSettled) return null;
    return RecurringModel.monthlyOccurrence(
      _firstDueOn,
      paid ~/ installmentAmount!,
    );
  }

  bool get isOverdue {
    final due = dueOn;
    if (due == null || isSettled) return false;
    final now = DateTime.now();
    return due.isBefore(DateTime(now.year, now.month, now.day));
  }

  /// Còn tối đa 3 ngày nữa đến hạn (hoặc đã quá hạn).
  bool get isDueSoon {
    final due = dueOn;
    if (due == null || isSettled) return false;
    final now = DateTime.now();
    return !due.isAfter(DateTime(now.year, now.month, now.day + 3));
  }
}

class DebtPaymentModel {
  final String id;
  final int amount;
  final DateTime date;
  final String? note;

  const DebtPaymentModel({
    required this.id,
    required this.amount,
    required this.date,
    this.note,
  });
}
