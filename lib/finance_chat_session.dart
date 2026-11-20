import 'db.dart';
import 'finance_chat.dart';
import 'money.dart';
import 'notifications.dart' show redact;

typedef FinanceReply = ({String text, List<SpendingPattern> choices, bool retryable});
typedef ClassifyQuestion = Future<Map<String, dynamic>> Function(String text);

/// Create one per open chat. The caller discards the session on logout or a filter change.
class FinanceChatSession {
  FinanceChatSession(this.snapshot, {this.privateNames = const []});
  final FinanceSnapshot snapshot;
  final List<String> privateNames;
  final _excluded = <ChatGroup>{};
  final _costs = <ChatGroup, int>{};
  SpendingPattern? _selected;
  int? _lastCount;
  bool _showingHabits = false;
  String? _owner;

  static Future<FinanceChatSession> open(ChatPeriod period, {String? accountId, String? labelId}) async {
    final owner = currentUserId;
    if (owner == null) throw StateError('Sign-in required');
    final data = await loadFinanceChat(period, accountId: accountId, labelId: labelId);
    final names = await db.getAll(
      '''
      SELECT name FROM accounts WHERE user_id=?1
      UNION SELECT payee AS name FROM records WHERE user_id=?1 AND payee IS NOT NULL
      UNION SELECT name FROM categories WHERE user_id=?1
    ''',
      [owner],
    );
    if (owner != currentUserId) throw StateError('Session changed');
    return FinanceChatSession(data, privateNames: [userDisplayName(), for (final r in names) r['name'] as String])
      .._owner = owner;
  }

  void _checkOwner() {
    if (_owner != null && currentUserId != _owner) {
      throw StateError('Session changed');
    }
  }

  FinanceReply _reply(String text, [List<SpendingPattern> choices = const []]) =>
      (text: text, choices: choices, retryable: false);

  int simulationCount(SpendingPattern p) =>
      (identical(p, _selected) ? _lastCount : null) ?? (p.previousCount > 0 ? p.extraPurchases.clamp(1, p.count) : 1);
  int? replacementCost(SpendingPattern p) => _costs[p.key];

  String _dates(DateTime start, DateTime end) {
    String date(DateTime d) => '${d.day}/${d.month}/${d.year}';
    return '${date(start)}–${date(DateTime(end.year, end.month, end.day - 1))}';
  }

  void select(SpendingPattern pattern) {
    _checkOwner();
    if (!identical(pattern, _selected)) _lastCount = null;
    _selected = pattern;
  }

  FinanceReply savings() {
    _checkOwner();
    _showingHabits = false;
    final options = snapshot.opportunities(costs: _costs, excluded: _excluded).take(3).toList();
    if (options.isEmpty) {
      _selected = null;
      _lastCount = null;
      return _reply('Belum ada pola belanja dengan pembanding yang cukup untuk memperkirakan penghematan.');
    }
    select(options.first.pattern);
    final period = snapshot.period;
    return _reply(
      [
        'Periode ${_dates(period.start, period.end)}, dibandingkan dengan ${_dates(period.previousStart, period.start)}.',
        for (final o in options)
          '${o.pattern.name}: ${o.pattern.count} transaksi (sebelumnya ${o.pattern.previousCount}). '
              'Rata-rata ${formatAmount((o.pattern.amount / o.pattern.count).round())} per transaksi '
              '(sebelumnya ${formatAmount((o.pattern.previousAmount / o.pattern.previousCount).round())}). '
              'Jika kembali ke frekuensi sebelumnya, '
              '${o.net == null ? "pengeluaran bisa turun ${formatAmount(o.gross)} sebelum biaya pengganti" : "estimasi hemat bersih ${formatAmount(o.net!)} dengan pengganti ${formatAmount(o.replacementCost!)} per transaksi"}.',
      ].join('\n'),
      [for (final o in options) o.pattern],
    );
  }

  FinanceReply habits() {
    _checkOwner();
    _showingHabits = true;
    final hits = snapshot.impacts.where((i) => !_excluded.contains(i.pattern.key)).take(3).toList();
    if (hits.isEmpty) {
      _selected = null;
      _lastCount = null;
      return _reply(
        'Dalam catatan periode ini, belum ditemukan belanja berulang yang ikut terhitung dalam anggaran yang terlampaui.',
      );
    }
    select(hits.first.pattern);
    return _reply(
      [
        for (final i in hits)
          '${i.pattern.name}: ${i.pattern.count} transaksi senilai ${formatAmount(i.pattern.amount)} ikut terhitung '
              'dalam anggaran ${i.budget}. Total anggaran terpakai ${formatAmount(i.spent)} dari ${formatAmount(i.limit)} '
              'pada ${_dates(i.start, i.end)}.',
      ].join('\n'),
      [for (final i in hits) i.pattern],
    );
  }

