import 'db.dart';
import 'finance_chat.dart';
import 'finance_chat_stream.dart';
import 'money.dart';
import 'ui.dart' show needLevelLabels;

typedef FinanceReply = ({String text, List<SpendingPattern> choices, bool retryable, List<String> suggestions});
typedef ClassifyQuestion = Future<Map<String, dynamic>> Function(Map<String, Object?> request);

/// Offered under the app's own replies until the model suggests its own follow-ups.
const starterSuggestions = [
  'Kategori apa yang paling besar?',
  'Dibanding periode sebelumnya gimana?',
  'Sisa anggaranku berapa?',
];

const _unsure =
    'Aku belum bisa menjawab itu dari catatan periode ini. Aku bisa bantu cari peluang hemat, '
    'cek anggaran yang terlampaui, atau hitung simulasi. Mau mulai dari mana?';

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
const _months = ['Jan', 'Feb', 'Mar', 'Apr', 'Mei', 'Jun', 'Jul', 'Agu', 'Sep', 'Okt', 'Nov', 'Des'];
const _budgetPeriods = {'week': 'mingguan', 'month': 'bulanan', 'year': 'tahunan'};

final _numberMention = RegExp(r'(rp\.?\s*)?(\d+(?:[.,]\d+)*)(\s*(?:ribu|rb|k|juta|jt)\b)?');
final _weeklyInput = RegExp(r'\b(?:per\s+minggu|seminggu|tiap\s+minggu|setiap\s+minggu)\b');
final _replacementContext = RegExp(r'gant|biaya|ongkos|modal|bayar|masak|bekal|seduh|gratis');
final _free = RegExp(r'\b(?:gratis|nol|tanpa\s+(?:biaya|pengganti))\b');
final _standaloneCost = RegExp(r'^(?:rp\s*)?(\d[\d.,]*(?:\s*(?:ribu|juta|rb|jt|k))?)\s*\??$');
final _token = RegExp(r'\[p\d+\]');
final _placeholder = RegExp(r'\{(n\d+)(?:=[^{}]*)?\}');

int? _parseCost(String? amount) {
  if (amount == null || amount.length > 20) return null;
  if (amount == '0') return 0;
  final cost = parseAmount(amount);
  return cost != null && cost <= 100000000000 ? cost : null;
}

/// Numbers the question itself states. Plain integers and number words may be purchase counts;
/// anything readable as rupiah may be a replacement cost, in minor units.
({Set<int> counts, Set<int> costs}) _statedNumbers(String text) {
  final words = text.toLowerCase().replaceAll(RegExp(r'\[[^\]]*\]'), ' ');
  final counts = <int>{}, costs = <int>{if (_free.hasMatch(words)) 0};
  for (final m in _numberMention.allMatches(words)) {
    if (m[1] == null && m[3] == null && !m[2]!.contains(RegExp('[.,]'))) {
      if (int.tryParse(m[2]!) case final n?) counts.add(n);
    }
    if (_parseCost(m[0]!.trim()) case final cost?) costs.add(cost);
  }
  for (final MapEntry(:key, :value) in _countWords.entries) {
    if (RegExp('\\b$key\\b').hasMatch(words)) counts.add(value);
  }
  return (counts: counts, costs: costs);
}

String _day(DateTime d) => '${d.day} ${_months[d.month - 1]} ${d.year}';
String _range(DateTime start, DateTime end) => '${_day(start)}–${_day(DateTime(end.year, end.month, end.day - 1))}';

/// Create one per open chat. The caller discards the session on logout or a filter change.
class FinanceChatSession {
  FinanceChatSession(this.snapshot);
  final FinanceSnapshot snapshot;
  final _excluded = <ChatGroup>{};
  final _costs = <ChatGroup, int>{};
  final _history = <({String question, String answer})>[];
  List<SpendingPattern> _lastChoices = const [];
  SpendingPattern? _selected;
  int? _lastCount;
  bool _showingHabits = false;
  String? _owner;

