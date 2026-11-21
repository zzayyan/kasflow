import 'db.dart';
import 'reports.dart';

/// Local calendar days, with an exclusive end. Month-to-date and the default
/// four-week window both use a preceding window of exactly the same length.
class ChatPeriod {
  ChatPeriod._(this.start, this.end);
  final DateTime start, end;

  factory ChatPeriod.ending(DateTime today, {DateTime? reportMonth}) {
    final tomorrow = DateTime(today.year, today.month, today.day + 1);
    if (reportMonth == null) {
      return ChatPeriod._(DateTime(tomorrow.year, tomorrow.month, tomorrow.day - 28), tomorrow);
    }
    final (first, next) = periodRange('month', reportMonth);
    if (!first.isBefore(tomorrow)) throw ArgumentError('Future report month');
    return ChatPeriod._(first, next.isBefore(tomorrow) ? next : tomorrow);
  }

  int get days =>
      DateTime.utc(end.year, end.month, end.day).difference(DateTime.utc(start.year, start.month, start.day)).inDays;
  DateTime get previousStart => DateTime(start.year, start.month, start.day - days);
}

typedef ChatGroup = ({String? categoryId, String merchant});
typedef ChatRow = Map<String, dynamic>;
typedef ReadChatRows = Future<List<ChatRow>> Function(String sql, List<Object?> params);

class SpendingPattern {
  SpendingPattern(this.key, this.name);
  final ChatGroup key;
  final String name;
  final evidence = <ChatRow>[];
  int previousCount = 0, previousAmount = 0, amount = 0;
  int get count => evidence.length;
  int get extraPurchases => count - previousCount;

  /// All monetary values are in minor units, as in records.amount.
  int savings(int purchases, {required int replacementCost}) {
    RangeError.checkValueInInterval(purchases, 0, count, 'purchases');
    RangeError.checkNotNegative(replacementCost, 'replacementCost');
    if (count == 0) return 0;
    return (amount * purchases / count).round() - purchases * replacementCost;
  }
}

class SavingOption {
  const SavingOption(this.pattern, this.replacementCost);
  final SpendingPattern pattern;
  final int? replacementCost;
  int get gross => pattern.savings(pattern.extraPurchases, replacementCost: 0);
  int? get net => replacementCost == null ? null : gross - pattern.extraPurchases * replacementCost!;
}

typedef BudgetImpact = ({String budget, int spent, int limit, DateTime start, DateTime end, SpendingPattern pattern});
typedef BudgetStatus = ({String name, String period, int spent, int limit});

/// One category's spending in the period and the preceding window, fixed costs included.
class CategorySpend {
  CategorySpend(this.name, this.need);
  final String name;
  final String? need;
  int amount = 0, count = 0, previousAmount = 0;
}

class FinanceSnapshot {
  FinanceSnapshot(
    this.period,
    this.patterns,
    this.impacts, {
    this.categories = const [],
    this.budgets = const [],
    this.income = 0,
    this.previousIncome = 0,
    this.largest = const [],
  });
  final ChatPeriod period;
  final List<SpendingPattern> patterns;
  final List<BudgetImpact> impacts;

  /// Largest first.
  final List<CategorySpend> categories;
  final List<BudgetStatus> budgets;
  final int income, previousIncome;

  /// The period's largest expenses, largest first.
  final List<ChatRow> largest;

  /// Unknown replacement costs stay visibly separate from ranked net savings.
  List<SavingOption> opportunities({Map<ChatGroup, int> costs = const {}, Set<ChatGroup> excluded = const {}}) {
    final options = <SavingOption>[];
    for (final p in patterns) {
      if (excluded.contains(p.key) || p.previousCount == 0 || p.extraPurchases <= 0) {
        continue;
      }
      final cost = costs[p.key];
      if (cost != null) RangeError.checkNotNegative(cost, 'replacementCost');
      final option = SavingOption(p, cost);
      if (option.net == null || option.net! > 0) options.add(option);
    }
    options.sort((a, b) {
      if ((a.net == null) != (b.net == null)) return a.net == null ? 1 : -1;
      final byAmount = (b.net ?? b.gross).compareTo(a.net ?? a.gross);
      return byAmount != 0 ? byAmount : a.pattern.name.compareTo(b.pattern.name);
    });
    return options;
  }
}

final _chatRecordsSql =
    '''
  SELECT r.id, r.type, r.amount, r.note, r.payee, r.occurred_at, r.category_id, r.planned_payment_id,
    c.need_level, c.name AS category, a.name AS account, julianday(r.occurred_at) >= julianday(?2) AS current_period
  FROM records r JOIN accounts a ON a.id=r.account_id AND a.user_id=r.user_id
  LEFT JOIN categories c ON c.id=r.category_id AND c.user_id=r.user_id
  WHERE r.user_id=?1 AND r.status='confirmed' AND r.type IN ('expense', 'income') AND r.currency='IDR'
    AND julianday(r.occurred_at) >= julianday(?3) AND julianday(r.occurred_at) < julianday(?4)
    AND ${accountScope(5)}
    AND (?6 IS NULL OR EXISTS (SELECT 1 FROM json_each(r.label_ids) l WHERE l.value=?6))
  ORDER BY julianday(r.occurred_at) DESC, r.id''';

