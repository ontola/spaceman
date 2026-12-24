import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge.dart'
    show AnyhowException;
import 'package:material_ui/material_ui.dart';

import '../format.dart';
import '../platform.dart';
import '../src/rust/api/startup.dart' as core;
import '../src/rust/core/startup.dart';
import '../startup_impact.dart';

/// Programs that start by themselves when the user logs in: who made them,
/// what they use right now, and a switch to keep them from starting.
///
/// Switching never removes the entry. It takes effect at the next login, so
/// what runs now keeps running.
class StartupScreen extends StatefulWidget {
  const StartupScreen({
    super.key,
    this.load = core.startupItems,
    this.setEnabled = _setEnabled,
    this.impacts,
    this.onMeasureAtLogin,
  });

  /// Startup cost at recent logins, when SpaceMan measures it.
  final StartupImpacts? impacts;

  /// Turns on starting SpaceMan at login, so the next login gets measured.
  final VoidCallback? onMeasureAtLogin;

  final Future<List<StartupItem>> Function() load;
  final Future<void> Function(String id, bool enabled) setEnabled;

  static Future<void> _setEnabled(String id, bool enabled) =>
      core.setStartupItemEnabled(id: id, enabled: enabled);

  @override
  State<StartupScreen> createState() => _StartupScreenState();
}

class _StartupScreenState extends State<StartupScreen> {
  List<StartupItem>? _items;
  String? _error;
  bool _loading = false;
  final _busy = <String>{};

  /// Items switched in this session, shown as such until the next login.
  final _switched = <String>{};

  @override
  void initState() {
    super.initState();
    unawaited(_refresh());
  }

  Future<void> _refresh() async {
    setState(() => _loading = true);
    try {
      final items = await widget.load();
      if (!mounted) return;
      setState(() {
        _items = items;
        _error = null;
      });
    } on Object catch (e) {
      if (mounted) setState(() => _error = _message(e));
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _toggle(StartupItem item, bool enabled) async {
    setState(() => _busy.add(item.id));
    try {
      await widget.setEnabled(item.id, enabled);
      _switched.add(item.id);
      await _refresh();
    } on Object catch (e) {
      final message = _message(e);
      if (mounted && message != 'Cancelled') {
        ScaffoldMessenger.of(context)
          ..hideCurrentSnackBar()
          ..showSnackBar(
            SnackBar(content: Text('Could not switch ${item.name}: $message')),
          );
      }
    } finally {
      if (mounted) setState(() => _busy.remove(item.id));
    }
  }

  static String _message(Object e) =>
      e is AnyhowException ? e.message.split('\n').first : '$e';

  @override
  Widget build(BuildContext context) {
    final items = _items;
    if (items == null) {
      return Center(
        child: _error != null
            ? Text(_error!)
            : const CircularProgressIndicator(),
      );
    }
    final atLogin = [
      for (final i in items)
        if (i.trigger == StartupTrigger.login) i,
    ];
    final later = [
      for (final i in items)
        if (i.trigger != StartupTrigger.login) i,
    ];
    final impacts = widget.impacts;
    if (impacts == null) return _list(items, atLogin, later);
    return ListenableBuilder(
      listenable: impacts,
      builder: (context, _) => _list(items, atLogin, later),
    );
  }

  Widget _list(
    List<StartupItem> items,
    List<StartupItem> atLogin,
    List<StartupItem> later,
  ) {
    return RefreshIndicator(
      onRefresh: _refresh,
      child: ListView(
        padding: const EdgeInsets.only(bottom: 16),
        children: [
          _Summary(items: atLogin, loading: _loading, onRefresh: _refresh),
          if (widget.impacts case final impacts?)
            _ImpactStatus(
              impacts: impacts,
              onMeasureAtLogin: widget.onMeasureAtLogin,
            ),
          if (items.isEmpty)
            const Padding(
              padding: EdgeInsets.all(32),
              child: Center(child: Text('Nothing starts by itself.')),
            ),
          if (atLogin.isNotEmpty && later.isNotEmpty) const _Label('At login'),
          for (final i in atLogin) _row(i),
          if (later.isNotEmpty) ...[
            const _Label('In the background, on a schedule or when needed'),
            for (final i in later) _row(i),
          ],
        ],
      ),
    );
  }

  Widget _row(StartupItem item) => _StartupRow(
    key: ValueKey(item.id),
    item: item,
    busy: _busy.contains(item.id),
    switched: _switched.contains(item.id),
    cost: widget.impacts?.costOf(item.id),
    onChanged: (on) => _toggle(item, on),
  );
}

class _Summary extends StatelessWidget {
  const _Summary({
    required this.items,
    required this.loading,
    required this.onRefresh,
  });

  final List<StartupItem> items;
  final bool loading;
  final Future<void> Function() onRefresh;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final on = items.where((i) => i.enabled).toList();
    final memory = on.fold<int>(0, (s, i) => s + i.memoryBytes.toInt());
    final programs = items.length == 1 ? 'program starts' : 'programs start';
    final text = items.isEmpty
        ? 'Programs that start by themselves when you log in show up here.'
        : '${items.length} $programs when you log in. ${on.length} '
              '${on.length == 1 ? 'is' : 'are'} on'
              '${memory > 0 ? ' and use ${formatBytes(memory)} of memory now' : ''}.';
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 16, 12, 8),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(text, style: theme.textTheme.bodyLarge),
                const SizedBox(height: 4),
                Text(
                  'Switching one off keeps it from starting next time; '
                  'nothing is removed. What runs now keeps running.',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
              ],
            ),
          ),
          if (systemStartupSettings != null)
            TextButton.icon(
              onPressed: () => openUrl(systemStartupSettings!),
              icon: const Icon(Icons.open_in_new, size: 18),
              label: Text(
                Platform.isMacOS ? 'Login Items' : 'Startup settings',
              ),
            ),
          IconButton(
            tooltip: 'Refresh',
            onPressed: loading ? null : onRefresh,
            icon: loading
                ? const SizedBox.square(
                    dimension: 18,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Icon(Icons.refresh),
          ),
        ],
      ),
    );
  }
}

