import 'dart:async';
import 'dart:convert';

import 'db.dart';

/// Sends [request] (question, facts and history, see FinanceChatSession.ask) to the provider.
Future<Map<String, dynamic>> classifyFinanceQuestion(
  Map<String, Object?> request, {
  void Function()? onReading,
  Future<void>? abortSignal,
}) async {
  final abort = Completer<void>();
  // Writing a reply takes longer than classifying; the server gives up after 25 s.
  final timer = Timer(const Duration(seconds: 30), abort.complete);
  try {
    final reply = await supabase.functions.invoke(
      'finance-chat',
      headers: {'Accept': 'text/event-stream'},
      body: request,
      abortSignal: abortSignal == null ? abort.future : Future.any([abort.future, abortSignal]),
    );
    final data = reply.data;
    // The currently deployed version can still return a JSON command.
    if (data is Map) return Map<String, dynamic>.from(data);
    if (data is! Stream<List<int>>) throw const FormatException('Expected finance chat events');
    return await readFinanceChatCommand(data, onReading: onReading);
  } finally {
    timer.cancel();
    if (!abort.isCompleted) abort.complete();
  }
}

Future<Map<String, dynamic>> readFinanceChatCommand(Stream<List<int>> bytes, {void Function()? onReading}) async {
  String? event;
  final data = <String>[];
  await for (final line in bytes.transform(utf8.decoder).transform(const LineSplitter())) {
    if (line.isEmpty) {
      switch (event) {
        case 'status':
          if ((jsonDecode(data.join('\n')) as Map)['stage'] == 'reading') onReading?.call();
        case 'command':
          return Map<String, dynamic>.from(jsonDecode(data.join('\n')) as Map);
        case 'error':
          throw const FormatException('Finance chat returned an error');
      }
      event = null;
      data.clear();
    } else if (line.startsWith('event:')) {
      event = line.substring(6).trimLeft();
    } else if (line.startsWith('data:')) {
      data.add(line.substring(5).trimLeft());
    }
  }
  throw const FormatException('Finance chat stream ended before a command');
}
