import 'db.dart';
import 'finance_chat.dart';
import 'finance_chat_stream.dart';
import 'money.dart';
import 'notifications.dart' show redact;

typedef FinanceReply = ({String text, List<SpendingPattern> choices, bool retryable});
typedef ClassifyQuestion = Future<Map<String, dynamic>> Function(String text);

const _countWords = {
  'satu': 1,
  'sekali': 1,
  'dua': 2,
  'tiga': 3,
  'empat': 4,
  'lima': 5,
  'enam': 6,
  'tujuh': 7,
  'delapan': 8,
  'sembilan': 9,
  'sepuluh': 10,
  'sebelas': 11,
  'dua belas': 12,
};
final _countInput = RegExp(
  r'\bsekali\b|\b(\d+|dua belas|satu|dua|tiga|empat|lima|enam|tujuh|delapan|sembilan|sepuluh|sebelas)'
  r'\s*(?:kali|transaksi|pesanan|pembelian)\b',
  caseSensitive: false,
);
final _shortCount = RegExp(
  r'\b(?:cuma|hanya)\s+(\d+|dua belas|satu|dua|tiga|empat|lima|enam|tujuh|delapan|sembilan|sepuluh|sebelas)\s*\??$',
);
final _weeklyInput = RegExp(r'\b(?:per\s+minggu|seminggu|tiap\s+minggu|setiap\s+minggu)\b');
final _replacementInput = RegExp(
  r'\b(?:biaya\s+pengganti(?:nya)?|pengganti(?:nya)?|gantinya)\s*(?:(?:jadi|sekitar|cuma)\s+)?'
  r'(?:rp\s*)?(\d[\d.,]*(?:\s*(?:ribu|juta|rb|jt|k))?)(?![\w.,])',
);
final _standaloneCost = RegExp(r'^(?:rp\s*)?(\d[\d.,]*(?:\s*(?:ribu|juta|rb|jt|k))?)\s*\??$');

int? _parseCost(String? amount) {
  if (amount == null || amount.length > 20) return null;
  if (amount == '0') return 0;
  final cost = parseAmount(amount);
  return cost != null && cost <= 100000000000 ? cost : null;
}