  static Future<FinanceChatSession> open(ChatPeriod period, {String? accountId, String? labelId}) async {
    final owner = currentUserId;
    if (owner == null) throw StateError('Sign-in required');
    final data = await loadFinanceChat(period, accountId: accountId, labelId: labelId);
    if (owner != currentUserId) throw StateError('Session changed');
    return FinanceChatSession(data).._owner = owner;
  }

  void _checkOwner() {
    if (_owner != null && currentUserId != _owner) {
      throw StateError('Session changed');
    }
  }

  FinanceReply _reply(String text, [List<SpendingPattern> choices = const []]) => (
    text: text,
    choices: choices,
    retryable: false,
    suggestions: [
      for (final s in starterSuggestions)
        if (!_history.any((t) => t.question == s)) s,
    ],
  );

  int get _days => snapshot.period.days;
  bool get _awaitingCost => _selected != null && _lastCount != null && replacementCost(_selected!) == null;
  List<SpendingPattern> get _largest =>
      (snapshot.patterns.where((p) => p.count > 0 && !_excluded.contains(p.key)).toList()
            ..sort((a, b) => b.amount.compareTo(a.amount)))
          .take(3)
          .toList();

  int simulationCount(SpendingPattern p) =>
      (identical(p, _selected) ? _lastCount : null) ?? (p.previousCount > 0 ? p.extraPurchases.clamp(1, p.count) : 1);
  int? replacementCost(SpendingPattern p) => _costs[p.key];

  /// Call for every turn shown, so typed follow-ups can refer back to it.
  void remember(String question, FinanceReply reply) {
    _history.add((question: question, answer: reply.text));
    if (_history.length > 3) _history.removeAt(0);
    _lastChoices = reply.choices;
  }

  void select(SpendingPattern pattern) {
    _checkOwner();
    if (!identical(pattern, _selected)) _lastCount = null;
    _selected = pattern;
  }

