import 'dart:async';

import 'package:flutter/material.dart';
import 'package:intl/intl.dart';

import '../finance_chat.dart';
import '../finance_chat_session.dart';
import '../money.dart';
import '../theme.dart';
import '../ui.dart';

const _savings = 'Di mana aku bisa hemat?';
const _habits = 'Kebiasaan mana yang membebani anggaranku?';

class FinanceChatPage extends StatefulWidget {
  const FinanceChatPage({super.key, required this.period, required this.scope, required this.open, this.sessionEnded});
  final ChatPeriod period;
  final String scope;
  final Future<FinanceChatSession> Function() open;
  final Stream<void>? sessionEnded;

  @override
  State<FinanceChatPage> createState() => _FinanceChatPageState();
}

class _FinanceChatPageState extends State<FinanceChatPage> {
  final _draft = TextEditingController();
  final _turns = <({String question, FinanceReply reply})>[];
  final _latest = GlobalKey();
  FinanceChatSession? _session;
  StreamSubscription<void>? _auth;
  Completer<void>? _abort;
  bool _loadFailed = false, _busy = false, _consent = false, _ended = false;
  String? _error;
  String? _pendingQuestion;
  bool _reading = false;

  @override
  void initState() {
    super.initState();
    _auth = widget.sessionEnded?.listen((_) {
      if (!mounted || _ended) return;
      final route = ModalRoute.of(context);
      _abort?.complete();
      _abort = null;
      setState(() {
        _ended = true;
        _session = null;
        _turns.clear();
        _pendingQuestion = null;
        _draft.clear();
      });
      if (route?.isActive == true) {
        final nav = Navigator.of(context);
        nav.popUntil((r) => r == route);
        if (nav.canPop()) nav.pop();
      }
    });
    _load();
  }

  Future<void> _load() async {
    setState(() => _loadFailed = false);
    try {
      final session = await widget.open();
      if (mounted && !_ended) setState(() => _session = session);
    } catch (_) {
      if (mounted && !_ended) setState(() => _loadFailed = true);
    }
  }

  @override
  void dispose() {
    _auth?.cancel();
    _abort?.complete();
    _draft.dispose();
    super.dispose();
  }

  void _append(String question, FinanceReply reply) {
    FocusScope.of(context).unfocus();
    _session?.remember(question, reply);
    setState(() {
      _error = null;
      _pendingQuestion = null;
      _turns.add((question: question, reply: reply));
    });
    _scrollToLatest();
  }

