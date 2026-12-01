import 'dart:async';

import 'package:cashflow_app/screens/plans_tab.dart';
import 'package:flutter_test/flutter_test.dart';

BudgetView budget(String name, String period, int amount) =>
    BudgetView({'id': name, 'name': name, 'period': period, 'amount': amount}, 0);

void main() {
  test('mainBudget: monthly before weekly before yearly, then the largest', () {
    final pick = mainBudget([
      budget('Liburan', 'year', 1000000000),
      budget('Jajan', 'week', 20000000),
      budget('Kopi', 'month', 30000000),
      budget('Biaya hidup', 'month', 250000000),
    ]);
    expect(pick?.row['name'], 'Biaya hidup');
    expect(mainBudget([budget('Jajan', 'week', 1), budget('Liburan', 'year', 9)])?.row['name'], 'Jajan');
    expect(mainBudget([]), null);
  });

  test('mainBudget: the picked budget wins while it exists', () {
    final all = [budget('Biaya hidup', 'month', 250000000), budget('Liburan', 'year', 1000000000)];
    expect(mainBudget(all, pickedId: 'Liburan')?.row['name'], 'Liburan');
    expect(mainBudget(all, pickedId: 'deleted')?.row['name'], 'Biaya hidup');
  });

  test('rerunEachDay: figures turn over at midnight with no table change', () async {
    // The app stays open from 30 November into 1 December, and nothing is recorded.
    var now = DateTime(2026, 11, 30, 23, 59);
    final tables = StreamController<String>();
    final seen = <String>[];
    final sub = rerunEachDay(
      tables.stream,
      (rows) async => '$rows@${now.month}-${now.day}',
      now: () => now,
      tick: const Duration(milliseconds: 5),
    ).listen(seen.add);
    addTearDown(sub.cancel);

    tables.add('budgets');
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(seen, ['budgets@11-30']); // no new day, no rerun

    now = DateTime(2026, 12, 1, 0, 1);
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(seen, ['budgets@11-30', 'budgets@12-1']); // once, with the last rows
  });
}
