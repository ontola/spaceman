import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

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
    final impacts = widget.impacts;
    if (impacts == null) return _page(context);
    return ListenableBuilder(
      listenable: impacts,
      builder: (context, _) => _page(context),
    );
  }

  Widget _page(BuildContext context) {
    final items = _items;
    final atLogin = [
      for (final i in items ?? const <StartupItem>[])
        if (i.trigger == StartupTrigger.login) i,
    ];
    final later = [
      for (final i in items ?? const <StartupItem>[])
        if (i.trigger != StartupTrigger.login) i,
    ];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _Header(items: atLogin, loading: _loading, onRefresh: _refresh),
        const Divider(height: 1),
        Expanded(
          child: items == null
              ? Center(
                  child: _error != null
                      ? Text(_error!)
                      : const CircularProgressIndicator(),
                )
              : LayoutBuilder(
                  builder: (context, constraints) {
                    final width = math.min(
                      constraints.maxWidth,
                      _Columns.maxWidth,
                    );
                    final wide = width >= _Columns.minWidth;
                    final measured =
                        widget.impacts?.recordings.isNotEmpty ?? false;
                    final largest = items.fold<int>(
                      1,
                      (m, i) => math.max(m, i.memoryBytes.toInt()),
                    );
                    Widget row(StartupItem item) => _StartupRow(
                      key: ValueKey(item.id),
                      item: item,
                      wide: wide,
                      measured: measured,
                      fraction: item.memoryBytes.toInt() / largest,
                      busy: _busy.contains(item.id),
                      switched: _switched.contains(item.id),
                      cost: widget.impacts?.costOf(item.id),
                      onChanged: (on) => _toggle(item, on),
                    );
                    return RefreshIndicator(
                      onRefresh: _refresh,
                      child: ListView(
                        padding: EdgeInsets.fromLTRB(
                          (constraints.maxWidth - width) / 2,
                          0,
                          (constraints.maxWidth - width) / 2,
                          16,
                        ),
                        children: [
                          if (widget.impacts case final impacts?)
                            _ImpactStatus(
                              impacts: impacts,
                              onMeasureAtLogin: widget.onMeasureAtLogin,
                            ),
                          if (items.isEmpty)
                            const Padding(
                              padding: EdgeInsets.all(32),
                              child: Center(
                                child: Text('Nothing starts by itself.'),
                              ),
                            ),
                          if (atLogin.isNotEmpty)
                            _SectionHeader(
                              title: 'At login',
                              items: atLogin,
                              wide: wide,
                              measured: measured,
                            ),
                          for (final i in atLogin) row(i),
                          if (later.isNotEmpty) ...[
                            _SectionHeader(
                              title: 'In the background',
                              subtitle: 'On a schedule or when needed',
                              items: later,
                              wide: wide,
                              measured: measured,
                            ),
                            for (final i in later) row(i),
                          ],
                        ],
                      ),
                    );
                  },
                ),
        ),
      ],
    );
  }
}

