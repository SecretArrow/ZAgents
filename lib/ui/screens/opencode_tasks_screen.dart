import 'dart:async' show unawaited;
import 'dart:io' show Directory, File;
import 'dart:typed_data' show Uint8List;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../di.dart';
import '../../l10n/app_strings.dart';
import '../../models/models.dart'
    show AppSettings, LlmEngine, ProviderPreset, newId;
import '../../services/llm_client.dart' show LlmConfig;
import '../../services/opencode_client.dart'
    show OpenCodeControlMode, OpenCodeServeClient, tryParseOpenCodeControlMode;
import '../../services/opencode_task_model.dart';
import '../../services/opencode_task_repository.dart';
import '../../services/opencode_task_runner.dart';
import '../../services/opencode_vm.dart';
import '../theme.dart';
import '../widgets/app_message.dart';

/// Journal lines shown per expanded task card.
const int _kLogLines = 30;

/// v1.57.0 — the OpenCode Serve TASKS manager (the screen behind the
/// Settings tile). Every delegated objective is one card: status chip,
/// step progress, the live delta line while a run streams, and — once
/// expanded — the journal (latest 30 lines), the artifact chips (one tap
/// copies the file out of the server VM into the app documents folder)
/// and the lifecycle actions (run/resume, stop, approve/deny, delete).
///
/// The screen OWNS nothing about execution: [OpenCodeTaskRunner] drives
/// the run against the connected `opencode serve` instance and persists
/// every step into [OpenCodeTaskRepository]; the screen only reflects
/// it. A run started here keeps going while this screen (and the app
/// process) lives — the honest-limitation note under the connection
/// card says exactly that. A disposed screen simply stops mirroring
/// [OpenCodeTaskRunner] progress; the runner finishes in the
/// background and the next open re-reads the persisted rows.
class OpenCodeTasksScreen extends ConsumerStatefulWidget {
  const OpenCodeTasksScreen({super.key});

  @override
  ConsumerState<OpenCodeTasksScreen> createState() =>
      _OpenCodeTasksScreenState();
}

class _OpenCodeTasksScreenState extends ConsumerState<OpenCodeTasksScreen> {
  /// Documents-dir sub-folder for artifacts copied out of the server VM.
  static const String _kArtifactDir = 'opencode-artifacts';

  /// The live-delta subtitle keeps one line, clipped to this length.
  static const int _kDeltaClip = 80;

  OpenCodeTaskRepository? _repository;
  List<OpenCodeTaskRecord> _tasks = const <OpenCodeTaskRecord>[];
  bool _loaded = false;

  // Connection probe state — a null [_serverVersion] with a null
  // [_probeError] and !_probeChecked means the first probe is still on.
  bool _probing = false;
  bool _probeChecked = false;
  String? _serverVersion;
  int _activeSessions = 0;
  String? _probeError;

  /// Cards the user expanded; survives reloads until the row is gone.
  final Set<String> _expanded = <String>{};

  /// Abort flag per task this screen started — the runner's shouldAbort
  /// tap reads it; the Stop button flips it to true.
  final Map<String, bool> _abortFlags = <String, bool>{};

  /// Tasks THIS screen is currently running — prevents a double start
  /// of the same task and gates the Stop button.
  final Set<String> _inFlight = <String>{};

  /// Newest streamed delta line per task id (the live subtitle).
  final Map<String, String> _liveDeltas = <String, String>{};

  @override
  void initState() {
    super.initState();
    unawaited(_boot());
  }

  /// Creates the repository, reconciles boot-interrupted runs ONCE,
  /// then loads the list and probes the connection. Every await
  /// continuation is mounted-guarded so a fast disposal can never touch
  /// a dead tree.
  Future<void> _boot() async {
    final OpenCodeTaskRepository repository =
        await OpenCodeTaskRepository.create();
    if (!mounted) return;
    _repository = repository;
    await repository.markInterruptedAtBoot();
    if (!mounted) return;
    await _reload();
    await _probe();
  }

