// ATH AI Assistant: lets Claude diagnose and fix a problem on this Windows PC.
//
// The client starts it, describes the problem, and sees every command before it runs.
// Read-only diagnostics can run on their own; anything that changes the PC waits for the
// client's click. The Claude API key lives on the ATH relay server (ai-relay/), never here.
// Each session needs a one-time code that the ATH technician gives the client.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;

const String athAiUrl = 'https://remote-ai.ath-technology.com';
const Duration _commandTimeout = Duration(minutes: 2);
const Color _athNavy = Color(0xFF283246);
const Color _athSteel = Color(0xFF5582A0);

Widget buildAthAssistantButton(BuildContext context) {
  return Padding(
    padding: const EdgeInsets.fromLTRB(20, 12, 16, 4),
    child: SizedBox(
      width: double.infinity,
      child: ElevatedButton.icon(
        style: ElevatedButton.styleFrom(
          backgroundColor: _athSteel,
          foregroundColor: Colors.white,
          padding: const EdgeInsets.symmetric(vertical: 12),
        ),
        icon: const Icon(Icons.auto_fix_high, size: 18),
        label: const Text('Assistant IA ATH'),
        onPressed: () => showAthAssistant(context),
      ),
    ),
  );
}

Future<void> showAthAssistant(BuildContext context) {
  return showDialog<void>(
    context: context,
    barrierDismissible: false,
    builder: (_) => const AthAssistantDialog(),
  );
}

enum _Kind { info, assistant, command, output, client, error, summary }

class _Entry {
  final _Kind kind;
  final String text;
  final String? detail;
  _Entry(this.kind, this.text, [this.detail]);
}

class AthAssistantDialog extends StatefulWidget {
  const AthAssistantDialog({Key? key}) : super(key: key);

  @override
  State<AthAssistantDialog> createState() => _AthAssistantDialogState();
}

class _AthAssistantDialogState extends State<AthAssistantDialog> {
  final _input = TextEditingController();
  final _code = TextEditingController();
  final _scroll = ScrollController();
  final List<_Entry> _log = [];
  bool _consent = false;
  bool _autoDiagnostics = true;
  bool _busy = false;
  bool _started = false;
  bool _finished = false;
  String? _sessionId;
  Map<String, dynamic>? _pending; // a command waiting for the client's decision
  bool _awaitingAnswer = false;
  Process? _running;

  @override
  void dispose() {
    _running?.kill();
    _input.dispose();
    _code.dispose();
    _scroll.dispose();
    super.dispose();
  }