List<SpendingPattern> _groupExpenses(Iterable<ChatRow> rows) {
  final groups = <ChatGroup, SpendingPattern>{};
  for (final r in rows) {
    final merchant = (r['payee'] as String? ?? '').trim();
    final category = r['category_id'] as String?;
    if (merchant.isEmpty && category == null) continue;
    final key = (categoryId: category, merchant: merchant.toLowerCase());
    final p = groups.putIfAbsent(
      key,
      () => SpendingPattern(key, merchant.isEmpty ? r['category'] ?? 'Tanpa kategori' : merchant),
    );
    if (r['current_period'] == 1) {
      p.evidence.add(r);
      p.amount += r['amount'] as int;
    } else {
      p.previousCount++;
      p.previousAmount += r['amount'] as int;
    }
  }
  return groups.values.toList();
}

Future<FinanceSnapshot> loadFinanceChat(ChatPeriod period, {String? accountId, String? labelId}) async {
  final owner = currentUserId;
  if (owner == null) throw StateError('Sign-in required');
  final result = await db.readTransaction(
    (tx) => readFinanceChat(
      (sql, params) async => (await tx.getAll(sql, params)).toList(),
      owner,
      period,
      accountId: accountId,
      labelId: labelId,
    ),
  );
  if (currentUserId != owner) throw StateError('Session changed');
  return result;
}

Future<FinanceSnapshot> readFinanceChat(
  ReadChatRows read,
  String owner,
  ChatPeriod period, {
  String? accountId,
  String? labelId,
}) async {
  String iso(DateTime day) => day.toUtc().toIso8601String();
  final all = await read(_chatRecordsSql, [
    owner,
    iso(period.start),
    iso(period.previousStart),
    iso(period.end),
    accountId,
    labelId,
  ]);
  final rows = all.where((r) => r['type'] == 'expense').toList();
  var income = 0, previousIncome = 0;
  for (final r in all.where((r) => r['type'] == 'income')) {
    if (r['current_period'] == 1) {
      income += r['amount'] as int;
    } else {
      previousIncome += r['amount'] as int;
    }
  }
  final current = {
    for (final r in rows)
      if (r['current_period'] == 1) r['id']: r,
  };
  final patterns = _groupExpenses(rows.where((r) => !isFixedExpense(r)));
  final categories = <String?, CategorySpend>{};
  for (final r in rows) {
    final c = categories.putIfAbsent(
      r['category_id'] as String?,
      () => CategorySpend(r['category'] as String? ?? 'Tanpa kategori', r['need_level'] as String?),
    );
    if (r['current_period'] == 1) {
      c.amount += r['amount'] as int;
      c.count++;
    } else {
      c.previousAmount += r['amount'] as int;
    }
  }
  final budgetStatuses = <BudgetStatus>[];
  final impacts = <BudgetImpact>[];
  final asOf = DateTime(period.end.year, period.end.month, period.end.day - 1);
  final budgets = await read(
    "SELECT * FROM budgets WHERE user_id=?1 AND currency='IDR' AND start_date<=?2 ORDER BY id",
    [owner, dateOnly(asOf)],
  );
  for (final b in budgets) {
    final (start, _) = periodRange(b['period'] as String, asOf);
    final matches = await read(
      "SELECT r.id, r.amount $budgetRecordsSql AND r.user_id=?6 AND a.user_id=?6 AND r.currency='IDR'",
      [iso(start), iso(period.end), b['category_ids'] ?? '[]', b['account_ids'] ?? '[]', b['label_ids'] ?? '[]', owner],
    );
    final spent = matches.fold<int>(0, (sum, r) => sum + (r['amount'] as int));
    final limit = b['amount'] as int;
    budgetStatuses.add((name: b['name'] as String, period: b['period'] as String, spent: spent, limit: limit));
    if (spent <= limit) continue;
    final repeated = _groupExpenses(matches.map((r) => current[r['id']]).whereType<ChatRow>());
    for (final p in repeated.where((p) => p.count >= 2)) {
      impacts.add((budget: b['name'] as String, spent: spent, limit: limit, start: start, end: period.end, pattern: p));
    }
  }
  impacts.sort((a, b) => b.pattern.amount.compareTo(a.pattern.amount));
  return FinanceSnapshot(
    period,
    patterns,
    impacts,
    categories: categories.values.toList()..sort((a, b) => b.amount.compareTo(a.amount)),
    budgets: budgetStatuses,
    income: income,
    previousIncome: previousIncome,
    largest: (current.values.toList()..sort((a, b) => (b['amount'] as int).compareTo(a['amount'] as int)))
        .take(5)
        .toList(),
  );
}