  void _focus(SpendingPattern? p) {
    if (p != null && _selected?.key != p.key) select(p);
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
            ? 'Aku belum menemukan belanja yang naik dibanding $_days hari sebelumnya, '
                  'jadi belum ada pembanding yang cukup untuk saran hemat.'
            : '${target.name} tidak lebih sering dari $_days hari sebelumnya, jadi aku belum bisa menyarankan '
                  'pengurangan. Kalau mau, coba hitung sendiri lewat Simulasi.',
        [?target],
      );
    }
    select(options.first.pattern);
    return _reply(
      [
        options.length == 1
            ? 'Ini yang paling bisa dikurangi dibanding $_days hari sebelumnya:'
            : 'Ada ${options.length} belanja yang naik dibanding $_days hari sebelumnya:',
        for (final o in options)
          '${o.pattern.name}: ${o.pattern.count} kali, ${formatAmount(o.pattern.amount)}. '
              'Sebelumnya ${o.pattern.previousCount} kali. Kalau kembali ke ${o.pattern.previousCount} kali, '
              '${o.net == null ? 'belanjamu turun sekitar ${formatAmount(o.gross)}' : 'kamu hemat bersih sekitar ${formatAmount(o.net!)} dengan pengganti ${formatAmount(o.replacementCost!)} per kali'}.',
        if (options.any((o) => o.net == null))
          'Hitungan ini belum dikurangi biaya pengganti, misalnya masak sendiri. Ketuk Simulasi untuk mencobanya.',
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
            ? 'Kabar baik: belum ditemukan belanja berulang yang membuat anggaran terlampaui.'
            : 'Untuk ${target.name}, belum ditemukan transaksi berulang di anggaran yang terlampaui.',
      );
    }
    select(hits.first.pattern);
    return _reply(
      [
        for (final i in hits)
          'Anggaran ${i.budget} sudah lewat ${formatAmount(i.spent - i.limit)} sejak ${_day(i.start)} '
              '(terpakai ${formatAmount(i.spent)} dari ${formatAmount(i.limit)}). '
              '${i.pattern.name} menyumbang ${i.pattern.count} transaksi senilai ${formatAmount(i.pattern.amount)}.',
      ].join('\n'),
      [for (final i in hits) i.pattern],
    );
  }

  FinanceReply simulate({int? count, int? replacementCost, bool perWeek = false}) {
    _checkOwner();
    final p = _selected;
    if (p == null) {
      return _reply('Pola belanja mana yang mau disimulasikan?', _largest);
    }
    if (perWeek && count != null) {
      count = (count * _days / 7).round();
    }
    count ??= _lastCount ?? (p.previousCount > 0 ? p.extraPurchases : 0);
    if (count <= 0 || count > p.count) {
      return _reply('Berapa kali yang mau dikurangi? Pilih 1 sampai ${p.count}.', [p]);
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
        'Kalau ${p.name} dikurangi $count kali, belanjamu turun sekitar ${formatAmount(gross)} dalam $_days hari. '
        'Biasanya ada biaya penggantinya, misalnya masak sendiri. Berapa per kali? Tulis 0 kalau tidak ada.',
        [p],
      );
    }
    final net = p.savings(count, replacementCost: cost);
    return _reply(
      'Kalau ${p.name} dikurangi $count kali dengan pengganti ${formatAmount(cost)} per kali, '
      '${net < 0 ? 'kamu malah keluar ${formatAmount(-net)} lebih banyak' : 'kamu hemat bersih ${formatAmount(net)}'} '
      'dalam $_days hari.',
      [p],
    );
  }

  FinanceReply evidence() {
    _checkOwner();
    final p = _selected;
    return p == null
        ? _reply('Transaksi pola belanja yang mana?', _largest)
        : _reply('${p.count} transaksi ${p.name} · ${formatAmount(p.amount)}', [p]);
  }

  FinanceReply exclude() {
    _checkOwner();
    final p = _selected;
    if (p == null) return _reply('Pola mana yang mau dilewati?', _largest);
    _excluded.add(p.key);
    _selected = null;
    _lastCount = null;
    return _showingHabits ? habits() : savings();
  }

  /// A model target counts only when the question names it or it was just on screen.
  SpendingPattern? _grounded(Object? target, _Wire wire, String question) {
    final p = target is String ? wire.tokens[target] : null;
    if (p == null) return null;
    final named =
        wire.mentioned(question).contains(p) ||
        (p.key.merchant.isEmpty && question.toLowerCase().contains(p.name.toLowerCase()));
    return named || _lastChoices.any((c) => c.key == p.key) || _selected?.key == p.key ? p : null;
  }

  /// Call after the user opts in to sending their question to the provider, with the period's
  /// facts from [_Wire] and the last turns.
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
    if (_awaitingCost) {
      final parsed = _parseCost(_standaloneCost.firstMatch(raw.toLowerCase())?[1]);
      if (parsed != null) return simulate(replacementCost: parsed);
    }
    final wire = _Wire(this);
    final request = <String, Object?>{
      'text': raw,
      'has_selection': _selected != null,
      'facts': wire.facts,
      'history': [
        for (final t in _history) ...[
          {'role': 'user', 'text': t.question},
          {'role': 'assistant', 'text': t.answer},
        ],
      ],
    };
    try {
      final cmd = classify != null
          ? await classify(request)
          : await classifyFinanceQuestion(request, onReading: onReading, abortSignal: abortSignal);
      _checkOwner();
      final written = wire.render(cmd['reply']);
      final suggestions = wire.suggestions(cmd['suggestions']);
      final p = _grounded(cmd['target'], wire, raw);
      FinanceReply withModel(FinanceReply local, {bool useText = true}) => (
        text: useText ? written ?? local.text : local.text,
        choices: local.choices,
        retryable: false,
        suggestions: suggestions.isEmpty ? local.suggestions : suggestions,
      );
      switch (cmd['action']) {
        case 'simulate':
          _focus(p);
          final lower = raw.toLowerCase(), stated = _statedNumbers(wire.unnamed(raw));
          final count = cmd['count'], rupiah = cmd['rupiah'];
          final grounded = count is int && count > 0 && stated.counts.contains(count) ? count : null;
          final cost =
              rupiah is int &&
                  rupiah >= 0 &&
                  rupiah <= 1000000000 &&
                  (_awaitingCost || _replacementContext.hasMatch(lower)) &&
                  stated.costs.contains(rupiah * 100)
              ? rupiah * 100
              : null;
          final weekly = grounded != null && cmd['unit'] == 'week' && _weeklyInput.hasMatch(lower);
          return withModel(simulate(count: grounded, replacementCost: cost, perWeek: weekly), useText: false);
        case 'savings':
          return withModel(savings(target: p));
        case 'habits':
          return withModel(habits(target: p));
        case 'evidence':
          _focus(p);
          return withModel(evidence(), useText: false);
        case 'exclude':
          _focus(p);
          return withModel(exclude(), useText: false);
        case 'answer' || 'clarify' when written != null:
          final mentioned = wire.mentioned(cmd['reply'] as String).take(3).toList();
          _focus(mentioned.firstOrNull);
          return withModel(_reply(written, mentioned));
        default:
          return withModel(_reply(_unsure));
      }
    } catch (_) {
      _checkOwner();
      return (
        text: 'Pertanyaan AI belum dapat diproses. Coba lagi atau pilih pertanyaan yang tersedia.',
        choices: <SpendingPattern>[],
        retryable: true,
        suggestions: <String>[],
      );
    }
  }
}