({int? count, int? cost, bool weekly}) _simulationInputs(String text) {
  final words = text.toLowerCase().trim();
  final counts = _countInput.allMatches(words).map((m) => m[1] ?? 'sekali').toSet();
  final token = counts.isEmpty ? (_shortCount.firstMatch(words)?[1]) : counts.singleOrNull;
  final amount = _replacementInput.allMatches(words).map((m) => m[1]!).toSet().singleOrNull?.trim();
  return (
    count: token == null ? null : _countWords[token] ?? int.tryParse(token),
    cost: _parseCost(amount),
    weekly: _weeklyInput.hasMatch(words),
  );
}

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

  FinanceReply savings({SpendingPattern? target}) {
    _checkOwner();
    _showingHabits = false;
    final options = snapshot
        .opportunities(costs: _costs, excluded: _excluded)
        .where((o) => target == null || o.pattern.key == target.key)
        .take(3)
        .toList();
    if (options.isEmpty) {
      _selected = target;
      _lastCount = null;
      return _reply(
        target == null
            ? 'Aku belum menemukan pola yang bisa disarankan untuk dikurangi dengan pembanding yang cukup.'
            : 'Untuk ${target.name}, aku belum bisa menyarankan pengurangan dari perbandingan ini. '
                  'Kalau mau, kamu bisa mencoba hitung sendiri lewat Simulasi.',
        [?target],
      );
    }
    select(options.first.pattern);
    final period = snapshot.period;
    return _reply(
      [
        for (final o in options)
          'Kalau kamu mengurangi belanja ${o.pattern.name} sebanyak ${o.pattern.extraPurchases} kali, '
              '${o.net == null ? "pengeluaran bisa turun sekitar ${formatAmount(o.gross)} sebelum biaya pengganti" : "kamu bisa hemat sekitar ${formatAmount(o.net!)} setelah biaya pengganti ${formatAmount(o.replacementCost!)} per transaksi"}. '
              'Kamu mencatat ${o.pattern.count} kali belanja, dibanding ${o.pattern.previousCount} kali di periode sebelumnya.',
        'Dari catatan ${_dates(period.start, period.end)}, dibandingkan dengan ${_dates(period.previousStart, period.start)}.',
      ].join('\n'),
      [for (final o in options) o.pattern],
    );
  }

  FinanceReply habits({SpendingPattern? target}) {
    _checkOwner();
    _showingHabits = true;
    final hits = snapshot.impacts
        .where((i) => !_excluded.contains(i.pattern.key) && (target == null || i.pattern.key == target.key))
        .take(3)
        .toList();
    if (hits.isEmpty) {
      _selected = null;
      _lastCount = null;
      return _reply(
        target == null
            ? 'Dari catatan periode ini, belum ditemukan belanja berulang yang ikut membuat anggaran terlampaui.'
            : 'Di periode ini, aku belum menemukan biaya berulang untuk ${target.name} yang masuk anggaran terlampaui.',
      );
    }
    select(hits.first.pattern);
    return _reply(
      [
        for (final i in hits)
          'Anggaran ${i.budget} sudah lebih ${formatAmount(i.spent - i.limit)} pada ${_dates(i.start, i.end)}. '
              'Di dalamnya ada ${i.pattern.count} transaksi ${i.pattern.name} dengan total ${formatAmount(i.pattern.amount)}.',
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
      'Kalau kamu mengurangi $count transaksi ${p.name}, estimasinya $effect ${formatAmount(net.abs())} '
      'dalam ${snapshot.period.days} hari dengan pengganti ${formatAmount(cost)} tiap kali.',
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
  Future<FinanceReply> ask(
    String question, {
    required bool aiConsent,
    ClassifyQuestion? classify,
    void Function()? onReading,
    Future<void>? abortSignal,
  }) async {
    _checkOwner();
    if (!aiConsent) {
      return _reply('Aktifkan pertanyaan AI atau pilih pertanyaan yang tersedia.');
    }
    final raw = question.trim();
    if (raw.isEmpty || raw.length > 500) {
      return _reply('Tulis pertanyaan sepanjang 1–500 karakter.');
    }
    if (_selected != null && _lastCount != null && replacementCost(_selected!) == null) {
      final cost = _standaloneCost.firstMatch(raw.toLowerCase())?[1];
      final parsed = _parseCost(cost);
      if (parsed != null) return simulate(replacementCost: parsed);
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
      final pattern = RegExp(
        '(?<![\\p{L}\\p{N}])(?:${literals.map(RegExp.escape).join('|')})(?![\\p{L}\\p{N}])',
        caseSensitive: false,
        unicode: true,
      );
      text = text.replaceAllMapped(pattern, (m) {
        final name = m[0]!.toLowerCase();
        return names[name]?.length == 1 ? aliases[name]! : '[nama]';
      });
    }
    text = redact(text, const []);
    try {
      final cmd = classify != null
          ? await classify(text)
          : await classifyFinanceQuestion(
              text,
              hasSelection: _selected != null,
              onReading: onReading,
              abortSignal: abortSignal,
            );
      _checkOwner();
      if (cmd['action'] == 'clarify') {
        return _reply(
          'Aku bisa bantu mencari peluang hemat, membahas anggaran yang terlampaui, atau mencoba simulasi '
          'untuk periode di layar ini. Bagian mana yang mau kamu cek?',
        );
      }
      final target = cmd['target'];
      final mentioned = RegExp(r'\[p\d+\]').allMatches(text).map((m) => m[0]!).toSet();
      if (target is! String || mentioned.length > 1 || (target.isNotEmpty && !mentioned.contains(target))) {
        return _reply(
          'Pola belanja yang mana? Pilih satu dari hasil sebelumnya supaya aku memakai transaksi yang tepat.',
        );
      }
      final p = targets[mentioned.singleOrNull];
      if (cmd['action'] == 'simulate') {
        final inputs = _simulationInputs(text);
        final count = cmd['count'], rupiah = cmd['rupiah'], unit = cmd['unit'];
        if (count is! int ||
            count < -1 ||
            count > 10000 ||
            rupiah is! int ||
            rupiah < -1 ||
            rupiah > 1000000000 ||
            count != (inputs.count ?? -1) ||
            rupiah * 100 != (inputs.cost ?? -100) ||
            unit != (inputs.weekly && count > 0 ? 'week' : 'period')) {
          return _reply(
            'Aku belum yakin cara membaca jumlahnya. Coba tulis, misalnya, '
            '“kurangi 2 kali, biaya pengganti Rp 10.000”, atau pakai Simulasi.',
            [?(p ?? _selected)],
          );
        }
        if (p != null && _selected?.key != p.key) select(p);
        return simulate(count: inputs.count, replacementCost: inputs.cost, perWeek: inputs.weekly);
      }
      if (p != null && _selected?.key != p.key) select(p);
      return switch (cmd['action']) {
        'savings' => savings(target: p),
        'habits' => habits(target: p),
        'evidence' => evidence(),
        'exclude' => exclude(),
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