  /// Re-reads the repository list into the in-screen copy.
  Future<void> _reload() async {
    final OpenCodeTaskRepository? repository = _repository;
    if (repository == null) return;
    final List<OpenCodeTaskRecord> tasks = await repository.list();
    if (!mounted) return;
    setState(() {
      _tasks = tasks;
      _loaded = true;
    });
  }

  /// The OpenCode endpoint this screen drives (v1.68.0): the NATIVE
  /// embedded runtime's preset when the ACTIVE provider is OpenCode
  /// Native, else the first OpenCode Serve preset, else any native preset
  /// (a native-only user still gets a working tasks screen). Its
  /// baseUrl/apiKey/model are the connection. Null when none exists; the
  /// screen then shows the setup-required card but still lists tasks.
  ProviderPreset? _servePreset() {
    final AppSettings settings = ref.read(settingsProvider);
    final bool activeNative = settings.engine == LlmEngine.opencodeNative;
    ProviderPreset? native;
    ProviderPreset? serve;
    for (final ProviderPreset preset in settings.presets) {
      if (preset.engine == LlmEngine.opencodeNative) {
        native ??= preset;
      } else if (preset.engine == LlmEngine.opencodeServe) {
        serve ??= preset;
      }
    }
    final ProviderPreset? chosen = (activeNative && native != null)
        ? native
        : (serve ?? native);
    // v1.70.0 — a fresh native preset carries no key until the first
    // install generates the serve password; substitute the runtime's
    // live password so the probe/VM paths never 401 on a zero-setup
    // install.
    if (chosen != null &&
        chosen.engine == LlmEngine.opencodeNative &&
        chosen.apiKey.trim().isEmpty) {
      final String? pw = ref.read(opencodeNativeRuntimeProvider).password;
      if (pw != null && pw.isNotEmpty) {
        return chosen.copyWith(apiKey: pw);
      }
    }
    return chosen;
  }

