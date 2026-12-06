/// Phase 3 - Library tools: integrity check + safe repair, backup/restore,
/// Trash management and linked-folder reconnection. Reached from the
/// bookshelf's "More" menu; uses the app's normal theme and widgets.
library;

import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../data/storage/book_store.dart';
import '../../data/storage/integrity_models.dart';
import '../../data/storage/library_backup.dart';
import '../../data/storage/library_integrity.dart';
import '../../data/storage/recovery_log.dart';
import '../../data/storage/storage_platform.dart';
import '../../data/storage/t2_actions.dart';

String _fmtDate(DateTime d) {
  String two(int n) => n.toString().padLeft(2, '0');
  return '${d.year}-${two(d.month)}-${two(d.day)} ${two(d.hour)}:${two(d.minute)}';
}

String _fmtSize(int b) {
  if (b < 1024) return '$b B';
  if (b < 1024 * 1024) return '${(b / 1024).toStringAsFixed(1)} KB';
  return '${(b / (1024 * 1024)).toStringAsFixed(1)} MB';
}

Future<bool> _confirm(
  BuildContext context, {
  required String title,
  required String body,
  required String action,
  bool destructive = false,
}) async {
  final r = await showDialog<bool>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: Text(title),
      content: SingleChildScrollView(child: Text(body)),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(ctx, false),
          child: const Text('Cancel'),
        ),
        FilledButton(
          style: destructive
              ? FilledButton.styleFrom(
                  backgroundColor: Theme.of(ctx).colorScheme.error,
                  foregroundColor: Theme.of(ctx).colorScheme.onError,
                )
              : null,
          onPressed: () => Navigator.pop(ctx, true),
          child: Text(action),
        ),
      ],
    ),
  );
  return r ?? false;
}

Future<void> _info(BuildContext context, String title, String body) =>
    showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(title),
        content: SingleChildScrollView(child: Text(body)),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('OK'),
          ),
        ],
      ),
    );