  void _add(_Kind kind, String text, [String? detail]) {
    if (!mounted) return;
    setState(() => _log.add(_Entry(kind, text, detail)));
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_scroll.hasClients) {
        _scroll.animateTo(_scroll.position.maxScrollExtent,
            duration: const Duration(milliseconds: 200), curve: Curves.easeOut);
      }
    });
  }

  Future<Map<String, dynamic>> _post(String path, Map<String, dynamic> body) async {
    final res = await http
        .post(Uri.parse('$athAiUrl$path'),
            headers: {'content-type': 'application/json'},
            body: jsonEncode(body))
        .timeout(const Duration(minutes: 5));
    final decoded = utf8.decode(res.bodyBytes);
    if (res.statusCode != 200) {
      String detail = decoded;
      try {
        detail = (jsonDecode(decoded) as Map<String, dynamic>)['detail'].toString();
      } catch (_) {}
      if (res.statusCode == 403) {
        throw Exception('Code ATH invalide ou déjà utilisé. Demandez un nouveau code à ATH Technology.');
      }
      throw Exception('Serveur IA ${res.statusCode}: $detail');
    }
    return jsonDecode(decoded) as Map<String, dynamic>;
  }

  Future<(int, String)> _runPowerShell(String command) async {
    final process = await Process.start('powershell.exe', [
      '-NoProfile',
      '-NonInteractive',
      '-ExecutionPolicy',
      'Bypass',
      '-Command',
      '\$OutputEncoding = [Console]::OutputEncoding = [Text.Encoding]::UTF8; '
          '\$ProgressPreference = "SilentlyContinue"; $command'
    ]);
    _running = process;
    final out = StringBuffer();
    final stdoutDone = process.stdout
        .transform(const Utf8Decoder(allowMalformed: true))
        .forEach(out.write);
    final stderrDone = process.stderr
        .transform(const Utf8Decoder(allowMalformed: true))
        .forEach(out.write);
    int code;
    try {
      code = await process.exitCode.timeout(_commandTimeout);
    } on TimeoutException {
      process.kill();
      code = -1;
      out.write('\n[Arrêté après ${_commandTimeout.inMinutes} minutes]');
    }
    await Future.wait([stdoutDone, stderrDone]).timeout(const Duration(seconds: 5),
        onTimeout: () => <void>[]);
    _running = null;
    return (code, out.toString().trim());
  }

  Future<String> _systemInfo() async {
    const script = r'''
$os = Get-CimInstance Win32_OperatingSystem
$cs = Get-CimInstance Win32_ComputerSystem
$cpu = (Get-CimInstance Win32_Processor | Select-Object -First 1).Name
$disk = Get-CimInstance Win32_LogicalDisk -Filter "DeviceID='C:'"
"Computer: $($cs.Manufacturer) $($cs.Model)"
"Windows: $($os.Caption) $($os.Version) build $($os.BuildNumber)"
"CPU: $cpu"
"RAM: {0:N1} GB total, {1:N1} GB free" -f ($cs.TotalPhysicalMemory/1GB), ($os.FreePhysicalMemory/1MB)
"Disk C: {0:N1} GB free of {1:N1} GB" -f ($disk.FreeSpace/1GB), ($disk.Size/1GB)
"Up since: $($os.LastBootUpTime)"
"User: $env:USERNAME  Admin: $(([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator))"
''';
    try {
      final (_, out) = await _runPowerShell(script);
      return out;
    } catch (e) {
      return 'System info unavailable: $e';
    }
  }

  Future<void> _start() async {
    final problem = _input.text.trim();
    final code = _code.text.trim();
    if (problem.isEmpty || code.isEmpty || !_consent) return;
    _input.clear();
    setState(() {
      _started = true;
      _busy = true;
    });
    _add(_Kind.client, problem);
    _add(_Kind.info, 'Analyse de votre ordinateur...');
    try {
      final info = await _systemInfo();
      final res = await _post('/v1/sessions', {
        'problem': problem,
        'code': code,
        'sysinfo': info,
        'machine': Platform.localHostname,
      });
      _sessionId = res['session_id'] as String?;
      await _handleStep(res['step'] as Map<String, dynamic>);
    } catch (e) {
      _fail(e);
    }
  }

  void _fail(Object e) {
    final msg = '$e';
    if (msg.contains('Code ATH')) {
      _add(_Kind.error, msg.replaceFirst('Exception: ', ''));
    } else {
      _add(_Kind.error, 'Impossible de joindre l\'assistant ATH. Vérifiez votre connexion Internet ou contactez ATH Technology.', msg);
    }
    if (mounted) {
      setState(() {
        _busy = false;
        _finished = true;
      });
    }
  }

  Future<void> _handleStep(Map<String, dynamic> step) async {
    if (!mounted) return;
    final text = (step['text'] ?? '').toString().trim();
    if (text.isNotEmpty) _add(_Kind.assistant, text);
    switch (step['type']) {
      case 'command':
        final changes = step['changes_system'] == true;
        if (!changes && _autoDiagnostics) {
          await _execute(step);
        } else {
          setState(() {
            _pending = step;
            _busy = false;
          });
        }
        break;
      case 'ask':
        _add(_Kind.assistant, (step['question'] ?? '').toString());
        setState(() {
          _awaitingAnswer = true;
          _busy = false;
        });
        break;
      case 'finish':
        final fixed = step['fixed'] == true;
        _add(_Kind.summary, (step['summary'] ?? '').toString(),
            fixed ? 'Problème résolu' : 'Un technicien ATH prendra le relais si besoin');
        setState(() {
          _finished = true;
          _busy = false;
        });
        break;
      default:
        _fail('Unknown step ${step['type']}');
    }
  }

  Future<void> _execute(Map<String, dynamic> step) async {
    final command = (step['command'] ?? '').toString();
    final changes = step['changes_system'] == true;
    setState(() {
      _pending = null;
      _busy = true;
    });
    _add(_Kind.command, (step['purpose'] ?? '').toString(),
        '${changes ? 'Modification' : 'Diagnostic'}\n$command');
    try {
      final (code, out) = await _runPowerShell(command);
      _add(_Kind.output, out.isEmpty ? '(aucun résultat)' : out);
      await _send({'approved': true, 'output': out, 'exit_code': code});
    } catch (e) {
      await _send({'approved': true, 'output': 'Could not start PowerShell: $e', 'exit_code': -1});
    }
  }

  Future<void> _decline() async {
    setState(() {
      _pending = null;
      _busy = true;
    });
    _add(_Kind.client, 'Commande refusée.');
    await _send({'approved': false});
  }

  Future<void> _answer() async {
    final answer = _input.text.trim();
    if (answer.isEmpty) return;
    _input.clear();
    setState(() {
      _awaitingAnswer = false;
      _busy = true;
    });
    _add(_Kind.client, answer);
    await _send({'answer': answer});
  }

  Future<void> _send(Map<String, dynamic> body) async {
    final sid = _sessionId;
    if (sid == null || _finished) return;
    try {
      final res = await _post('/v1/sessions/$sid/result', body);
      await _handleStep(res['step'] as Map<String, dynamic>);
    } catch (e) {
      _fail(e);
    }
  }

  Future<void> _close() async {
    _running?.kill();
    final sid = _sessionId;
    if (sid != null && !_finished) {
      unawaited(_post('/v1/sessions/$sid/stop', {}).catchError((_) => <String, dynamic>{}));
    }
    if (mounted) Navigator.of(context).pop();
  }

  Widget _entry(_Entry e) {
    final theme = Theme.of(context);
    switch (e.kind) {
      case _Kind.command:
        return Card(
          color: theme.colorScheme.surface,
          child: ListTile(
            leading: const Icon(Icons.terminal, color: _athSteel),
            title: Text(e.text),
            subtitle: SelectableText(e.detail ?? '',
                style: const TextStyle(fontFamily: 'Consolas', fontSize: 12)),
          ),
        );
      case _Kind.output:
        return Container(
          margin: const EdgeInsets.only(left: 16, bottom: 8),
          padding: const EdgeInsets.all(8),
          constraints: const BoxConstraints(maxHeight: 160),
          decoration: BoxDecoration(
              color: Colors.black.withOpacity(0.05),
              borderRadius: BorderRadius.circular(6)),
          child: SingleChildScrollView(
            child: SelectableText(e.text,
                style: const TextStyle(fontFamily: 'Consolas', fontSize: 11)),
          ),
        );
      case _Kind.client:
        return Align(
          alignment: Alignment.centerRight,
          child: Container(
            margin: const EdgeInsets.symmetric(vertical: 4),
            padding: const EdgeInsets.all(10),
            decoration: BoxDecoration(
                color: _athSteel.withOpacity(0.15),
                borderRadius: BorderRadius.circular(8)),
            child: SelectableText(e.text),
          ),
        );
      case _Kind.error:
        return ListTile(
          leading: const Icon(Icons.error_outline, color: Colors.red),
          title: Text(e.text),
          subtitle: e.detail == null ? null : Text(e.detail!, style: const TextStyle(fontSize: 11)),
        );
      case _Kind.summary:
        return Card(
          color: _athNavy,
          child: ListTile(
            leading: const Icon(Icons.task_alt, color: Colors.white),
            title: Text(e.detail ?? '', style: const TextStyle(color: Colors.white, fontWeight: FontWeight.bold)),
            subtitle: SelectableText(e.text, style: const TextStyle(color: Colors.white)),
          ),
        );
      case _Kind.info:
        return Padding(
          padding: const EdgeInsets.symmetric(vertical: 4),
          child: Text(e.text, style: theme.textTheme.bodySmall),
        );
      case _Kind.assistant:
        return Container(
          margin: const EdgeInsets.symmetric(vertical: 4),
          padding: const EdgeInsets.all(10),
          decoration: BoxDecoration(
              border: Border.all(color: _athSteel.withOpacity(0.4)),
              borderRadius: BorderRadius.circular(8)),
          child: SelectableText(e.text),
        );
    }
  }

  Widget _pendingCard(Map<String, dynamic> step) {
    final changes = step['changes_system'] == true;
    return Card(
      shape: RoundedRectangleBorder(
          side: BorderSide(color: changes ? Colors.orange : _athSteel, width: 1.5),
          borderRadius: BorderRadius.circular(8)),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
                changes
                    ? 'L\'assistant veut modifier votre ordinateur :'
                    : 'L\'assistant veut lancer un diagnostic :',
                style: const TextStyle(fontWeight: FontWeight.bold)),
            const SizedBox(height: 6),
            Text((step['purpose'] ?? '').toString()),
            const SizedBox(height: 6),
            SelectableText((step['command'] ?? '').toString(),
                style: const TextStyle(fontFamily: 'Consolas', fontSize: 12)),
            const SizedBox(height: 10),
            Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                TextButton(onPressed: _decline, child: const Text('Refuser')),
                const SizedBox(width: 8),
                ElevatedButton(
                  style: ElevatedButton.styleFrom(
                      backgroundColor: _athSteel, foregroundColor: Colors.white),
                  onPressed: () => _execute(step),
                  child: const Text('Autoriser'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _intro() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        const Text(
            'L\'assistant IA d\'ATH Technology va analyser votre ordinateur et proposer une '
            'réparation. Chaque commande s\'affiche ici avant d\'être lancée. Toute '
            'modification de votre ordinateur attend votre accord. Vous pouvez arrêter à '
            'tout moment.'),
        const SizedBox(height: 8),
        TextField(
          controller: _code,
          keyboardType: TextInputType.number,
          maxLength: 6,
          onChanged: (_) => setState(() {}),
          decoration: const InputDecoration(
            labelText: 'Code ATH (donné par votre technicien)',
            counterText: '',
          ),
        ),
        CheckboxListTile(
          contentPadding: EdgeInsets.zero,
          value: _consent,
          onChanged: (v) => setState(() => _consent = v ?? false),
          title: const Text(
              'J\'autorise l\'assistant ATH à analyser mon ordinateur et à proposer des '
              'corrections. Les résultats des commandes sont envoyés au serveur ATH.'),
        ),
        CheckboxListTile(
          contentPadding: EdgeInsets.zero,
          value: _autoDiagnostics,
          onChanged: (v) => setState(() => _autoDiagnostics = v ?? true),
          title: const Text(
              'Lancer les diagnostics (lecture seule) sans me demander à chaque fois'),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final canType = !_finished && !_busy && (!_started || _awaitingAnswer);
    return AlertDialog(
      titlePadding: EdgeInsets.zero,
      title: Container(
        padding: const EdgeInsets.fromLTRB(20, 14, 8, 14),
        color: _athNavy,
        child: Row(
          children: [
            const Icon(Icons.auto_fix_high, color: Colors.white),
            const SizedBox(width: 10),
            const Expanded(
                child: Text('Assistant IA ATH',
                    style: TextStyle(color: Colors.white, fontSize: 18))),
            IconButton(
              tooltip: _finished ? 'Fermer' : 'Arrêter',
              icon: const Icon(Icons.close, color: Colors.white),
              onPressed: _close,
            ),
          ],
        ),
      ),
      content: SizedBox(
        width: 620,
        height: 520,
        child: Column(
          children: [
            if (!_started) _intro(),
            Expanded(
              child: ListView(
                controller: _scroll,
                children: [
                  ..._log.map(_entry),
                  if (_pending != null) _pendingCard(_pending!),
                  if (_busy)
                    const Padding(
                      padding: EdgeInsets.all(12),
                      child: Center(child: CircularProgressIndicator()),
                    ),
                ],
              ),
            ),
            if (!_finished)
              Row(
                children: [
                  Expanded(
                    child: TextField(
                      controller: _input,
                      enabled: canType,
                      minLines: 1,
                      maxLines: 4,
                      decoration: InputDecoration(
                        hintText: _started
                            ? 'Votre réponse...'
                            : 'Décrivez le problème (ex : Internet ne marche plus)',
                      ),
                      onSubmitted: (_) => _started ? _answer() : _start(),
                    ),
                  ),
                  const SizedBox(width: 8),
                  ElevatedButton(
                    style: ElevatedButton.styleFrom(
                        backgroundColor: _athSteel, foregroundColor: Colors.white),
                    onPressed: canType && (_started || (_consent && _code.text.trim().isNotEmpty))
                        ? (_started ? _answer : _start)
                        : null,
                    child: Text(_started ? 'Envoyer' : 'Démarrer'),
                  ),
                ],
              ),
          ],
        ),
      ),
    );
  }
}