  /// Probes the connected server: version + active session count.
  /// Async and non-fatal by contract — a throwing probe (transport
  /// failure, non-2xx) lands in the offline branch carrying the error's
  /// class name, and the screen keeps working.
  Future<void> _probe() async {
    if (!mounted) return;
    final ProviderPreset? preset = _servePreset();
    if (preset == null || preset.baseUrl.trim().isEmpty) return;
    setState(() => _probing = true);
    final OpenCodeVmClient vm = OpenCodeVmClient();
    try {
      final OpenCodeServerInfo info = await vm.probe(
        baseUrl: preset.baseUrl,
        password: preset.apiKey,
      );
      if (!mounted) return;
      final List<String> sessions = await vm.activeSessions(
        baseUrl: preset.baseUrl,
        password: preset.apiKey,
      );
      if (!mounted) return;
      setState(() {
        _probing = false;
        _probeChecked = true;
        _serverVersion = info.version;
        _activeSessions = sessions.length;
        _probeError = null;
      });
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _probing = false;
        _probeChecked = true;
        _probeError = error.runtimeType.toString();
      });
    }
  }

  /// Refresh button: reload the task list AND re-probe the server.
  Future<void> _refreshAll() async {
    await _reload();
    await _probe();
  }

  void _snack(String message) {
    if (!mounted) return;
    showAppMessage(context, message);
  }

  void _toggleExpanded(String id) {
    setState(() {
      if (!_expanded.remove(id)) {
        _expanded.add(id);
      }
    });
  }

  /// Mirrors a runner-committed record into the in-screen list copy.
  void _onProgress(OpenCodeTaskRecord updated) {
    if (!mounted) return;
    setState(() {
      final int index = _tasks.indexWhere(
        (OpenCodeTaskRecord row) => row.id == updated.id,
      );
      if (index >= 0) {
        _tasks[index] = updated;
      }
    });
  }

  /// Keeps ONLY the newest delta line (clipped) as the card's live
  /// subtitle; a blank chunk clears it.
  void _onDelta(String taskId, String delta) {
    final String line = _liveLine(delta);
    if (!mounted) return;
    setState(() {
      if (line.isEmpty) {
        _liveDeltas.remove(taskId);
      } else {
        _liveDeltas[taskId] = line;
      }
    });
  }

  String _liveLine(String delta) {
    final List<String> lines = delta.split('\n');
    for (int i = lines.length - 1; i >= 0; i--) {
      final String line = lines[i].trim();
      if (line.isEmpty) continue;
      return line.length > _kDeltaClip ? line.substring(0, _kDeltaClip) : line;
    }
    return '';
  }

  /// The run engine: resolves the OpenCode Serve preset into an
  /// [LlmConfig], then drives one [OpenCodeTaskRunner] execution in the
  /// BACKGROUND (unawaited) — the future keeps running while this
  /// screen lives. Every continuation after an await is mounted-
  /// guarded; the finally block always releases the in-flight slot and
  /// the abort flag, even when the screen is already gone.
  void _launch(
    OpenCodeTaskRecord task, {
    OpenCodeApprovalDecision? approvalDecision,
  }) {
    final AppStrings strings = stringsOf(context);
    final ProviderPreset? preset = _servePreset();
    if (preset == null || preset.baseUrl.trim().isEmpty) {
      _snack(strings.opencodeSetupRequired);
      return;
    }
    if (preset.model.trim().isEmpty) {
      _snack(strings.opencodeChooseModelFirst);
      return;
    }
    final OpenCodeTaskRepository? repository = _repository;
    if (repository == null || _inFlight.contains(task.id)) {
      return;
    }
    final LlmConfig config = LlmConfig(
      baseUrl: preset.baseUrl,
      apiKey: preset.apiKey,
      model: preset.model,
      engine: preset.engine,
    );
    final bool needsNativeBoot = preset.engine == LlmEngine.opencodeNative;
    _inFlight.add(task.id);
    _abortFlags[task.id] = false;
    final OpenCodeTaskRunner runner = OpenCodeTaskRunner(
      client: OpenCodeServeClient(
        // v1.65.0 — the control-mode choice from Settings decides
        // whether this screen may delegate at all: an aiOnly provider
        // fails the task before any request (the guard message tells
        // the user to switch back to Full Control).
        modeReader: () =>
            tryParseOpenCodeControlMode(
              ref.read(settingsProvider).opencodeControlMode,
            ) ??
            OpenCodeControlMode.fullControl,
      ),
      repository: repository,
    );
    unawaited(() async {
      OpenCodeTaskResult? result;
      try {
        // v1.68.0 — a native task may be the FIRST thing that asks the
        // embedded runtime to run; boot it (or fail with the installer
        // hint) before the runner's first request lands.
        if (needsNativeBoot) {
          await ref.read(opencodeNativeRuntimeProvider).ensureReady();
        }
        result = await runner.run(
          task: task,
          config: config,
          onProgress: _onProgress,
          onDelta: (String delta) => _onDelta(task.id, delta),
          shouldAbort: () => _abortFlags[task.id] ?? false,
          approvalDecision: approvalDecision,
        );
      } catch (_) {
        // The runner classifies every Llm failure into a result; an
        // unexpected throw still must release the in-flight slot —
        // swallowed here on purpose, nothing else is reported.
      } finally {
        _inFlight.remove(task.id);
        _abortFlags.remove(task.id);
        _liveDeltas.remove(task.id);
      }
      if (result == null) return;
      await _reload();
      if (!mounted) return;
      _snack(_resultSnack(strings, result));
    }());
  }

  /// One-line snack for a finished run: status label + clipped summary.
  String _resultSnack(AppStrings strings, OpenCodeTaskResult result) {
    final String summary = result.summary.trim();
    final String clipped = summary.length <= 120
        ? summary
        : '${summary.substring(0, 117)}…';
    return '${_statusLabel(strings, result.status)} — $clipped';
  }

  /// The Stop button: flips the abort flag the runner polls; the runner
  /// interrupts the server session and parks the task as aborted.
  void _onStop(OpenCodeTaskRecord task) {
    _abortFlags[task.id] = true;
  }

  Future<void> _onDelete(OpenCodeTaskRecord task) async {
    final OpenCodeTaskRepository? repository = _repository;
    if (repository == null) return;
    _expanded.remove(task.id);
    await repository.remove(task.id);
    if (!mounted) return;
    await _reload();
  }

  /// Copies one artifact out of the server VM into
  /// `<documents>/opencode-artifacts/<taskId>/<basename>` (directories
  /// created recursively). Any failure surfaces as the
  /// [OpenCodeVmException] message — never a crash.
  Future<void> _saveArtifact(OpenCodeTaskRecord task, String path) async {
    final AppStrings strings = stringsOf(context);
    final ProviderPreset? preset = _servePreset();
    if (preset == null || preset.baseUrl.trim().isEmpty) {
      _snack(strings.opencodeSetupRequired);
      return;
    }
    final DocumentsDirResolver resolveDocuments = ref.read(
      documentsDirProvider,
    );
    try {
      final Uint8List bytes = await OpenCodeVmClient().readFile(
        baseUrl: preset.baseUrl,
        password: preset.apiKey,
        path: path,
      );
      final Directory documents = await resolveDocuments();
      final Directory dir = Directory(
        '${documents.path}/$_kArtifactDir/${task.id}',
      );
      await dir.create(recursive: true);
      final File file = File('${dir.path}/${_basename(path)}');
      await file.writeAsBytes(bytes);
      if (!mounted) return;
      _snack(strings.opencodeSavedTo(file.path));
    } catch (error) {
      if (!mounted) return;
      _snack(error is OpenCodeVmException ? error.message : '$error');
    }
  }

  String _basename(String path) {
    for (final String part in path.split('/').reversed) {
      if (part.trim().isNotEmpty) {
        return part.trim();
      }
    }
    return 'artifact';
  }

  /// FAB flow: objective + max-steps dialog with INLINE validation
  /// (non-empty objective, 1..64 steps), then save the pending record
  /// and immediately start the run — the dialog is already closed by
  /// then, exactly as the v1.57.0 flow prescribes.
  Future<void> _openNewTask() async {
    final AppStrings strings = stringsOf(context);
    final TextEditingController objectiveController = TextEditingController();
    final TextEditingController stepsController = TextEditingController(
      text: '8',
    );
    String? problem;
    final (String, int)? created = await showDialog<(String, int)>(
      context: context,
      builder: (BuildContext dialogContext) => StatefulBuilder(
        builder: (BuildContext dialogContext, StateSetter setDialogState) {
          void submit() {
            final String objectiveText = objectiveController.text.trim();
            final int? parsed = int.tryParse(stepsController.text.trim());
            if (objectiveText.isEmpty ||
                parsed == null ||
                parsed < 1 ||
                parsed > 64) {
              setDialogState(() => problem = strings.opencodeNewTaskInvalid);
              return;
            }
            Navigator.of(dialogContext).pop((objectiveText, parsed));
          }

          return AlertDialog(
            key: const Key('opencode-new-task-dialog'),
            title: Text(strings.opencodeNewTask),
            content: Column(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                TextField(
                  key: const Key('opencode-task-objective-field'),
                  controller: objectiveController,
                  minLines: 2,
                  maxLines: 4,
                  decoration: InputDecoration(
                    labelText: strings.opencodeObjectiveLabel,
                  ),
                ),
                const SizedBox(height: 12),
                TextField(
                  key: const Key('opencode-task-maxsteps-field'),
                  controller: stepsController,
                  keyboardType: TextInputType.number,
                  decoration: InputDecoration(
                    labelText: strings.opencodeMaxStepsLabel,
                  ),
                ),
                if (problem != null)
                  Padding(
                    padding: const EdgeInsets.only(top: 10),
                    child: Text(
                      problem!,
                      style: const TextStyle(
                        fontSize: 11.5,
                        color: Color(0xFFD0453E),
                      ),
                    ),
                  ),
              ],
            ),
            actions: <Widget>[
              TextButton(
                key: const Key('opencode-new-task-cancel'),
                onPressed: () => Navigator.of(dialogContext).pop(),
                child: Text(strings.cancel),
              ),
              FilledButton(
                key: const Key('opencode-new-task-create'),
                onPressed: submit,
                child: Text(strings.opencodeCreate),
              ),
            ],
          );
        },
      ),
    );
    objectiveController.dispose();
    stepsController.dispose();
    if (created == null) return;
    if (!mounted) return;
    await _createTask(created.$1, created.$2);
  }

  /// Persists the new pending record (conversation key `task-<id>`) and
  /// starts its first run right away.
  Future<void> _createTask(String objective, int maxSteps) async {
    final OpenCodeTaskRepository? repository = _repository;
    if (repository == null) return;
    final String id = newId();
    final DateTime now = DateTime.now();
    final OpenCodeTaskRecord record = OpenCodeTaskRecord(
      id: id,
      objective: objective,
      conversationKey: 'task-$id',
      status: OpenCodeTaskStatus.pending,
      maxSteps: maxSteps,
      createdAt: now,
      updatedAt: now,
    );
    await repository.save(record);
    if (!mounted) return;
    await _reload();
    if (!mounted) return;
    _launch(record);
  }

  @override
  Widget build(BuildContext context) {
    final AppStrings strings = stringsOf(context);
    final ZPalette palette = context.palette;
    final ProviderPreset? preset = _servePreset();
    final bool setupNeeded = preset == null || preset.baseUrl.trim().isEmpty;
    return Scaffold(
      appBar: AppBar(title: Text(strings.opencodeTasksTitle)),
      floatingActionButton: FloatingActionButton.extended(
        key: const Key('opencode-task-new-btn'),
        heroTag: 'opencode-task-new-btn',
        tooltip: strings.opencodeNewTask,
        icon: const Icon(Icons.add_rounded),
        label: Text(strings.opencodeNewTask),
        onPressed: _openNewTask,
      ),
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.fromLTRB(16, 16, 16, 96),
          children: <Widget>[
            if (setupNeeded)
              _setupCard(strings, palette)
            else
              _connectionCard(strings, palette),
            Text(
              strings.opencodeLimitationNote,
              style: TextStyle(
                fontSize: 11.5,
                color: palette.muted,
                height: 1.35,
              ),
            ),
            const SizedBox(height: 16),
            if (!_loaded)
              const Padding(
                padding: EdgeInsets.only(top: 24),
                child: Center(
                  child: SizedBox(
                    width: 20,
                    height: 20,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  ),
                ),
              )
            else if (_tasks.isEmpty)
              _emptyCard(strings, palette)
            else
              for (final OpenCodeTaskRecord task in _tasks)
                _TaskCard(
                  key: Key('opencode-task-card-${task.id}'),
                  task: task,
                  expanded: _expanded.contains(task.id),
                  liveDelta: _liveDeltas[task.id],
                  runningHere: _inFlight.contains(task.id),
                  onToggle: () => _toggleExpanded(task.id),
                  onRun: () => _launch(task),
                  onStop: () => _onStop(task),
                  onApprove: () => _launch(
                    task,
                    approvalDecision: OpenCodeApprovalDecision.approved,
                  ),
                  onDeny: () => _launch(
                    task,
                    approvalDecision: OpenCodeApprovalDecision.denied,
                  ),
                  onDelete: () => _onDelete(task),
                  onSaveArtifact: (String path) => _saveArtifact(task, path),
                ),
          ],
        ),
      ),
    );
  }

  /// Setup-required card (no OpenCode Serve preset, or a blank base
  /// URL): the tasks list still renders below it.
  Widget _setupCard(AppStrings strings, ZPalette palette) => Card(
    key: const Key('opencode-setup-card'),
    child: Padding(
      padding: const EdgeInsets.all(20),
      child: Column(
        children: <Widget>[
          Icon(Icons.dns_outlined, size: 32, color: palette.muted),
          const SizedBox(height: 8),
          Text(
            strings.opencodeSetupRequired,
            textAlign: TextAlign.center,
            style: TextStyle(
              fontSize: 12.5,
              color: palette.muted,
              height: 1.35,
            ),
          ),
        ],
      ),
    ),
  );

  /// Connection status card: `v<version>` + active-session count when
  /// the probe answered; the offline line + the error's class name when
  /// it threw; the first probe shows a spinner row.
  Widget _connectionCard(AppStrings strings, ZPalette palette) {
    if (!_probeChecked) {
      return Card(
        key: const Key('opencode-connection-card'),
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 18, horizontal: 16),
          child: Row(
            children: <Widget>[
              const SizedBox(
                width: 18,
                height: 18,
                child: CircularProgressIndicator(strokeWidth: 2),
              ),
              const SizedBox(width: 12),
              Text('…', style: TextStyle(fontSize: 12.5, color: palette.muted)),
            ],
          ),
        ),
      );
    }
    final bool offline = _probeError != null;
    final Widget refresh = _probing
        ? const SizedBox(
            width: 20,
            height: 20,
            child: CircularProgressIndicator(strokeWidth: 2),
          )
        : IconButton(
            key: const Key('opencode-tasks-refresh'),
            tooltip: strings.opencodeRefresh,
            icon: const Icon(Icons.refresh_rounded),
            onPressed: () => unawaited(_refreshAll()),
          );
    return Card(
      key: const Key('opencode-connection-card'),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 12, 4, 12),
        child: Row(
          children: <Widget>[
            Icon(
              offline ? Icons.cloud_off_outlined : Icons.cloud_done_outlined,
              size: 20,
              color: offline
                  ? const Color(0xFFD0453E)
                  : const Color(0xFF2E9E5B),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Text(
                    offline
                        ? strings.opencodeConnectionOffline
                        : strings.opencodeConnectionOk(
                            'v${_serverVersion ?? '?'}',
                          ),
                    style: const TextStyle(fontWeight: FontWeight.w600),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    offline
                        ? _probeError!
                        : strings.opencodeActiveSessions(_activeSessions),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 11.5, color: palette.muted),
                  ),
                ],
              ),
            ),
            refresh,
          ],
        ),
      ),
    );
  }

  Widget _emptyCard(AppStrings strings, ZPalette palette) => Card(
    key: const Key('opencode-tasks-empty-card'),
    child: Padding(
      padding: const EdgeInsets.all(20),
      child: Column(
        children: <Widget>[
          Icon(Icons.checklist_rounded, size: 32, color: palette.muted),
          const SizedBox(height: 8),
          Text(
            strings.opencodeTasksEmpty,
            textAlign: TextAlign.center,
            style: TextStyle(
              fontSize: 12.5,
              color: palette.muted,
              height: 1.35,
            ),
          ),
        ],
      ),
    ),
  );
}