class LibraryToolsScreen extends ConsumerWidget {
  const LibraryToolsScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final repo = ref.watch(txtBookRepositoryProvider);
    final store = repo.store;
    final platform = repo.platform;
    return DefaultTabController(
      length: 4,
      child: Scaffold(
        appBar: AppBar(
          title: const Text('Library tools'),
          bottom: const TabBar(
            isScrollable: true,
            tabs: [
              Tab(icon: Icon(Icons.fact_check_outlined), text: 'Check'),
              Tab(icon: Icon(Icons.backup_outlined), text: 'Backup'),
              Tab(icon: Icon(Icons.delete_outline), text: 'Trash'),
              Tab(icon: Icon(Icons.link), text: 'Linked folders'),
            ],
          ),
        ),
        body: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 820),
            child: TabBarView(
              children: [
                _IntegrityPanel(store: store),
                _BackupPanel(store: store, platform: platform),
                _TrashPanel(store: store),
                _LinkedPanel(store: store, platform: platform),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

// =========================================================================
// Integrity
// =========================================================================

class _IntegrityPanel extends StatefulWidget {
  const _IntegrityPanel({required this.store});
  final BookStore store;
  @override
  State<_IntegrityPanel> createState() => _IntegrityPanelState();
}

class _IntegrityPanelState extends State<_IntegrityPanel> {
  IntegrityReport? _report;
  bool _busy = false;
  double? _progress;
  String? _error;

  Future<void> _run() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
      _progress = null;
    });
    try {
      final r = await IntegrityChecker(widget.store).checkLibrary(
        onProgress: (d, t) {
          if (mounted) setState(() => _progress = t == 0 ? null : d / t);
        },
      );
      if (mounted) setState(() => _report = r);
    } catch (e) {
      if (mounted) setState(() => _error = describeStorageError(e));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _repair() async {
    final report = _report;
    if (report == null || _busy) return;
    final plan = RepairPlan.fromIssues(report.issues);
    if (plan.isEmpty) return;
    final ok = await _confirm(
      context,
      title: 'Review repairs',
      body: [
        for (final s in plan.steps)
          '• ${s.bookTitle ?? 'Library'}: ${s.description}'
              '${s.removesReferences ? '\n  (removes list entries for missing files)' : ''}',
        '',
        'No page file is deleted. Problems that need your decision are not '
            'touched.',
      ].join('\n'),
      action: 'Apply ${plan.steps.length} repair(s)',
    );
    if (!ok || !mounted) return;
    setState(() => _busy = true);
    try {
      final res = await widget.store.applyRepairPlan(plan);
      if (!mounted) return;
      await _info(
        context,
        res.allSucceeded
            ? 'Repairs finished'
            : 'Repairs finished with problems',
        [
          for (final o in res.outcomes)
            '${o.success ? '✓' : '✗'} ${o.step.bookTitle ?? 'Library'}: ${o.message}',
        ].join('\n'),
      );
    } catch (e) {
      if (mounted) {
        await _info(context, 'Repair failed', describeStorageError(e));
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
    if (mounted) await _run();
  }

  IconData _icon(IssueSeverity s) => switch (s) {
        IssueSeverity.error => Icons.error_outline,
        IssueSeverity.warning => Icons.warning_amber_outlined,
        IssueSeverity.info => Icons.info_outline,
      };

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final report = _report;
    final byBook = <String, List<IntegrityIssue>>{};
    if (report != null) {
      for (final i in report.issues) {
        byBook.putIfAbsent(i.bookTitle ?? 'Library', () => []).add(i);
      }
    }
    final events = widget.store.recoveryEvents.reversed.take(10).toList();
    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        const Text(
          'Compares each book\'s metadata with the files actually in its '
          'folder. Checking never changes anything.',
        ),
        const SizedBox(height: 12),
        Row(
          children: [
            FilledButton.icon(
              onPressed: _busy ? null : _run,
              icon: const Icon(Icons.play_arrow),
              label: const Text('Run check'),
            ),
            const SizedBox(width: 12),
            if (report != null && report.repairable.isNotEmpty)
              OutlinedButton.icon(
                onPressed: _busy ? null : _repair,
                icon: const Icon(Icons.build_outlined),
                label: const Text('Review repairs'),
              ),
          ],
        ),
        if (_busy) ...[
          const SizedBox(height: 12),
          LinearProgressIndicator(value: _progress),
        ],
        if (_error != null)
          Padding(
            padding: const EdgeInsets.only(top: 12),
            child: Text(_error!, style: TextStyle(color: scheme.error)),
          ),
        if (report != null) ...[
          const SizedBox(height: 16),
          Card(
            child: ListTile(
              leading: Icon(
                report.isHealthy
                    ? Icons.check_circle_outline
                    : _icon(IssueSeverity.warning),
                color: report.isHealthy ? Colors.green : scheme.error,
              ),
              title: Text(
                report.isHealthy
                    ? 'No problems found'
                    : '${report.errorCount} error(s), ${report.warningCount} warning(s)',
              ),
              subtitle: Text(
                '${report.booksChecked} book(s) checked · '
                '${report.infoCount} note(s) · ${_fmtDate(report.generatedAt)}',
              ),
            ),
          ),
          if (report.issues.isEmpty)
            const Padding(
              padding: EdgeInsets.all(16),
              child: Text('Everything is consistent.'),
            ),
          for (final entry in byBook.entries)
            Card(
              child: ExpansionTile(
                initiallyExpanded: true,
                title: Text(entry.key),
                subtitle: Text('${entry.value.length} item(s)'),
                children: [
                  for (final i in entry.value)
                    ListTile(
                      leading: Icon(
                        _icon(i.severity),
                        color: i.severity == IssueSeverity.error
                            ? scheme.error
                            : null,
                      ),
                      title: Text(i.code.title),
                      subtitle: Text(
                        '${i.message}${i.repairNote == null ? '' : '\n${i.repairNote}'}',
                      ),
                      isThreeLine: i.repairNote != null,
                      trailing: Text(
                        i.repairable ? 'Repairable' : 'Needs you',
                        style: Theme.of(context).textTheme.labelSmall,
                      ),
                    ),
                ],
              ),
            ),
        ],
        if (events.isNotEmpty) ...[
          const SizedBox(height: 16),
          Card(
            child: ExpansionTile(
              title: const Text('Recent recovery activity'),
              children: [
                for (final RecoveryEvent e in events)
                  ListTile(
                    dense: true,
                    title: Text(e.message),
                    subtitle: Text(
                      '${_fmtDate(e.time)}${e.bookTitle == null ? '' : ' · ${e.bookTitle}'}',
                    ),
                  ),
              ],
            ),
          ),
        ],
      ],
    );
  }
}

// =========================================================================
// Backup & restore
// =========================================================================

class _BackupPanel extends StatefulWidget {
  const _BackupPanel({required this.store, required this.platform});
  final BookStore store;
  final StoragePlatform? platform;
  @override
  State<_BackupPanel> createState() => _BackupPanelState();
}

class _BackupPanelState extends State<_BackupPanel> {
  bool _busy = false;
  bool _cancel = false;
  OperationProgress? _progress;
  String? _message;
  bool _messageIsError = false;

  void _onProgress(OperationProgress p) {
    if (mounted) setState(() => _progress = p);
  }

  Future<void> _backup() async {
    final platform = widget.platform;
    if (platform == null || _busy) return;
    final now = DateTime.now();
    String two(int n) => n.toString().padLeft(2, '0');
    final name =
        'NoteShelf-backup-${now.year}${two(now.month)}${two(now.day)}.zip';
    final target = await platform.pickZipSaveTarget(name);
    if (target == null || !mounted) return;
    setState(() {
      _busy = true;
      _cancel = false;
      _message = null;
    });
    try {
      final r = await LibraryBackupService(widget.store).createBackup(
        target,
        overwrite: true, // the system dialog already confirmed any overwrite
        onProgress: _onProgress,
        isCancelled: () => _cancel,
      );
      _set(
        'Backup created and verified: ${r.bookCount} book(s), ${r.fileCount} '
        'files, ${_fmtSize(r.bytes)}.'
        '${r.skipped.isEmpty ? '' : '\nNot included: ${r.skipped.map((s) => '"${s.title}" (${s.reason})').join('; ')}'}',
        error: false,
      );
    } on OperationCancelled {
      _set('Backup cancelled. Nothing was written.', error: false);
    } catch (e) {
      _set(describeStorageError(e), error: true);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _set(String m, {required bool error}) {
    if (!mounted) return;
    setState(() {
      _message = m;
      _messageIsError = error;
    });
  }

  Future<void> _restore() async {
    final platform = widget.platform;
    if (platform == null || _busy) return;
    final doc = await platform.pickZipToImport();
    if (doc == null || !mounted) return;
    setState(() {
      _busy = true;
      _cancel = false;
      _message = null;
      _progress = const OperationProgress('Validating backup', 0, 0);
    });
    final service = LibraryBackupService(widget.store);
    try {
      final plan = await service.planRestoreFromDocument(doc);
      if (!mounted) return;
      setState(() => _busy = false);
      if (!plan.validation.ok) {
        _set(plan.validation.fatal.join('\n'), error: true);
        return;
      }
      final go = await showDialog<bool>(
        context: context,
        builder: (_) => _RestoreDialog(plan: plan),
      );
      if (go != true || !mounted) return;
      setState(() {
        _busy = true;
        _cancel = false;
      });
      final res = await service.restore(
        plan,
        onProgress: _onProgress,
        isCancelled: () => _cancel,
      );
      if (res.success) {
        _set(
          'Restored ${res.restored.length} book(s)'
          '${res.replacedCount > 0 ? ' (${res.replacedCount} replaced; the old versions are in Trash)' : ''}.'
          '${res.verification.isEmpty ? ' Verification found no problems.' : '\nVerification notes: ${res.verification.map((i) => i.message).join('; ')}'}',
          error: false,
        );
      } else {
        _set(
          '${res.error}${res.rollbackErrors.isEmpty ? '' : '\n${res.rollbackErrors.join('\n')}'}',
          error: true,
        );
      }
    } on OperationCancelled {
      _set('Restore cancelled. Your library was not changed.', error: false);
    } catch (e) {
      _set(describeStorageError(e), error: true);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final p = _progress;
    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        if (widget.platform == null)
          const Text('Backup needs the app\'s file pickers and is not '
              'available here.'),
        const Text(
          'A backup is one ZIP file with every book (pages, cover, '
          'customisation) and checksums. Restoring never overwrites a book '
          'unless you choose "Replace", and then the old one goes to Trash.',
        ),
        const SizedBox(height: 16),
        Wrap(
          spacing: 12,
          runSpacing: 8,
          children: [
            FilledButton.icon(
              onPressed: _busy || widget.platform == null ? null : _backup,
              icon: const Icon(Icons.save_alt),
              label: const Text('Create backup'),
            ),
            OutlinedButton.icon(
              onPressed: _busy || widget.platform == null ? null : _restore,
              icon: const Icon(Icons.restore),
              label: const Text('Restore from backup'),
            ),
          ],
        ),
        if (_busy) ...[
          const SizedBox(height: 16),
          LinearProgressIndicator(value: p?.fraction),
          const SizedBox(height: 6),
          Text(
              '${p?.stage ?? 'Working'}${p?.detail == null ? '' : ' – ${p!.detail}'}'),
          Align(
            alignment: Alignment.centerLeft,
            child: TextButton(
              onPressed: _cancel ? null : () => setState(() => _cancel = true),
              child: Text(_cancel ? 'Cancelling…' : 'Cancel'),
            ),
          ),
        ],
        if (_message != null)
          Card(
            margin: const EdgeInsets.only(top: 16),
            child: ListTile(
              leading: Icon(
                _messageIsError
                    ? Icons.error_outline
                    : Icons.check_circle_outline,
                color: _messageIsError ? scheme.error : Colors.green,
              ),
              title: Text(_message!),
            ),
          ),
      ],
    );
  }
}

class _RestoreDialog extends StatefulWidget {
  const _RestoreDialog({required this.plan});
  final RestorePlan plan;
  @override
  State<_RestoreDialog> createState() => _RestoreDialogState();
}

class _RestoreDialogState extends State<_RestoreDialog> {
  String _conflict(RestoreItem i) => switch (i.conflict) {
        ConflictKind.none => 'New to this library',
        ConflictKind.sameId =>
          'Already in your library as "${i.existingTitle}" (same book)',
        ConflictKind.sameTitle =>
          'A different book called "${i.existingTitle}" exists',
      };

  @override
  Widget build(BuildContext context) {
    final plan = widget.plan;
    final created = plan.validation.manifest?.createdAt;
    return AlertDialog(
      title: const Text('Restore from backup'),
      content: SizedBox(
        width: 520,
        child: SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                '${plan.items.length} book(s)'
                '${created == null || created.millisecondsSinceEpoch == 0 ? '' : ' · backed up ${_fmtDate(created.toLocal())}'}',
              ),
              if (plan.validation.warnings.isNotEmpty)
                Text(
                    '${plan.validation.warnings.length} unexpected file(s) will be ignored.'),
              const SizedBox(height: 8),
              for (final i in plan.items)
                Card(
                  child: Padding(
                    padding: const EdgeInsets.all(12),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          i.entry.title,
                          style: Theme.of(context).textTheme.titleSmall,
                        ),
                        Text(
                          '${i.entry.pageCount} page(s) · ${_fmtSize(i.entry.totalBytes)}',
                        ),
                        if (!i.valid)
                          Text(
                            'Damaged, cannot be restored: ${i.problems.join(' ')}',
                            style: TextStyle(
                              color: Theme.of(context).colorScheme.error,
                            ),
                          )
                        else ...[
                          Text(_conflict(i)),
                          const SizedBox(height: 4),
                          DropdownButton<RestoreAction>(
                            value: i.action,
                            isExpanded: true,
                            onChanged: (v) {
                              if (v != null) setState(() => i.action = v);
                            },
                            items: [
                              const DropdownMenuItem(
                                value: RestoreAction.add,
                                child: Text('Restore as a new copy'),
                              ),
                              if (i.canReplace)
                                const DropdownMenuItem(
                                  value: RestoreAction.replace,
                                  child: Text(
                                    'Replace existing (old one goes to Trash)',
                                  ),
                                ),
                              const DropdownMenuItem(
                                value: RestoreAction.skip,
                                child: Text('Skip'),
                              ),
                            ],
                          ),
                        ],
                      ],
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context, false),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: plan.selectedCount == 0
              ? null
              : () => Navigator.pop(context, true),
          child: Text('Restore ${plan.selectedCount} book(s)'),
        ),
      ],
    );
  }
}