/// The title, what starts at login in one line, and the actions, laid out
/// like the header of the other tabs.
class _Header extends StatelessWidget {
  const _Header({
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
    final muted = theme.colorScheme.onSurfaceVariant;
    final on = items.where((i) => i.enabled).toList();
    final memory = on.fold<int>(0, (s, i) => s + i.memoryBytes.toInt());
    final summary = items.isEmpty
        ? null
        : '${on.length} of ${items.length} on at login'
              '${memory > 0 ? ' · ${formatBytes(memory)} in use' : ''}';
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 10, 12, 10),
      child: Row(
        children: [
          Tooltip(
            message:
                'Switching one off keeps it from starting next time. '
                'Nothing is removed, and what runs now keeps running.',
            child: Text('Startup apps', style: theme.textTheme.titleLarge),
          ),
          const SizedBox(width: 16),
          if (summary != null)
            Expanded(
              child: Text(
                summary,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.bodyMedium?.copyWith(color: muted),
              ),
            )
          else
            const Spacer(),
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
      padding: const EdgeInsets.fromLTRB(20, 12, 12, 0),
      child: Row(
        children: [
          Icon(
            Icons.timer_outlined,
            size: 18,
            color: theme.colorScheme.onSurfaceVariant,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              text,
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ),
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

String _cpuNow(double percent) =>
    percent > 0 && percent < 1 ? '<1%' : '${percent.round()}%';

/// Column widths of the wide layout, shared by headers and rows.
abstract final class _Columns {
  static const minWidth = 860.0;

  /// Wider than this, the list stays centred so rows remain easy to follow.
  static const maxWidth = 1280.0;
  static const impact = 120.0;
  static const cpu = 64.0;
  static const memory = 84.0;
  static const disk = 84.0;

  /// The switch and the menu button.
  static const actions = 112.0;
}

/// A group title like Clean up's, with column names on wide layouts.
class _SectionHeader extends StatelessWidget {
  const _SectionHeader({
    required this.title,
    required this.items,
    required this.wide,
    required this.measured,
    this.subtitle,
  });

  final bool measured;
  final String title;
  final String? subtitle;
  final List<StartupItem> items;
  final bool wide;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final label = theme.textTheme.labelSmall?.copyWith(
      letterSpacing: .5,
      color: theme.colorScheme.onSurfaceVariant,
    );
    Widget column(String text, double width) => SizedBox(
      width: width,
      child: Text(text, textAlign: TextAlign.end, style: label),
    );
    final heading = Tooltip(
      message: subtitle ?? '',
      child: Text(title, style: theme.textTheme.titleMedium),
    );
    if (!wide) {
      return Padding(
        padding: const EdgeInsets.fromLTRB(16, 20, 16, 4),
        child: Row(children: [heading]),
      );
    }
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 20, 8, 4),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.end,
        children: [
          Expanded(child: heading),
          if (measured) column('Impact', _Columns.impact),
          column('CPU', _Columns.cpu),
          column('Memory', _Columns.memory),
          column('Disk', _Columns.disk),
          const SizedBox(width: _Columns.actions),
        ],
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

/// One startup item: who made it and where it is registered, with a bar
/// for its memory like Clean up's sizes, then what it costs and a switch.
class _StartupRow extends StatelessWidget {
  const _StartupRow({
    super.key,
    required this.item,
    required this.wide,
    required this.measured,
    required this.fraction,
    required this.busy,
    required this.switched,
    required this.onChanged,
    this.cost,
  });

  final StartupItem item;
  final bool wide;

  /// Whether any login was measured, so the impact column shows.
  final bool measured;

  /// Its memory as a share of the largest item's.
  final double fraction;
  final bool busy;
  final bool switched;
  final ItemStartupCost? cost;
  final ValueChanged<bool> onChanged;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final muted = theme.textTheme.bodySmall?.copyWith(
      color: scheme.onSurfaceVariant,
    );
    final running = item.running > 0;
    final details = [
      if (item.publisher != null) item.publisher!,
      startupSource(item),
      if (item.trigger == StartupTrigger.periodic) 'on a schedule',
      if (item.trigger == StartupTrigger.onDemand) 'when needed',
    ].join(' · ');
    final usage = !running
        ? 'Not running'
        : [
            'CPU ${_cpuNow(item.cpuPercent)}',
            formatBytes(item.memoryBytes.toInt()),
            if (item.ioBytes > BigInt.zero)
              '${formatBytes(item.ioBytes.toInt())} disk',
          ].join(' · ');
    final notes = [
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
          style: theme.textTheme.bodySmall?.copyWith(color: scheme.primary),
        ),
    ];
    final name = Tooltip(
      message: item.command,
      waitDuration: const Duration(milliseconds: 600),
      child: Text(
        item.name,
        overflow: TextOverflow.ellipsis,
        style: theme.textTheme.bodyLarge,
      ),
    );
    final bar = ClipRRect(
      borderRadius: BorderRadius.circular(2),
      child: LinearProgressIndicator(
        value: running ? fraction.clamp(0.0, 1.0) : 0,
        minHeight: 4,
        backgroundColor: scheme.surfaceContainerHighest,
      ),
    );
    final main = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        name,
        if (running) ...[
          const SizedBox(height: 4),
          bar,
          const SizedBox(height: 4),
        ],
        Text(details, style: muted, overflow: TextOverflow.ellipsis),
        if (!wide) ...[
          Text(usage, style: muted, overflow: TextOverflow.ellipsis),
          if (cost case final cost?) _ImpactLine(cost: cost),
        ],
        ...notes,
      ],
    );
    Widget cell(double width, Widget child) => SizedBox(
      width: width,
      child: Align(alignment: Alignment.centerRight, child: child),
    );
    Widget number(String text, {String? tooltip}) {
      final t = Text(
        text,
        textAlign: TextAlign.end,
        style: running ? theme.textTheme.bodyMedium : muted,
      );
      return tooltip == null ? t : Tooltip(message: tooltip, child: t);
    }

    return Opacity(
      opacity: item.enabled ? 1 : .55,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 8, 8, 8),
        child: Row(
          children: [
            _Avatar(item: item),
            const SizedBox(width: 16),
            Expanded(child: main),
            if (wide) ...[
              const SizedBox(width: 16),
              if (measured)
                cell(
                  _Columns.impact,
                  cost == null
                      ? number('–', tooltip: 'Not measured at a login yet')
                      : _ImpactBadge(cost: cost!),
                ),
              cell(
                _Columns.cpu,
                number(
                  running ? _cpuNow(item.cpuPercent) : '–',
                  tooltip: running
                      ? '${formatCpuTime(item.cpuMs.toInt())} of CPU time '
                            'since it started'
                      : null,
                ),
              ),
              cell(
                _Columns.memory,
                number(
                  running ? formatBytes(item.memoryBytes.toInt()) : '–',
                  tooltip: item.running > 1
                      ? '${item.running} processes'
                      : null,
                ),
              ),
              cell(
                _Columns.disk,
                number(
                  running ? formatBytes(item.ioBytes.toInt()) : '–',
                  tooltip: running ? 'Read and written since it started' : null,
                ),
              ),
            ],
            SizedBox(
              width: _Columns.actions,
              child: Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [_switch(), _menu()],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _switch() {
    if (busy) {
      return const SizedBox(
        width: 52,
        child: Center(
          child: SizedBox.square(
            dimension: 20,
            child: CircularProgressIndicator(strokeWidth: 2),
          ),
        ),
      );
    }
    final String? hint = !item.canToggle
        ? 'SpaceMan can not switch this one'
        : item.needsAdmin
        ? (Platform.isMacOS
              ? 'Asks for your administrator password'
              : 'Asks for administrator permission')
        : null;
    return Tooltip(
      message: hint ?? (item.enabled ? 'Starts at login' : 'Off'),
      child: Switch(
        value: item.enabled,
        onChanged: item.canToggle ? onChanged : null,
      ),
    );
  }

  Widget _menu() {
    final program = item.program;
    final hasProgram = program != null && File(program).existsSync();
    final hasEntry = File(item.location).existsSync();
    return PopupMenuButton<_Action>(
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
    );
  }
}

/// The app's first letter, or a warning when something is off with it.
class _Avatar extends StatelessWidget {
  const _Avatar({required this.item});

  final StartupItem item;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    if (item.flags.isNotEmpty) {
      return SizedBox.square(
        dimension: 36,
        child: Icon(Icons.warning_amber_rounded, color: scheme.error),
      );
    }
    final letter = item.name.trim().isEmpty
        ? '?'
        : item.name.trim().characters.first.toUpperCase();
    return CircleAvatar(
      radius: 18,
      backgroundColor: scheme.secondaryContainer,
      foregroundColor: scheme.onSecondaryContainer,
      child: Text(letter),
    );
  }
}

Color _impactColor(ColorScheme scheme, StartupImpact impact) =>
    switch (impact) {
      StartupImpact.high => scheme.error,
      StartupImpact.medium => scheme.tertiary,
      StartupImpact.low => scheme.onSurfaceVariant,
    };

String _impactTooltip(ItemStartupCost cost) {
  final logins = cost.readings.length == 1
      ? 'the last login'
      : '${cost.readings.length} of the last ${cost.logins} logins';
  return 'Typical at $logins: ${formatCpuTime(cost.cpuMs)} CPU and '
      '${formatBytes(cost.ioBytes)} of disk use in the first two '
      'minutes, started ${cost.startedAfter} s after logging in.';
}

/// High, Medium or Low, in the impact column.
class _ImpactBadge extends StatelessWidget {
  const _ImpactBadge({required this.cost});

  final ItemStartupCost cost;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final impact = cost.impact;
    return Tooltip(
      message: _impactTooltip(cost),
      child: Text(
        impact.short,
        style: theme.textTheme.bodyMedium?.copyWith(
          color: _impactColor(theme.colorScheme, impact),
          fontWeight: FontWeight.w600,
        ),
      ),
    );
  }
}

/// The impact under the name on narrow layouts.
class _ImpactLine extends StatelessWidget {
  const _ImpactLine({required this.cost});

  final ItemStartupCost cost;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final impact = cost.impact;
    return Tooltip(
      message: _impactTooltip(cost),
      child: Text.rich(
        TextSpan(
          children: [
            TextSpan(
              text: impact.label,
              style: TextStyle(
                color: _impactColor(scheme, impact),
                fontWeight: FontWeight.w600,
              ),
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