/// One task card: objective (two lines, clipped), the live delta
/// subtitle while a run streams, the status chip + step progress +
/// updated stamp; tapping expands the journal, the artifact chips and
/// the lifecycle actions.
class _TaskCard extends StatelessWidget {
  const _TaskCard({
    super.key,
    required this.task,
    required this.expanded,
    required this.liveDelta,
    required this.runningHere,
    required this.onToggle,
    required this.onRun,
    required this.onStop,
    required this.onApprove,
    required this.onDeny,
    required this.onDelete,
    required this.onSaveArtifact,
  });

  final OpenCodeTaskRecord task;
  final bool expanded;
  final String? liveDelta;

  /// The run was started by THIS screen — gates the Stop button.
  final bool runningHere;

  final VoidCallback onToggle;
  final VoidCallback onRun;
  final VoidCallback onStop;
  final VoidCallback onApprove;
  final VoidCallback onDeny;
  final VoidCallback onDelete;
  final ValueChanged<String> onSaveArtifact;

  static String _fmtShort(DateTime t) =>
      '${t.month.toString().padLeft(2, '0')}-'
      '${t.day.toString().padLeft(2, '0')} '
      '${t.hour.toString().padLeft(2, '0')}:'
      '${t.minute.toString().padLeft(2, '0')}';