// =========================================================================
// Trash
// =========================================================================

class _TrashPanel extends StatefulWidget {
  const _TrashPanel({required this.store});
  final BookStore store;
  @override
  State<_TrashPanel> createState() => _TrashPanelState();
}

class _TrashPanelState extends State<_TrashPanel> {
  List<TrashItem>? _items;
  bool _busy = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final items = await widget.store.listTrash();
      if (mounted) {
        setState(() {
          _items = items;
          _error = null;
        });
      }
    } catch (e) {
      if (mounted) setState(() => _error = describeStorageError(e));
    }
  }

  Future<void> _run(Future<void> Function() op, String ok) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await op();
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(ok)));
      }
    } catch (e) {
      if (mounted) {
        await _info(
            context, 'Could not complete that', describeStorageError(e));
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
    await _load();
  }

  @override
  Widget build(BuildContext context) {
    final items = _items;
    final days = widget.store.trashRetention.inDays;
    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        Text(
          'Deleted books stay here for $days days and are then removed '
          'automatically. Removing a linked folder only unlinks it; its files '
          'are never put in Trash or deleted.',
        ),
        const SizedBox(height: 12),
        if (_busy) const LinearProgressIndicator(),
        if (_error != null)
          Text(_error!,
              style: TextStyle(color: Theme.of(context).colorScheme.error)),
        if (items == null && _error == null)
          const Padding(
            padding: EdgeInsets.all(24),
            child: Center(child: CircularProgressIndicator()),
          ),
        if (items != null && items.isEmpty)
          const Padding(
            padding: EdgeInsets.all(24),
            child: Center(child: Text('Trash is empty.')),
          ),
        if (items != null && items.isNotEmpty) ...[
          Align(
            alignment: Alignment.centerRight,
            child: TextButton.icon(
              onPressed: _busy
                  ? null
                  : () async {
                      final ok = await _confirm(
                        context,
                        title: 'Empty Trash?',
                        body: 'Permanently delete ${items.length} item(s)? '
                            'This cannot be undone.',
                        action: 'Delete all',
                        destructive: true,
                      );
                      if (ok) {
                        await _run(
                          () async {
                            await widget.store.emptyTrash();
                          },
                          'Trash emptied',
                        );
                      }
                    },
              icon: const Icon(Icons.delete_forever_outlined),
              label: const Text('Empty Trash'),
            ),
          ),
          for (final t in items)
            Card(
              child: ListTile(
                leading: Icon(
                  t.canRestore
                      ? Icons.menu_book_outlined
                      : Icons.report_problem_outlined,
                ),
                title: Text(t.title),
                subtitle: Text(
                  t.canRestore
                      ? '${t.subject == null ? '' : '${t.subject} · '}${t.pageCount} page(s) · ${_fmtSize(t.sizeBytes)}\n'
                          '${t.deletedAt == null ? 'Deletion date unknown (kept until you delete it)' : 'Deleted ${_fmtDate(t.deletedAt!)} · removed ${_fmtDate(t.expiresAt!)}'}'
                      : 'Damaged: ${t.problem}',
                ),
                isThreeLine: t.canRestore,
                trailing: Wrap(
                  children: [
                    IconButton(
                      tooltip: 'Restore "${t.title}"',
                      icon: const Icon(Icons.restore_from_trash),
                      onPressed: _busy || !t.canRestore
                          ? null
                          : () => _run(
                                () async {
                                  await widget.store.restoreFromTrash(t.id);
                                },
                                'Restored "${t.title}"',
                              ),
                    ),
                    IconButton(
                      tooltip: 'Delete "${t.title}" permanently',
                      icon: const Icon(Icons.delete_forever_outlined),
                      onPressed: _busy
                          ? null
                          : () async {
                              final ok = await _confirm(
                                context,
                                title: 'Delete permanently?',
                                body: '"${t.title}" will be deleted for good. '
                                    'This cannot be undone.',
                                action: 'Delete',
                                destructive: true,
                              );
                              if (ok) {
                                await _run(
                                  () => widget.store.deleteFromTrash(t.id),
                                  'Deleted "${t.title}"',
                                );
                              }
                            },
                    ),
                  ],
                ),
              ),
            ),
        ],
      ],
    );
  }
}