/// Whether startup impact has been measured, and how to get it measured.
class _ImpactStatus extends StatelessWidget {
  const _ImpactStatus({required this.impacts, this.onMeasureAtLogin});

  final StartupImpacts impacts;
  final VoidCallback? onMeasureAtLogin;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final logins = impacts.recordings.length;
    final String text;
    if (impacts.pendingAt != null) {
      text =
          'Measuring what each app costs at this login. '
          'Results show here about two minutes after you logged in.';
    } else if (logins == 0) {
      text =
          'Startup impact is measured in the first two minutes after you '
          'log in, when SpaceMan starts with your computer.';
    } else {
      text =
          'Startup impact: CPU and disk use in the first two minutes after '
          '${logins == 1 ? 'the last login' : 'the last $logins logins'}.';
    }
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 0, 12, 8),
      child: Row(
        children: [
          Icon(
            Icons.timer_outlined,
            size: 18,
            color: theme.colorScheme.onSurfaceVariant,
          ),
          const SizedBox(width: 8),
          Expanded(child: Text(text, style: theme.textTheme.bodySmall)),
          if (logins == 0 &&
              impacts.pendingAt == null &&
              onMeasureAtLogin != null)
            TextButton(
              onPressed: onMeasureAtLogin,
              child: const Text('Start SpaceMan at login'),
            ),
        ],
      ),
    );
  }
}

/// CPU time in words: "0.4 s", "41 s", "3 min".
String formatCpuTime(int ms) {
  if (ms < 10 * 1000) return '${(ms / 1000).toStringAsFixed(1)} s';
  if (ms < 120 * 1000) return '${(ms / 1000).round()} s';
  return '${(ms / 60000).round()} min';
}

class _Label extends StatelessWidget {
  const _Label(this.text);
  final String text;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 16, 16, 4),
      child: Text(
        text.toUpperCase(),
        style: theme.textTheme.labelSmall?.copyWith(
          letterSpacing: 1,
          color: theme.colorScheme.onSurfaceVariant,
        ),
      ),
    );
  }
}

/// Where an item is registered, in words.
String startupSource(StartupItem item) {
  final where = switch (item.kind) {
    StartupKind.registry => 'Registry',
    StartupKind.startupFolder => 'Startup folder',
    StartupKind.launchAgent => 'Launch agent',
    StartupKind.launchDaemon => 'System service',
    StartupKind.autostart => 'Autostart',
  };
  final who = switch (item.scope) {
    StartupScope.currentUser => 'you',
    StartupScope.allUsers => 'all users',
    StartupScope.system => 'the system',
  };
  return '$where, for $who';
}

String startupFlagLabel(StartupFlag flag) => switch (flag) {
  StartupFlag.missingProgram => 'Program is missing',
  StartupFlag.unusualLocation => 'Runs from a temporary or downloads folder',
};

enum _Action { revealProgram, revealEntry, copyCommand }

class _StartupRow extends StatelessWidget {
  const _StartupRow({
    super.key,
    required this.item,
    required this.busy,
    required this.switched,
    required this.onChanged,
    this.cost,
  });