  void _scrollToLatest() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final anchor = _latest.currentContext;
      if (mounted && anchor != null) {
        Scrollable.ensureVisible(anchor, duration: motion(context, const Duration(milliseconds: 180)));
      }
    });
  }

  void _start(bool savings) {
    haptic(Haptic.click);
    _append(savings ? _savings : _habits, savings ? _session!.savings() : _session!.habits());
  }

  Future<void> _send() async {
    final question = _draft.text.trim();
    if (_busy || question.isEmpty || _session == null) return;
    haptic(Haptic.click);
    FocusScope.of(context).unfocus();
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      if (!_consent) {
        final yes = await showDialog<bool>(
          context: context,
          builder: (ctx) => AlertDialog(
            title: const Text('Kirim pertanyaan ke AI?'),
            content: const Text(
              'Pertanyaanmu, 3 percakapan terakhir, dan data periode ini (kategori, tempat belanja, akun, anggaran, '
              'pemasukan, serta catatan transaksi terbesar) dikirim ke Coarena atau Gemini untuk menyusun jawaban. '
              'Penyedia dapat menyimpan teks tersebut. Izin berlaku selama chat ini.',
            ),
            actions: [
              TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Batal')),
              FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Kirim')),
            ],
          ),
        );
        if (yes != true || !mounted || _ended) return;
        setState(() => _consent = true);
      }
      final abort = _abort = Completer<void>();
      setState(() {
        _pendingQuestion = question;
        _reading = false;
      });
      _scrollToLatest();
      final reply = await _session!.ask(
        question,
        aiConsent: true,
        abortSignal: abort.future,
        onReading: () {
          if (mounted && !_ended) setState(() => _reading = true);
        },
      );
      if (!mounted || _ended) return;
      if (reply.retryable) {
        setState(() => _error = reply.text);
      } else {
        _draft.clear();
        _append(question, reply);
      }
    } catch (_) {
      if (mounted && !_ended) setState(() => _error = 'Gagal mengirim pertanyaan. Coba lagi.');
    } finally {
      _abort = null;
      if (mounted && !_ended) {
        setState(() {
          _pendingQuestion = null;
          _busy = false;
        });
      }
    }
  }

  Future<void> _act(List<SpendingPattern> patterns, String action) async {
    haptic(Haptic.tick);
    final p = patterns.length == 1
        ? patterns.first
        : await chooseOne<SpendingPattern>(context, 'Pilih pola belanja', [
            for (final p in patterns) (p, p.name, formatAmount(p.amount)),
          ], null);
    if (p == null || !mounted || _ended) return;
    final session = _session!;
    session.select(p);
    if (action == 'records') {
      await showRecordsSheet(
        context,
        title: p.name,
        summary: session.evidence().text,
        rows: p.evidence,
        emptyText: 'Belum ada transaksi.',
      );
    } else if (action == 'simulate') {
      final inputs = await showModalBottomSheet<({int count, int cost})>(
        context: context,
        isScrollControlled: true,
        useSafeArea: true,
        builder: (_) => _Simulation(pattern: p, count: session.simulationCount(p), cost: session.replacementCost(p)),
      );
      if (inputs != null && mounted && !_ended) {
        _append(
          'Kurangi ${inputs.count} transaksi ${p.name}',
          session.simulate(count: inputs.count, replacementCost: inputs.cost),
        );
      }
    } else {
      _append('Lewati ${p.name}', session.exclude());
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = AppColors.of(context);
    final first = widget.period.start, end = widget.period.end;
    final last = DateTime(end.year, end.month, end.day - 1);
    final dates =
        '${DateFormat(first.month == last.month ? 'd' : 'd MMM', 'id_ID').format(first)}–${DateFormat('d MMM yyyy', 'id_ID').format(last)}';
    return Scaffold(
      appBar: AppBar(title: const Text('Tanya Kasflow'), centerTitle: false),
      body: SafeArea(
        top: false,
        child: _session == null
            ? Center(
                child: _loadFailed
                    ? Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          const Text('Laporan belum bisa dibuka.'),
                          TextButton(onPressed: _load, child: const Text('Coba lagi')),
                        ],
                      )
                    : const CircularProgressIndicator(semanticsLabel: 'Memuat laporan'),
              )
            : Column(
                children: [
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.fromLTRB(AppSpace.page, 0, AppSpace.page, 12),
                    child: Text('$dates · ${widget.scope}', style: AppText.label.copyWith(color: c.inkMuted)),
                  ),
                  const Divider(height: 1),
                  Expanded(
                    child: SingleChildScrollView(
                      keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
                      padding: const EdgeInsets.all(AppSpace.page),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          if (_turns.isEmpty && _pendingQuestion == null) ...[
                            const SizedBox(height: 12),
                            Text('Telusuri pengeluaranmu', style: AppText.title),
                            const SizedBox(height: 6),
                            Text(
                              'Pilih pertanyaan di bawah, yang jalan bahkan saat offline, atau tanya bebas soal belanjamu.',
                              style: AppText.body.copyWith(color: c.inkMuted),
                            ),
                            const SizedBox(height: AppSpace.section),
                            _Prompt(
                              text: _savings,
                              icon: Icons.savings_outlined,
                              primary: true,
                              preview: _session!.snapshot.opportunities().firstOrNull,
                              onTap: _busy ? null : () => _start(true),
                            ),
                            const SizedBox(height: AppSpace.gap),
                            _Prompt(
                              text: _habits,
                              icon: Icons.receipt_long_outlined,
                              primary: false,
                              onTap: _busy ? null : () => _start(false),
                            ),
                          ],
                          for (final (i, turn) in _turns.indexed)
                            Padding(
                              key: i == _turns.length - 1 && _pendingQuestion == null ? _latest : null,
                              padding: const EdgeInsets.only(bottom: AppSpace.section),
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  _QuestionBubble(turn.question),
                                  const SizedBox(height: 16),
                                  for (final part in turn.reply.text.split('\n'))
                                    if (part.trim().isNotEmpty)
                                      Padding(
                                        padding: const EdgeInsets.only(bottom: 8),
                                        child: Text(part.trim(), style: AppText.body),
                                      ),
                                  if (turn.reply.choices.isNotEmpty && i == _turns.length - 1)
                                    Wrap(
                                      spacing: 8,
                                      children: [
                                        TextButton.icon(
                                          onPressed: _busy ? null : () => _act(turn.reply.choices, 'records'),
                                          icon: const Icon(Icons.receipt_long_outlined, size: 18),
                                          label: const Text('Lihat transaksi'),
                                        ),
                                        TextButton.icon(
                                          onPressed: _busy ? null : () => _act(turn.reply.choices, 'simulate'),
                                          icon: const Icon(Icons.tune, size: 18),
                                          label: const Text('Simulasi'),
                                        ),
                                        TextButton(
                                          onPressed: _busy ? null : () => _act(turn.reply.choices, 'exclude'),
                                          child: const Text('Cari yang lain'),
                                        ),
                                      ],
                                    ),
                                  if (turn.reply.suggestions.isNotEmpty && i == _turns.length - 1) ...[
                                    const SizedBox(height: 8),
                                    Wrap(
                                      spacing: AppSpace.tight,
                                      runSpacing: AppSpace.tight,
                                      children: [
                                        for (final s in turn.reply.suggestions)
                                          ActionChip(
                                            label: Text(s),
                                            onPressed: _busy
                                                ? null
                                                : () {
                                                    _draft.text = s;
                                                    _send();
                                                  },
                                          ),
                                      ],
                                    ),
                                  ],
                                ],
                              ),
                            ),
                          if (_pendingQuestion case final question?)
                            Column(
                              key: _latest,
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                _QuestionBubble(question),
                                const SizedBox(height: 16),
                                Semantics(
                                  liveRegion: true,
                                  child: Text(
                                    _reading ? 'Memahami pertanyaanmu…' : 'Menghubungi Kasflow…',
                                    style: AppText.label.copyWith(color: c.inkMuted),
                                  ),
                                ),
                              ],
                            ),
                        ],
                      ),
                    ),
                  ),
                  if (_error != null)
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: AppSpace.page),
                      child: Semantics(
                        liveRegion: true,
                        child: Text(_error!, style: AppText.label.copyWith(color: c.alert)),
                      ),
                    ),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(12, 8, 12, 12),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.end,
                      children: [
                        if (_turns.isNotEmpty)
                          IconButton(
                            tooltip: 'Pertanyaan offline',
                            icon: const Icon(Icons.forum_outlined),
                            onPressed: _busy
                                ? null
                                : () async {
                                    final savings = await chooseOne<bool>(context, 'Pertanyaan offline', const [
                                      (true, _savings, null),
                                      (false, _habits, null),
                                    ], null);
                                    if (savings != null && mounted && !_ended) _start(savings);
                                  },
                          ),
                        Expanded(
                          child: TextField(
                            controller: _draft,
                            readOnly: _busy,
                            minLines: 1,
                            maxLines: 3,
                            maxLength: 500,
                            decoration: const InputDecoration(hintText: 'Tulis pertanyaan…', counterText: ''),
                            textInputAction: TextInputAction.send,
                            onSubmitted: (_) => _send(),
                          ),
                        ),
                        const SizedBox(width: 8),
                        ValueListenableBuilder(
                          valueListenable: _draft,
                          builder: (_, value, _) => IconButton.filled(
                            tooltip: 'Kirim pertanyaan',
                            onPressed: _busy || value.text.trim().isEmpty ? null : _send,
                            constraints: const BoxConstraints.tightFor(width: 48, height: 48),
                            icon: const Icon(Icons.arrow_upward),
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
      ),
    );
  }
}

