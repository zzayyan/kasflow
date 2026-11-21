import 'dart:async';

import 'package:cashflow_app/finance_chat.dart';
import 'package:cashflow_app/finance_chat_session.dart';
import 'package:cashflow_app/screens/finance_chat_page.dart';
import 'package:cashflow_app/theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:intl/date_symbol_data_local.dart';

class _OfflineSession extends FinanceChatSession {
  _OfflineSession(super.snapshot);
  int calls = 0;
  @override
  Future<FinanceReply> ask(
    String question, {
    required bool aiConsent,
    ClassifyQuestion? classify,
    void Function()? onReading,
    Future<void>? abortSignal,
  }) {
    calls++;
    return super.ask(question, aiConsent: aiConsent, classify: (_) => throw StateError('offline'));
  }
}

class _PendingSession extends FinanceChatSession {
  _PendingSession(super.snapshot);
  final command = Completer<Map<String, dynamic>>();
  void Function()? reading;

  @override
  Future<FinanceReply> ask(
    String question, {
    required bool aiConsent,
    ClassifyQuestion? classify,
    void Function()? onReading,
    Future<void>? abortSignal,
  }) {
    reading = onReading;
    return super.ask(question, aiConsent: aiConsent, classify: (_) => command.future);
  }
}

void main() {
  setUpAll(() => initializeDateFormatting('id_ID'));
  final period = ChatPeriod.ending(DateTime(2026, 11, 20), reportMonth: DateTime(2026, 11));

  Future<void> open(WidgetTester tester, FinanceChatPage page, {double scale = 1}) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(360, 760);
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        theme: buildAppTheme(Brightness.light),
        builder: (ctx, child) => MediaQuery(
          data: MediaQuery.of(ctx).copyWith(textScaler: TextScaler.linear(scale)),
          child: child!,
        ),
        home: Builder(
          builder: (ctx) => Scaffold(
            body: TextButton(
              onPressed: () => Navigator.of(ctx).push(MaterialPageRoute<void>(builder: (_) => page)),
              child: const Text('Laporan'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Laporan'));
    await tester.pumpAndSettle();
  }

  testWidgets('offline paths, explicit consent, retryable draft, logout with a sheet open', (tester) async {
    final ended = StreamController<void>();
    addTearDown(ended.close);
    final session = _OfflineSession(FinanceSnapshot(period, [], []));
    await open(
      tester,
      FinanceChatPage(period: period, scope: 'Semua akun', open: () async => session, sessionEnded: ended.stream),
      scale: 1.3,
    );
    await tester.tap(find.text('Di mana aku bisa hemat?'));
    await tester.pumpAndSettle();
    expect(find.textContaining('pembanding yang cukup'), findsOneWidget);
    await tester.tap(find.byTooltip('Pertanyaan offline'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Kebiasaan mana yang membebani anggaranku?'));
    await tester.pumpAndSettle();
    expect(find.textContaining('belum ditemukan'), findsOneWidget);
    await tester.enterText(find.byType(TextField), 'Berapa yang bisa dihemat?');
    await tester.pump();
    await tester.tap(find.byTooltip('Kirim pertanyaan'));
    await tester.pumpAndSettle();
    expect(session.calls, 0);
    await tester.tap(find.text('Batal'));
    await tester.pumpAndSettle();
    expect(find.text('Berapa yang bisa dihemat?'), findsOneWidget);
    await tester.tap(find.byTooltip('Kirim pertanyaan'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Kirim'));
    await tester.pumpAndSettle();
    expect(session.calls, 1);
    expect(find.textContaining('belum dapat diproses'), findsOneWidget);
    expect(find.text('Berapa yang bisa dihemat?'), findsOneWidget);
    await tester.tap(find.byTooltip('Pertanyaan offline'));
    await tester.pumpAndSettle();
    ended.add(null);
    await tester.pumpAndSettle();
    expect(find.byType(FinanceChatPage), findsNothing);
    expect(find.text('Laporan'), findsOneWidget);
  });

  testWidgets('a local load failure can retry and supporting records use the shared evidence sheet', (tester) async {
    final p = SpendingPattern((categoryId: 'food', merchant: 'warung'), 'Warung')
      ..previousCount = 1
      ..previousAmount = 1000000;
    for (final day in [8, 12]) {
      p.evidence.add({
        'occurred_at': DateTime(2026, 11, day).toIso8601String(),
        'amount': 1000000,
        'note': 'Nasi sayur',
        'account': 'Dompet',
        'category': 'Makan',
      });
      p.amount += 1000000;
    }
    final session = FinanceChatSession(FinanceSnapshot(period, [p], []));
    var attempts = 0;
    await open(
      tester,
      FinanceChatPage(
        period: period,
        scope: 'Dompet',
        open: () async {
          if (++attempts == 1) throw StateError('unavailable');
          return session;
        },
      ),
    );
    await tester.tap(find.text('Coba lagi'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Di mana aku bisa hemat?'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Lihat transaksi'));
    await tester.pumpAndSettle();
    expect(find.text('Nasi sayur'), findsNWidgets(2));
    expect(find.textContaining('2 transaksi Warung'), findsOneWidget);
  });

  testWidgets('suggestions under the latest reply send themselves as the next question', (tester) async {
    final session = _PendingSession(FinanceSnapshot(period, [], []));
    await open(tester, FinanceChatPage(period: period, scope: 'Semua akun', open: () async => session));
    await tester.tap(find.text('Di mana aku bisa hemat?'));
    await tester.pumpAndSettle();
    await tester.tap(find.text(starterSuggestions.first));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Kirim'));
    await tester.pumpAndSettle();
    session.command.complete({
      'action': 'answer',
      'target': '',
      'count': -1,
      'unit': 'period',
      'rupiah': -1,
      'reply': 'Belum ada belanja di periode ini.',
      'suggestions': ['Kenapa sepi?'],
    });
    await tester.pumpAndSettle();
    expect(find.text('Belum ada belanja di periode ini.'), findsOneWidget);
    expect(find.text('Kenapa sepi?'), findsOneWidget);
    expect(find.text(starterSuggestions.first), findsOneWidget); // now only the question bubble
  });

  testWidgets('typed questions appear immediately and update when the server starts reading', (tester) async {
    final session = _PendingSession(FinanceSnapshot(period, [], []));
    await open(tester, FinanceChatPage(period: period, scope: 'Semua akun', open: () async => session));
    const question = 'Apa yang bisa kukurangi?';
    await tester.enterText(find.byType(TextField), question);
    await tester.pump();
    await tester.tap(find.byTooltip('Kirim pertanyaan'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Kirim'));
    await tester.pumpAndSettle();
    expect(find.text(question), findsNWidgets(2)); // the draft stays available until success
    expect(find.text('Menghubungi Kasflow…'), findsOneWidget);
    session.reading!();
    await tester.pumpAndSettle();
    expect(find.text('Memahami pertanyaanmu…'), findsOneWidget);
    session.command.complete({'action': 'savings', 'target': ''});
    await tester.pumpAndSettle();
    expect(find.textContaining('pembanding yang cukup'), findsOneWidget);
    expect(find.text(question), findsOneWidget);
    expect(find.text('Memahami pertanyaanmu…'), findsNothing);
  });
}