/// The provider's view of one question: the period's figures, names and largest expenses, where
/// every number is a {nN=text} placeholder. A reply may only cite those placeholders, which the
/// app renders, so it cannot state a figure the app did not compute. [pN] tokens identify
/// merchant patterns for actions.
class _Wire {
  _Wire(FinanceChatSession s) {
    final snap = s.snapshot, period = snap.period;
    for (final p in [...snap.patterns, ...snap.impacts.map((i) => i.pattern)]) {
      if (p.count == 0 || _byKey.containsKey(p.key)) continue;
      final t = '[p${tokens.length + 1}]';
      _byKey[p.key] = t;
      tokens[t] = p;
      readable.add(p.name);
    }
    String rp(int minor) => _v(formatAmount(minor));
    String pct(int part, int whole) => _v('${(part * 100 / whole).round()}%');
    String change(int now, int before) {
      if (before == 0) return now == 0 ? '' : ' Pembanding belum ada catatan.';
      if (now == before) return ' Sama dengan pembanding.';
      return ' ${now > before ? 'Naik' : 'Turun'} ${rp((now - before).abs())} (${pct((now - before).abs(), before)}).';
    }

    final total = snap.categories.fold(0, (sum, c) => sum + c.amount);
    final before = snap.categories.fold(0, (sum, c) => sum + c.previousAmount);
    final count = snap.categories.fold(0, (sum, c) => sum + c.count);
    _lines.add(
      'Periode ini: ${_v(_range(period.start, period.end))} (${_v('${period.days} hari')}). '
      'Pembanding: ${_v(_range(period.previousStart, period.start))}, sama panjang, tepat sebelum periode ini.',
    );
    final income = 'Pemasukan: ${rp(snap.income)}; pembanding ${rp(snap.previousIncome)}.';
    _lines
      ..add(
        snap.income == 0
            ? income
            : '$income Belanja = ${pct(total, snap.income)} dari pemasukan, '
                  '${total > snap.income ? 'tekor ${rp(total - snap.income)}' : 'sisa ${rp(snap.income - total)}'}.',
      )
      ..add(
        'Total belanja: ${rp(total)} dari ${_v('$count transaksi')}, rata-rata ${rp((total / period.days).round())} per hari. '
        'Pembanding: ${rp(before)}.${change(total, before)}',
      )
      ..add('Kategori, terbesar dulu:');
    for (final c in snap.categories.take(8)) {
      readable.add(c.name);
      _lines.add(
        '- ${c.name} (${needLevelLabels[c.need]}): ${rp(c.amount)}, ${_v('${c.count} transaksi')}'
        '${total == 0 ? '' : ', ${pct(c.amount, total)} dari belanja'}; '
        'pembanding ${rp(c.previousAmount)}.${change(c.amount, c.previousAmount)}',
      );
    }
    final merchants = snap.patterns.where((p) => p.count > 0).toList()..sort((a, b) => b.amount.compareTo(a.amount));
    _lines.add('Belanja per tempat, tanpa tagihan tetap, terbesar dulu:');
    for (final p in merchants.take(8)) {
      final where = p.key.merchant.isEmpty ? 'tanpa nama tempat' : p.evidence.first['category'] ?? 'Tanpa kategori';
      _lines.add(
        '- ${_byKey[p.key]} ${p.name} ($where): ${_v('${p.count} kali')}, ${rp(p.amount)}; '
        'pembanding ${_v('${p.previousCount} kali')}, ${rp(p.previousAmount)}.',
      );
    }
    if (snap.largest.isNotEmpty) _lines.add('Transaksi terbesar periode ini:');
    for (final r in snap.largest) {
      final payee = (r['payee'] as String? ?? '').trim(), account = r['account'] as String? ?? '';
      final note = (r['note'] as String? ?? '').trim();
      final token = _byKey[(categoryId: r['category_id'] as String?, merchant: payee.toLowerCase())];
      readable.addAll([payee, account]);
      _lines.add(
        '- ${_v(_day(DateTime.parse(r['occurred_at'] as String).toLocal()))}: ${rp(r['amount'] as int)}'
        '${payee.isEmpty ? '' : ' di ${token == null ? '' : '$token '}$payee'}'
        ' (${r['category'] ?? 'Tanpa kategori'}, akun $account)${note.isEmpty ? '' : ', catatan ${_v(note)}'}.',
      );
    }
    final options = snap.opportunities(costs: s._costs, excluded: s._excluded).take(3).toList();
    _lines.add('Peluang hemat versi aplikasi, yaitu kembali ke frekuensi pembanding:');
    if (options.isEmpty) _lines.add('- Belum ada belanja yang lebih sering dari pembanding.');
    for (final o in options) {
      _lines.add(
        '- ${_byKey[o.pattern.key]} ${o.pattern.name}: kurangi ${_v('${o.pattern.extraPurchases} kali')}, '
        'belanja turun ${rp(o.gross)}'
        '${o.net == null ? ' sebelum biaya pengganti.' : ', hemat bersih ${rp(o.net!)} dengan pengganti ${rp(o.replacementCost!)} per kali.'}',
      );
    }
    _lines.add(snap.budgets.isEmpty ? 'Anggaran: belum ada.' : 'Anggaran, dihitung sejak awal periode anggarannya:');
    for (final b in snap.budgets) {
      readable.add(b.name);
      _lines.add(
        '- ${b.name} (${_budgetPeriods[b.period] ?? b.period}): terpakai ${rp(b.spent)} dari ${rp(b.limit)} '
        '(${pct(b.spent, b.limit)}), ${b.spent > b.limit ? 'lebih ${rp(b.spent - b.limit)}' : 'sisa ${rp(b.limit - b.spent)}'}.',
      );
    }
    final impacts = snap.impacts.where((i) => !s._excluded.contains(i.pattern.key)).take(3).toList();
    if (impacts.isNotEmpty) _lines.add('Belanja berulang di anggaran yang terlampaui:');
    for (final i in impacts) {
      _lines.add(
        '- ${i.budget}: ${_byKey[i.pattern.key]} ${i.pattern.name} ${_v('${i.pattern.count} transaksi')}, '
        '${rp(i.pattern.amount)}.',
      );
    }
    if (s._selected case final p? when _byKey.containsKey(p.key)) {
      final cost = s._costs[p.key];
      _lines.add(
        'Pola aktif: ${_byKey[p.key]} ${p.name}'
        '${s._lastCount == null ? '' : ', simulasi terakhir kurangi ${_v('${s._lastCount} kali')}'}'
        '${cost == null ? '' : ', pengganti ${rp(cost)} per kali'}.',
      );
    }
    final shown = [for (final c in s._lastChoices) ?_byKey[c.key]];
    if (shown.isNotEmpty) _lines.add('Pilihan di balasan terakhir, berurutan: ${shown.join(', ')}.');
  }