class _QuestionBubble extends StatelessWidget {
  const _QuestionBubble(this.text);
  final String text;

  @override
  Widget build(BuildContext context) {
    final c = AppColors.of(context);
    return Align(
      alignment: Alignment.centerRight,
      child: Container(
        margin: const EdgeInsets.only(left: 32),
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
        decoration: BoxDecoration(color: c.primarySoft, borderRadius: BorderRadius.circular(AppRadius.input)),
        child: Text(text, style: AppText.bodyStrong.copyWith(color: c.onPrimarySoft)),
      ),
    );
  }
}

class _Prompt extends StatelessWidget {
  const _Prompt({required this.text, required this.icon, required this.primary, required this.onTap, this.preview});
  final SavingOption? preview;
  final String text;
  final IconData icon;
  final bool primary;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final c = AppColors.of(context);
    final ink = primary ? c.onHero : c.ink;
    return Material(
      color: primary ? c.hero : c.surface,
      borderRadius: BorderRadius.circular(AppRadius.card),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.all(AppSpace.section),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Icon(icon, color: ink),
                  const SizedBox(width: 16),
                  Expanded(
                    child: Text(text, style: AppText.heading.copyWith(color: ink)),
                  ),
                  const SizedBox(width: 8),
                  Icon(Icons.arrow_forward, size: 20, color: ink),
                ],
              ),
              if (preview case final option?) ...[
                const SizedBox(height: AppSpace.section),
                Text(formatAmount(option.gross), style: AppText.amountLg.copyWith(color: ink)),
                const SizedBox(height: 4),
                Text(
                  'Potensi pengurangan belanja ${option.pattern.name} sebelum biaya pengganti.',
                  style: AppText.label.copyWith(color: c.onHeroMuted),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

class _Simulation extends StatefulWidget {
  const _Simulation({required this.pattern, required this.count, required this.cost});
  final SpendingPattern pattern;
  final int count;
  final int? cost;
  @override
  State<_Simulation> createState() => _SimulationState();
}

class _SimulationState extends State<_Simulation> {
  late final _count = TextEditingController(text: widget.count.toString());
  late final _cost = TextEditingController(
    text: widget.cost == null ? '' : NumberFormat.decimalPattern('id_ID').format(widget.cost! / 100),
  );
  final _countFocus = FocusNode(), _costFocus = FocusNode();
  @override
  void initState() {
    super.initState();
    _cost.addListener(_updateEstimate);
  }

  void _updateEstimate() => setState(() {});

  @override
  void dispose() {
    _cost.removeListener(_updateEstimate);
    _count.dispose();
    _cost.dispose();
    _countFocus.dispose();
    _costFocus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final p = widget.pattern, c = AppColors.of(context);
    final count = int.tryParse(_count.text.trim());
    final cost = _cost.text.length > 22
        ? null
        : _cost.text.trim() == '0'
        ? 0
        : parseAmount(_cost.text);
    final valid = count != null && count >= 1 && count <= p.count && cost != null;
    final net = valid ? p.savings(count, replacementCost: cost) : null;
    return FormSheet(
      title: 'Simulasi penghematan',
      action: FilledButton(
        onPressed: !valid
            ? null
            : () {
                haptic(Haptic.click);
                Navigator.pop(context, (count: count, cost: cost));
              },
        child: const Text('Gunakan simulasi'),
      ),
      children: [
        Text('${p.name} · ${p.count} transaksi', style: AppText.bodyStrong),
        FormCard(
          children: [
            FormRow(
              icon: Icons.remove_circle_outline,
              label: 'Transaksi yang dikurangi',
              focusNode: _countFocus,
              child: TextField(
                controller: _count,
                focusNode: _countFocus,
                keyboardType: TextInputType.number,
                decoration: bareField('1–${p.count}'),
                onChanged: (_) => setState(() {}),
              ),
            ),
            FormRow(
              icon: Icons.payments_outlined,
              label: 'Biaya pengganti per transaksi',
              focusNode: _costFocus,
              child: MoneyField(controller: _cost, focusNode: _costFocus),
            ),
          ],
        ),
        Text(
          net == null
              ? 'Isi 1–${p.count} transaksi dan biaya penggantinya. Isi 0 jika tidak ada biaya pengganti.'
              : 'Estimasi ${net < 0 ? "tambahan biaya" : "hemat bersih"} ${formatAmount(net.abs())}',
          style: (net == null ? AppText.label : AppText.heading).copyWith(color: net == null ? c.inkMuted : c.ink),
        ),
      ],
    );
  }
}