  final StartupItem item;
  final ItemStartupCost? cost;
  final bool busy;
  final bool switched;
  final ValueChanged<bool> onChanged;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final muted = theme.textTheme.bodySmall?.copyWith(
      color: scheme.onSurfaceVariant,
    );
    final details = [
      if (item.publisher != null) item.publisher!,
      startupSource(item),
      if (item.trigger == StartupTrigger.periodic) 'on a schedule',
      if (item.trigger == StartupTrigger.onDemand) 'when needed',
    ].join(' · ');
    final usage = item.running == 0
        ? null
        : [
            'CPU ${item.cpuPercent < 1 && item.cpuPercent > 0 ? '<1' : item.cpuPercent.round()}% now',
            '${formatCpuTime(item.cpuMs.toInt())} CPU since it started',
            if (item.ioBytes > BigInt.zero)
              '${formatBytes(item.ioBytes.toInt())} read and written',
          ].join(' · ');
    final memory = item.running > 0
        ? formatBytes(item.memoryBytes.toInt())
        : 'Not running';
    final String? hint = !item.canToggle
        ? 'SpaceMan can not switch this one'
        : item.needsAdmin
        ? (Platform.isMacOS
              ? 'Asks for your administrator password'
              : 'Asks for administrator permission')
        : null;
    final program = item.program;
    final hasProgram = program != null && File(program).existsSync();
    final hasEntry = File(item.location).existsSync();
    return Opacity(
      opacity: item.enabled ? 1 : .6,
      child: ListTile(
        leading: Icon(
          item.flags.isNotEmpty
              ? Icons.warning_amber_rounded
              : Icons.rocket_launch_outlined,
          color: item.flags.isNotEmpty ? scheme.error : scheme.primary,
        ),
        title: Tooltip(
          message: item.command,
          waitDuration: const Duration(milliseconds: 600),
          child: Text(item.name, overflow: TextOverflow.ellipsis),
        ),
        subtitle: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(details, style: muted, overflow: TextOverflow.ellipsis),
            if (usage != null)
              Text(usage, style: muted, overflow: TextOverflow.ellipsis),
            if (cost case final cost?) _ImpactLine(cost: cost),
            for (final f in item.flags)
              Text(
                startupFlagLabel(f),
                style: theme.textTheme.bodySmall?.copyWith(color: scheme.error),
              ),
            if (switched)
              Text(
                item.enabled
                    ? 'Starts again from the next login'
                    : 'Won\'t start from the next login',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: scheme.primary,
                ),
              ),
          ],
        ),
        trailing: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            SizedBox(
              width: 88,
              child: Text(
                memory,
                textAlign: TextAlign.end,
                style: item.running > 0 ? theme.textTheme.titleSmall : muted,
              ),
            ),
            const SizedBox(width: 8),
            if (busy)
              const SizedBox(
                width: 52,
                child: Center(
                  child: SizedBox.square(
                    dimension: 20,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  ),
                ),
              )
            else
              Tooltip(
                message: hint ?? (item.enabled ? 'Starts at login' : 'Off'),
                child: Switch(
                  value: item.enabled,
                  onChanged: item.canToggle ? onChanged : null,
                ),
              ),
            PopupMenuButton<_Action>(
              tooltip: 'More',
              onSelected: (a) => switch (a) {
                _Action.revealProgram => reveal(program!),
                _Action.revealEntry => reveal(item.location),
                _Action.copyCommand => Clipboard.setData(
                  ClipboardData(text: item.command),
                ),
              },
              itemBuilder: (_) => [
                if (canReveal && hasProgram)
                  PopupMenuItem(
                    value: _Action.revealProgram,
                    child: Text('Show program in $fileManagerName'),
                  ),
                if (canReveal && hasEntry)
                  PopupMenuItem(
                    value: _Action.revealEntry,
                    child: Text('Show entry in $fileManagerName'),
                  ),
                const PopupMenuItem(
                  value: _Action.copyCommand,
                  child: Text('Copy command'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

class _ImpactLine extends StatelessWidget {
  const _ImpactLine({required this.cost});

  final ItemStartupCost cost;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final impact = cost.impact;
    final color = switch (impact) {
      StartupImpact.high => scheme.error,
      StartupImpact.medium => scheme.tertiary,
      StartupImpact.low => scheme.onSurfaceVariant,
    };
    final logins = cost.readings.length == 1
        ? 'the last login'
        : '${cost.readings.length} of the last ${cost.logins} logins';
    return Tooltip(
      message:
          'Typical at $logins: ${formatCpuTime(cost.cpuMs)} CPU and '
          '${formatBytes(cost.ioBytes)} of disk use in the first two '
          'minutes, started ${cost.startedAfter} s after logging in.',
      child: Text.rich(
        TextSpan(
          children: [
            TextSpan(
              text: impact.label,
              style: TextStyle(color: color, fontWeight: FontWeight.w600),
            ),
            TextSpan(
              text:
                  ' · ${formatCpuTime(cost.cpuMs)} CPU, '
                  '${formatBytes(cost.ioBytes)} at login',
            ),
          ],
        ),
        style: theme.textTheme.bodySmall?.copyWith(
          color: scheme.onSurfaceVariant,
        ),
      ),
    );
  }
}