  /// [pN] token → pattern.
  final tokens = <String, SpendingPattern>{};

  /// Names a reply may quote even when they hold digits ("Indomaret 24").
  final readable = <String>[];
  final _byKey = <ChatGroup, String>{};
  final _values = <String, String>{};
  final _lines = <String>[];

  String get facts => _lines.join('\n');

  String _v(String text) {
    final id = 'n${_values.length + 1}';
    final value = text.replaceAll(RegExp(r'[{}\s]+'), ' ').trim();
    _values[id] = value;
    return '{$id=$value}';
  }

  /// Patterns [text] names, by token or by merchant name, in order of appearance.
  List<SpendingPattern> mentioned(String text) {
    final at = <SpendingPattern, int>{};
    for (final m in _token.allMatches(text)) {
      if (tokens[m[0]] case final p?) at.putIfAbsent(p, () => m.start);
    }
    for (final p in tokens.values.where((p) => p.key.merchant.isNotEmpty)) {
      final m = RegExp(
        '(?<![\\p{L}\\p{N}])${RegExp.escape(p.name)}(?![\\p{L}\\p{N}])',
        caseSensitive: false,
        unicode: true,
      ).firstMatch(text);
      if (m != null) at.update(p, (i) => i < m.start ? i : m.start, ifAbsent: () => m.start);
    }
    return at.keys.toList()..sort((a, b) => at[a]!.compareTo(at[b]!));
  }