  static List<OpenCodeTaskLogEntry> _latestLogs(
    List<OpenCodeTaskLogEntry> logs,
    int count,
  ) => logs.length <= count ? logs : logs.sublist(logs.length - count);

  @override
  Widget build(BuildContext context) {
    final AppStrings strings = stringsOf(context);
    final ZPalette palette = context.palette;
    final OpenCodeTaskStatus status = task.status;
    final Color statusColor = _statusColor(palette, status);
    return Card(
      margin: const EdgeInsets.symmetric(vertical: 6),
      child: InkWell(
        borderRadius: BorderRadius.circular(12),
        onTap: onToggle,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 8, 12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Expanded(
                    child: Text(
                      task.objective,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontWeight: FontWeight.w600),
                    ),
                  ),
                  Icon(
                    expanded
                        ? Icons.expand_less_rounded
                        : Icons.expand_more_rounded,
                    size: 20,
                    color: palette.muted,
                  ),
                ],
              ),
              if (liveDelta != null)
                Text(
                  liveDelta!,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 11.5,
                    color: palette.muted,
                    fontStyle: FontStyle.italic,
                  ),
                ),
              const SizedBox(height: 6),
              Row(
                children: <Widget>[
                  _StatusChip(
                    key: Key('opencode-task-status-${task.id}'),
                    label: _statusLabel(strings, status),
                    color: statusColor,
                  ),
                  const SizedBox(width: 8),
                  Text(
                    'steps ${task.completedSteps}/${task.maxSteps}',
                    style: TextStyle(
                      fontSize: 11.5,
                      color: palette.muted,
                      fontFeatures: const <FontFeature>[
                        FontFeature.tabularFigures(),
                      ],
                    ),
                  ),
                  const Spacer(),
                  if (task.updatedAt != null)
                    Text(
                      _fmtShort(task.updatedAt!),
                      style: TextStyle(
                        fontSize: 11.5,
                        color: palette.muted,
                        fontFeatures: const <FontFeature>[
                          FontFeature.tabularFigures(),
                        ],
                      ),
                    ),
                ],
              ),
              if (expanded) ..._expandedBody(strings, palette),
            ],
          ),
        ),
      ),
    );
  }

  /// The expanded region: journal (latest 30 lines, '[level] message',
  /// monospace-small), artifact chips (one tap saves the file out of
  /// the server VM) and the action row (run/resume, stop, approve/deny,
  /// delete for terminal statuses). Visibility flags derive from the
  /// task's own status plus [runningHere].
  List<Widget> _expandedBody(AppStrings strings, ZPalette palette) {
    final OpenCodeTaskStatus status = task.status;
    final bool runVisible = switch (status) {
      OpenCodeTaskStatus.pending ||
      OpenCodeTaskStatus.interrupted ||
      OpenCodeTaskStatus.failed ||
      OpenCodeTaskStatus.blocked => true,
      _ => false,
    };
    final bool approvalVisible = status == OpenCodeTaskStatus.awaitingApproval;
    final bool deleteVisible = status.isTerminal;
    return <Widget>[
      const Divider(height: 24),
      if (task.logs.isEmpty)
        Text(
          strings.opencodeLogsEmpty,
          style: TextStyle(fontSize: 11.5, color: palette.muted),
        )
      else
        for (final OpenCodeTaskLogEntry entry in _latestLogs(
          task.logs,
          _kLogLines,
        ))
          Text(
            '[${entry.level.name}] ${entry.message}',
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 10.5,
              fontFamily: 'monospace',
              height: 1.3,
              color: entry.level == OpenCodeTaskLogLevel.error
                  ? const Color(0xFFD0453E)
                  : palette.muted,
            ),
          ),
      if (task.artifacts.isNotEmpty) ...<Widget>[
        const SizedBox(height: 10),
        Text(
          strings.opencodeArtifactsSection,
          style: const TextStyle(fontSize: 11.5, fontWeight: FontWeight.w600),
        ),
        const SizedBox(height: 6),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: <Widget>[
            for (int i = 0; i < task.artifacts.length; i++)
              ActionChip(
                key: Key('opencode-task-artifact-$i'),
                avatar: const Icon(Icons.save_outlined, size: 14),
                label: Text(_chipLabel(task.artifacts[i])),
                tooltip: strings.opencodeSaveArtifact,
                onPressed: () => onSaveArtifact(task.artifacts[i]),
              ),
          ],
        ),
      ],
      Row(
        mainAxisAlignment: MainAxisAlignment.end,
        children: <Widget>[
          if (runVisible)
            IconButton(
              key: Key('opencode-task-run-btn-${task.id}'),
              tooltip: task.status == OpenCodeTaskStatus.pending
                  ? strings.opencodeRun
                  : strings.opencodeResume,
              icon: const Icon(Icons.play_arrow_rounded),
              onPressed: onRun,
            ),
          if (runningHere)
            IconButton(
              key: Key('opencode-task-stop-btn-${task.id}'),
              tooltip: strings.opencodeStop,
              icon: const Icon(Icons.stop_rounded),
              onPressed: onStop,
            ),
          if (approvalVisible) ...<Widget>[
            IconButton(
              key: Key('opencode-task-approve-btn-${task.id}'),
              tooltip: strings.opencodeApprove,
              icon: const Icon(Icons.check_rounded),
              onPressed: onApprove,
            ),
            IconButton(
              key: Key('opencode-task-deny-btn-${task.id}'),
              tooltip: strings.opencodeDeny,
              icon: const Icon(Icons.close_rounded),
              onPressed: onDeny,
            ),
          ],
          if (deleteVisible)
            IconButton(
              key: Key('opencode-task-delete-btn-${task.id}'),
              tooltip: strings.opencodeDelete,
              icon: const Icon(Icons.delete_outline_rounded),
              onPressed: onDelete,
            ),
        ],
      ),
    ];
  }

  String _chipLabel(String path) {
    for (final String part in path.split('/').reversed) {
      if (part.trim().isNotEmpty) {
        return part.trim();
      }
    }
    return path;
  }
}