  FinanceReply simulate({int? count, int? replacementCost, bool perWeek = false}) {
    _checkOwner();
    final p = _selected;
    if (p == null) {
      return _reply('Pilih pola belanja yang ingin disimulasikan.');
    }
    if (perWeek && count != null) {
      count = (count * snapshot.period.days / 7).round();
    }
    count ??= _lastCount ?? (p.previousCount > 0 ? p.extraPurchases : 0);
    if (count <= 0 || count > p.count) {
      return _reply('Berapa transaksi yang ingin dikurangi? Pilih 1 sampai ${p.count}.', [p]);
    }
    if (replacementCost != null && replacementCost < 0) {
      return _reply('Biaya pengganti harus nol atau lebih.');
    }
    if (replacementCost != null) _costs[p.key] = replacementCost;
    _lastCount = count;
    final gross = p.savings(count, replacementCost: 0);
    final cost = _costs[p.key];
    if (cost == null) {
      return _reply(
        'Mengurangi $count transaksi ${p.name} dalam ${snapshot.period.days} hari '
        'mengurangi belanja sekitar ${formatAmount(gross)}. Berapa biaya pengganti per transaksi? Isi 0 jika tidak ada.',
        [p],
      );
    }
    final net = p.savings(count, replacementCost: cost);
    final effect = net < 0 ? 'tambahan biaya' : 'hemat bersih';
    return _reply(
      'Untuk $count transaksi ${p.name} dalam ${snapshot.period.days} hari, dengan pengganti '
      '${formatAmount(cost)} per transaksi, estimasi $effect ${formatAmount(net.abs())}.',
      [p],
    );
  }

  FinanceReply evidence() {
    _checkOwner();
    final p = _selected;
    return p == null
        ? _reply('Pilih pola belanja untuk melihat transaksinya.')
        : _reply('${p.count} transaksi ${p.name} · ${formatAmount(p.amount)}', [p]);
  }

  FinanceReply exclude() {
    _checkOwner();
    final p = _selected;
    if (p == null) return _reply('Pilih pola yang ingin dilewati.');
    _excluded.add(p.key);
    _selected = null;
    _lastCount = null;
    return _showingHabits ? habits() : savings();
  }

  /// Call after the user opts in to sending a redacted question to the provider.
  /// The question is the only payload. Evidence, totals and prior turns stay local.
  Future<FinanceReply> ask(String question, {required bool aiConsent, ClassifyQuestion? classify}) async {
    _checkOwner();
    if (!aiConsent) {
      return _reply('Aktifkan pertanyaan AI atau pilih pertanyaan yang tersedia.');
    }
    final raw = question.trim();
    if (raw.isEmpty || raw.length > 500) {
      return _reply('Tulis pertanyaan sepanjang 1–500 karakter.');
    }
    final targets = <String, SpendingPattern>{};
    final aliases = <String, String>{};
    final names = <String, Set<ChatGroup>>{};
    for (final p in [...snapshot.patterns, ...snapshot.impacts.map((i) => i.pattern)]) {
      if (p.count == 0) continue;
      final name = p.name.toLowerCase();
      names.putIfAbsent(name, () => {}).add(p.key);
      if (aliases.containsKey(name)) continue;
      final token = '[p${aliases.length + 1}]';
      aliases[name] = token;
      targets[token] = p;
    }
    final literals = {
      ...aliases.keys,
      ...privateNames.map((s) => s.trim().toLowerCase()),
    }.where((s) => s.isNotEmpty).toList()..sort((a, b) => b.length.compareTo(a.length));
    var text = raw.replaceAll(RegExp(r'\[p\d+\]', caseSensitive: false), '[teks]');
    if (literals.isNotEmpty) {
      final pattern = RegExp(literals.map(RegExp.escape).join('|'), caseSensitive: false);
      text = text.replaceAllMapped(pattern, (m) {
        final name = m[0]!.toLowerCase();
        return names[name]?.length == 1 ? aliases[name]! : '[nama]';
      });
    }
    text = redact(text, const []);
    try {
      final cmd = classify != null
          ? await classify(text)
          : Map<String, dynamic>.from(
              (await supabase.functions
                          .invoke('finance-chat', body: {'text': text})
                          .timeout(const Duration(seconds: 20)))
                      .data
                  as Map,
            );
      _checkOwner();
      if (cmd['action'] == 'clarify') {
        return _reply('Pilih peluang hemat, kebiasaan, simulasi, atau transaksi pendukung.');
      }
      final target = cmd['target'];
      if (target != '') {
        if (target is! String || !text.contains(target) || !targets.containsKey(target)) {
          return _reply('Pilih pola belanja yang dimaksud.');
        }
        final p = targets[target]!;
        if (_selected?.key != p.key) select(p);
      }
      final count = cmd['count'], rupiah = cmd['rupiah'];
      return switch (cmd['action']) {
        'savings' => savings(),
        'habits' => habits(),
        'evidence' => evidence(),
        'exclude' => exclude(),
        'simulate'
            when count is int &&
                count >= -1 &&
                count <= 10000 &&
                rupiah is int &&
                rupiah >= -1 &&
                rupiah <= 1000000000 =>
          simulate(
            count: count < 0 ? null : count,
            replacementCost: rupiah < 0 ? null : rupiah * 100,
            perWeek: cmd['unit'] == 'week',
          ),
        _ => _reply('Pilih peluang hemat, kebiasaan, simulasi, atau transaksi pendukung.'),
      };
    } catch (_) {
      _checkOwner();
      return (
        text: 'Pertanyaan AI belum dapat diproses. Coba lagi atau pilih pertanyaan yang tersedia.',
        choices: <SpendingPattern>[],
        retryable: true,
      );
    }
  }
}
