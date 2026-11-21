import 'dart:convert';

import 'package:cashflow_app/finance_chat.dart';
import 'package:cashflow_app/finance_chat_session.dart';
import 'package:cashflow_app/finance_chat_stream.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart';

void main() {
  final period = ChatPeriod.ending(DateTime(2026, 11, 20));
  late Database store;
  setUp(() {
    store = sqlite3.openInMemory();
    store.execute('''
      CREATE TABLE accounts(id TEXT, user_id TEXT, name TEXT, exclude_from_stats INTEGER);
      CREATE TABLE categories(id TEXT, user_id TEXT, name TEXT, need_level TEXT);
      CREATE TABLE records(id TEXT, user_id TEXT, account_id TEXT, category_id TEXT, label_ids TEXT,
        occurred_at TEXT, status TEXT, type TEXT, currency TEXT, amount INTEGER, payee TEXT, note TEXT,
        planned_payment_id TEXT, exclude_from_budget INTEGER);
      CREATE TABLE budgets(id TEXT, user_id TEXT, name TEXT, period TEXT, amount INTEGER,
        category_ids TEXT, account_ids TEXT, label_ids TEXT, currency TEXT, start_date TEXT);
      INSERT INTO accounts VALUES ('cash','u','Dompet',0), ('side','u','Samping',1), ('other','v','Other',0);
      INSERT INTO categories VALUES ('food','u','Makan','want');
      INSERT INTO budgets VALUES ('b','u','Jajan','month',4500000,'["food"]','[]','["work"]','IDR','2026-10-01');
      INSERT INTO budgets VALUES ('future','u','Later','month',1,'[]','[]','[]','IDR','2026-12-01');
    ''');
    void buy(
      String id,
      String date, {
      String account = 'cash',
      String owner = 'u',
      String label = 'work',
      String status = 'confirmed',
      String type = 'expense',
      int? excluded,
      String payee = 'Kedai',
      int amount = 2000000,
    }) {
      store.execute("INSERT INTO records VALUES (?,?,?,'food',?,?,?,?,'IDR',?,?,NULL,NULL,?)", [
        id,
        owner,
        account,
        '["$label"]',
        '${date}T12:00:00Z',
        status,
        type,
        amount,
        payee,
        excluded,
      ]);
    }

    buy('old', '2026-10-20');
    buy('a', '2026-11-02');
    buy('b', '2026-11-09');
    buy('c', '2026-11-12', excluded: 1);
    buy('d', '2026-11-16', label: 'home');
    buy('extra', '2026-11-05', payee: 'Toko', amount: 1000000);
    buy('excluded', '2026-11-07', account: 'side');
    buy('unconfirmed', '2026-11-07', status: 'pending');
    buy('transfer', '2026-11-07', type: 'transfer');
    buy('private', '2026-11-07', account: 'other', owner: 'v');
    buy('later', '2026-12-01');
  });
  tearDown(() => store.close());

  Future<FinanceSnapshot> load({String? label, String? account}) => readFinanceChat(
    (sql, params) async => store.select(sql, params).toList(),
    'u',
    period,
    accountId: account,
    labelId: label,
  );

  test('equal calendar windows, selected month capped at today', () {
    expect(period.days, 28);
    expect(period.previousStart, DateTime(2026, 9, 26));
    expect(ChatPeriod.ending(DateTime(2026, 11, 20), reportMonth: DateTime(2026, 11)).days, 20);
    expect(ChatPeriod.ending(DateTime(2026, 3), reportMonth: DateTime(2026, 2)).days, 28);
  });

  test('evidence follows report filters while budget total and contribution use budget filters', () async {
    final snapshot = await load(label: 'work');
    final option = snapshot.opportunities().single;
    expect(option.pattern.evidence.map((r) => r['id']), ['c', 'b', 'a']);
    expect(option.pattern.previousCount, 1);
    expect(option.net, isNull);
    expect(option.gross, 4000000);
    final impact = snapshot.impacts.single;
    expect(impact.spent, 5000000);
    expect(impact.pattern.evidence.map((r) => r['id']).toSet(), {'a', 'b'});
    expect((await load(account: 'side')).patterns.single.evidence.single['id'], 'excluded');
    expect((await load(account: 'other')).patterns, isEmpty);
  });

  test('net savings rank by comparable assumptions with unknowns last and no overlapping groups', () async {
    final p = (await load()).opportunities().single.pattern;
    final q = SpendingPattern((categoryId: 'x', merchant: 'x'), 'X')
      ..evidence.addAll([{}, {}])
      ..amount = 10000000
      ..previousCount = 1;
    final data = FinanceSnapshot(period, [p, q], []);
    expect(data.opportunities(costs: {p.key: 1000000}).first.pattern, p);
    expect(data.opportunities(costs: {p.key: 1000000, q.key: 0}).first.pattern, q);
    expect(data.opportunities(costs: {p.key: 2000000}).single.pattern, q);
    expect(data.opportunities(excluded: {q.key}).single.pattern, p);
  });

  test('offline selection, replacement cost and AI follow-ups use the same evidence and minor units', () async {
    final session = FinanceChatSession(await load(), privateNames: ['Dompet']);
    expect(session.savings().choices.single.count, 4);
    expect(session.simulate(count: 2).text, contains('biaya pengganti'));
    expect(session.evidence().choices.single.evidence.length, 4);
    final followUp = await session.ask(
      'Kedai dari Dompet, penggantinya 5rb',
      aiConsent: true,
      classify: (text) async {
        expect(text, isNot(contains('Kedai')));
        expect(text, isNot(contains('Dompet')));
        return {'action': 'simulate', 'target': '', 'count': -1, 'unit': 'period', 'rupiah': 5000};
      },
    );
    expect(followUp.text, contains('30.000'));
    expect(session.simulate(count: 1, perWeek: true).text, contains('60.000'));
    expect(session.simulate(count: 5).text, contains('1 sampai 4'));
    expect(session.exclude().choices, isEmpty);
  });

  test('AI consent, unavailable classifier, and fabricated targets keep local options usable', () async {
    final session = FinanceChatSession(await load());
    var calls = 0;
    Future<Map<String, dynamic>> offline(String _) async {
      calls++;
      throw StateError('offline');
    }

    await session.ask('hemat?', aiConsent: false, classify: offline);
    expect(calls, 0);
    expect((await session.ask('hemat?', aiConsent: true, classify: offline)).text, contains('Coba lagi'));
    expect(
      (await session.ask(
        'hemat?',
        aiConsent: true,
        classify: (_) async => {'action': 'exclude', 'target': '[p9]'},
      )).choices,
      isEmpty,
    );
    expect(session.habits().choices.single.count, 2);
    expect(session.exclude().choices, isEmpty);
  });

  test('the classifier cannot invent a replacement cost or turn an amount into a purchase count', () async {
    final session = FinanceChatSession(await load());
    final pattern = session.savings().choices.single;
    final invented = await session.ask(
      'Kalau dikurangi dua kali?',
      aiConsent: true,
      classify: (_) async => {'action': 'simulate', 'target': '', 'count': 2, 'unit': 'period', 'rupiah': 15000},
    );
    expect(invented.text, isNot(contains('15.000')));
    expect(session.replacementCost(pattern), isNull);
    final mixed = await session.ask(
      'Penggantinya Rp 5.000',
      aiConsent: true,
      classify: (_) async => {'action': 'simulate', 'target': '', 'count': 5, 'unit': 'period', 'rupiah': 5000},
    );
    expect(mixed.text, isNot(contains('5 transaksi')));
    expect(session.replacementCost(pattern), isNull);
  });

  test('a short follow-up uses the previous simulation count or clarified replacement cost', () async {
    final session = FinanceChatSession(await load());
    final pattern = session.savings().choices.single;
    session.simulate(count: 2);
    final reply = await session.ask('5rb', aiConsent: true, classify: (_) => throw StateError('expected local reply'));
    expect(reply.text, contains('hemat bersih Rp 30.000'));
    expect(session.replacementCost(pattern), 500000);
    final followUp = await session.ask(
      'Kalau cuma sekali seminggu?',
      aiConsent: true,
      classify: (_) async => {'action': 'simulate', 'target': '', 'count': 1, 'unit': 'week', 'rupiah': -1},
    );
    expect(followUp.text, contains('4 transaksi Kedai'));
  });

  test('SSE parses split UTF-8 and CRLF, and rejects interrupted or failed streams', () async {
    final chunks = utf8
        .encode(
          'event: status\r\ndata: {"stage":"reading"}\r\n\r\n'
          'event: command\r\ndata: {"action":"savings","sample":"é"}\r\n\r\n',
        )
        .map((b) => [b]);
    var progress = false;
    final command = await readFinanceChatCommand(Stream.fromIterable(chunks), onReading: () => progress = true);
    expect(progress, true);
    expect(command['sample'], 'é');
    for (final interrupted in [
      'event: command\ndata: {"action":"savings"}\n',
      'event: error\ndata: {"status":502}\n\n',
    ]) {
      await expectLater(readFinanceChatCommand(Stream.value(utf8.encode(interrupted))), throwsFormatException);
    }
  });
}