// =========================================================================
// Linked folders
// =========================================================================

class _LinkedPanel extends StatefulWidget {
  const _LinkedPanel({required this.store, required this.platform});
  final BookStore store;
  final StoragePlatform? platform;
  @override
  State<_LinkedPanel> createState() => _LinkedPanelState();
}

class _LinkedPanelState extends State<_LinkedPanel> {
  List<LinkedBookStatus>? _items;
  bool _busy = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final items = await widget.store.linkedBookStatuses();
      if (mounted) setState(() => _items = items);
    } catch (e) {
      if (mounted) setState(() => _error = describeStorageError(e));
    }
  }

  String _statusText(LinkedBookStatus s) => switch (s.access) {
        BookAccess.ok => 'Available',
        BookAccess.permissionDenied =>
          'Permission lost – choose the folder again to reconnect',
        BookAccess.missing =>
          'Folder not found – it may have been moved, renamed or deleted',
        BookAccess.error => 'Folder problem: ${s.message ?? 'unknown error'}',
      };

  Future<void> _reconnect(LinkedBookStatus s) async {
    final platform = widget.platform;
    if (platform == null || _busy) return;
    final ref = await platform.pickFolder();
    if (ref == null || !mounted) return;
    setState(() => _busy = true);
    try {
      final check = await widget.store.checkRelinkTarget(s.book.id, ref);
      var confirm = false;
      if (check.needsConfirmation) {
        if (!mounted) return;
        confirm = await _confirm(
          context,
          title: 'Reconnect to this folder?',
          body: '${check.message}\n\nOnly continue if this is the right '
              'folder for "${s.book.title}". Nothing in it is deleted.',
          action: 'Reconnect',
        );
        if (!confirm) return;
      }
      await widget.store.relinkBook(
        s.book.id,
        ref,
        confirmUnverified: confirm,
      );
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Reconnected "${s.book.title}"')),
        );
      }
    } catch (e) {
      if (mounted) {
        await _info(context, 'Could not reconnect', describeStorageError(e));
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
    await _load();
  }

  @override
  Widget build(BuildContext context) {
    final items = _items;
    final scheme = Theme.of(context).colorScheme;
    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        const Text(
          'Books that use a folder where it is. If the folder moved or access '
          'was revoked, pick it again; it must hold the same book. Files in '
          'the folder are never deleted.',
        ),
        const SizedBox(height: 8),
        Align(
          alignment: Alignment.centerLeft,
          child: OutlinedButton.icon(
            onPressed: _busy ? null : _load,
            icon: const Icon(Icons.refresh),
            label: const Text('Re-check'),
          ),
        ),
        if (_busy) const LinearProgressIndicator(),
        if (_error != null)
          Text(_error!, style: TextStyle(color: scheme.error)),
        if (items == null && _error == null)
          const Padding(
            padding: EdgeInsets.all(24),
            child: Center(child: CircularProgressIndicator()),
          ),
        if (items != null && items.isEmpty)
          const Padding(
            padding: EdgeInsets.all(24),
            child: Center(child: Text('No linked folders.')),
          ),
        if (items != null)
          for (final s in items)
            Card(
              child: ListTile(
                leading: Icon(
                  s.available ? Icons.link : Icons.link_off,
                  color: s.available ? null : scheme.error,
                ),
                title: Text(s.book.title),
                subtitle: Text(
                  '${s.folderName ?? ''}${s.folderName == null ? '' : '\n'}${_statusText(s)}',
                ),
                isThreeLine: s.folderName != null,
                trailing: s.available || widget.platform == null
                    ? null
                    : FilledButton(
                        onPressed: _busy ? null : () => _reconnect(s),
                        child: const Text('Reconnect'),
                      ),
              ),
            ),
      ],
    );
  }
}
