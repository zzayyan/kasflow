import 'package:cashflow_app/screens/plans_tab.dart';
import 'package:cashflow_app/screens/records_tab.dart';
import 'package:cashflow_app/theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart';

void main() {
  test('budgetSpentSql: an expense kept out of budgets is not counted', () {
    final db = sqlite3.openInMemory();
    addTearDown(db.close);
    db.execute('''
      CREATE TABLE accounts (id TEXT, exclude_from_stats INTEGER);
      CREATE TABLE records (id TEXT, account_id TEXT, type TEXT, amount INTEGER, status TEXT,
        occurred_at TEXT, category_id TEXT, label_ids TEXT, exclude_from_budget INTEGER);
      INSERT INTO accounts VALUES ('cash', 0);
      INSERT INTO records VALUES
        ('food', 'cash', 'expense', 100, 'confirmed', '2026-11-05T10:00:00Z', NULL, '[]', 0),
        ('doctor', 'cash', 'expense', 900, 'confirmed', '2026-11-06T10:00:00Z', NULL, '[]', 1),
        ('synced', 'cash', 'expense', 50, 'confirmed', '2026-11-07T10:00:00Z', NULL, '[]', NULL);
    ''');
    final spent = db.select(budgetSpentSql, ['2026-11-01', '2026-12-01', '[]', '[]', '[]']).first['spent'];
    expect(spent, 150); // the doctor's visit stays out; a row from before the column counts
  });

  test('budgetEverydaySpentSql: rent and paid bills stay out of the daily allowance', () {
    final db = sqlite3.openInMemory();
    addTearDown(db.close);
    db.execute('''
      CREATE TABLE accounts (id TEXT, exclude_from_stats INTEGER);
      CREATE TABLE categories (id TEXT, need_level TEXT);
      CREATE TABLE records (id TEXT, account_id TEXT, type TEXT, amount INTEGER, status TEXT,
        occurred_at TEXT, category_id TEXT, label_ids TEXT, exclude_from_budget INTEGER, planned_payment_id TEXT);
      INSERT INTO accounts VALUES ('cash', 0);
      INSERT INTO categories VALUES ('home', 'must'), ('food', 'need');
      INSERT INTO records VALUES
        ('rent', 'cash', 'expense', 1500, 'confirmed', '2026-12-01T03:00:00Z', 'home', '[]', 0, NULL),
        ('wifi', 'cash', 'expense', 300, 'confirmed', '2026-12-01T04:00:00Z', NULL, '[]', 0, 'bill'),
        ('lunch', 'cash', 'expense', 25, 'confirmed', '2026-12-01T05:00:00Z', 'food', '[]', 0, NULL),
        ('snack', 'cash', 'expense', 5, 'confirmed', '2026-12-01T06:00:00Z', NULL, '[]', 0, NULL);
    ''');
    List<Object?> args() => ['2026-12-01', '2026-12-02', '[]', '[]', '[]'];
    expect(db.select(budgetSpentSql, args()).first['spent'], 1830); // all of it still leaves the budget
    expect(db.select(budgetEverydaySpentSql, args()).first['spent'], 30); // only lunch and the snack
  });

  for (final brightness in Brightness.values) {
    testWidgets('RecordRow marks an expense kept out of budgets ($brightness)', (tester) async {
      Map<String, dynamic> row(int excluded) => {
        'id': 'r$excluded',
        'type': 'expense',
        'amount': 15000000,
        'note': 'Dokter gigi',
        'category_name': 'Kesehatan',
        'account_name': 'BRI',
        'exclude_from_budget': excluded,
      };
      await tester.pumpWidget(
        MaterialApp(
          theme: buildAppTheme(brightness),
          home: Scaffold(
            body: Column(
              children: [
                RecordRow(row(1), detail: '15.33'),
                RecordRow(row(0), detail: '15.33'),
              ],
            ),
          ),
        ),
      );
      expect(find.text('Kesehatan · di luar budget'), findsOneWidget);
      expect(find.text('Kesehatan'), findsOneWidget); // the counted one says nothing extra
    });
  }
}