  String _show(String text) => text
      .replaceAllMapped(_placeholder, (m) => _values[m[1]]!)
      .replaceAllMapped(_token, (m) => tokens[m[0]]!.name);

  bool _known(String text) =>
      _placeholder.allMatches(text).every((m) => _values.containsKey(m[1])) &&
      _token.allMatches(text).every((m) => tokens.containsKey(m[0]));

  /// The reply with figures and names filled in, or null when it states a figure or name the
  /// app did not supply.
  String? render(Object? reply) {
    if (reply is! String || reply.trim().isEmpty || reply.length > 1500) return null;
    final text = reply.trim().replaceAll(RegExp(r'rp\.?\s*(?=\{n\d)', caseSensitive: false), '');
    if (!_known(text)) return null;
    final probe = unnamed(text.replaceAll(_placeholder, ' ').replaceAll(_token, ' '));
    return RegExp(r'[\d\[\]{}]').hasMatch(probe) ? null : _show(text);
  }

  /// [text] without the names in the facts, whose digits are not figures.
  String unnamed(String text) {
    var out = text.toLowerCase();
    for (final name in readable.where((n) => n.isNotEmpty).toList()..sort((a, b) => b.length.compareTo(a.length))) {
      out = out.replaceAll(name.toLowerCase(), ' ');
    }
    return out;
  }

  /// Follow-up questions are the user's words once tapped, so they may hold digits.
  List<String> suggestions(Object? list) => [
    if (list is List)
      for (final s in list.take(3))
        if (s is String && s.trim().isNotEmpty && s.length <= 120 && _known(s))
          if (_show(s.trim()) case final shown when !shown.contains(RegExp(r'[\[\]{}]'))) shown,
  ];
}