/// Small colored pill for one task status.
class _StatusChip extends StatelessWidget {
  const _StatusChip({super.key, required this.label, required this.color});

  final String label;
  final Color color;

  @override
  Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
    decoration: BoxDecoration(
      color: color.withValues(alpha: 0.14),
      borderRadius: BorderRadius.circular(999),
    ),
    child: Text(
      label,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: TextStyle(fontSize: 10.5, color: color),
    ),
  );
}

/// Localized name per status — chips and result snacks share it.
String _statusLabel(AppStrings strings, OpenCodeTaskStatus status) =>
    switch (status) {
      OpenCodeTaskStatus.pending => strings.opencodeStatusPending,
      OpenCodeTaskStatus.running => strings.opencodeStatusRunning,
      OpenCodeTaskStatus.awaitingApproval =>
        strings.opencodeStatusAwaitingApproval,
      OpenCodeTaskStatus.completed => strings.opencodeStatusCompleted,
      OpenCodeTaskStatus.blocked => strings.opencodeStatusBlocked,
      OpenCodeTaskStatus.failed => strings.opencodeStatusFailed,
      OpenCodeTaskStatus.aborted => strings.opencodeStatusAborted,
      OpenCodeTaskStatus.interrupted => strings.opencodeStatusInterrupted,
    };

/// Chip color per status — running amber, completed green,
/// failed/blocked red, awaiting approval blue, everything else muted.
Color _statusColor(ZPalette palette, OpenCodeTaskStatus status) =>
    switch (status) {
      OpenCodeTaskStatus.running => const Color(0xFFE8A33D),
      OpenCodeTaskStatus.completed => const Color(0xFF2E9E5B),
      OpenCodeTaskStatus.failed ||
      OpenCodeTaskStatus.blocked => const Color(0xFFD0453E),
      OpenCodeTaskStatus.awaitingApproval => const Color(0xFF5B7CFA),
      _ => palette.muted,
    };
