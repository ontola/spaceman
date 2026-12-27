import 'dart:io';

import 'package:material_ui/material_ui.dart';

import '../desktop_integration.dart';
import 'logo.dart';

/// The top of the window when SpaceMan draws it itself (see
/// [DesktopIntegration.customTitleBar]): a strip to drag the window by,
/// the sidebar's colour running up into it. macOS puts its traffic lights
/// over the left of it; on Windows it ends in the caption buttons.
class TitleBar extends StatelessWidget {
  const TitleBar({super.key, required this.desktop, this.sidebarWidth});

  final DesktopIntegration desktop;

  /// Width of the sidebar below, which keeps its colour up here.
  final double? sidebarWidth;

  /// The traffic lights sit in a 28 point title bar; Windows' caption
  /// buttons are 32 pixels high.
  static double get height => Platform.isMacOS ? 28 : 32;

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<bool>(
    valueListenable: desktop.fullScreen,
    builder: (context, fullScreen, _) =>
        fullScreen ? const SizedBox.shrink() : _windowBar(context),
  );

  Widget _windowBar(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final windows = Platform.isWindows;
    final title = windows
        ? Row(
            children: [
              const SizedBox(width: 12),
              const SpaceManLogo(size: 16),
              const SizedBox(width: 8),
              Text(
                'SpaceMan',
                style: theme.textTheme.labelMedium?.copyWith(
                  color: scheme.onSurfaceVariant,
                ),
              ),
            ],
          )
        : const SizedBox.shrink();
    final side = sidebarWidth;
    return SizedBox(
      height: height,
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (side != null) ...[
            _Drag(
              desktop: desktop,
              child: ColoredBox(
                color: scheme.surfaceContainerLow,
                child: SizedBox(width: side, child: title),
              ),
            ),
            const VerticalDivider(width: 1),
          ],
          Expanded(
            child: _Drag(
              desktop: desktop,
              child: ColoredBox(
                color: side == null
                    ? scheme.surfaceContainerLow
                    : scheme.surface,
                child: side == null ? title : const SizedBox.expand(),
              ),
            ),
          ),
          if (windows)
            ColoredBox(
              color: side == null ? scheme.surfaceContainerLow : scheme.surface,
              child: _CaptionButtons(desktop: desktop),
            ),
        ],
      ),
    );
  }
}

/// A thin, invisible strip over the top edge of the content on macOS, where
/// the content runs up to the top of the window: drag it to move the window,
/// double-click it to zoom. Thin enough to stay clear of the headers' buttons.
class WindowDragStrip extends StatelessWidget {
  const WindowDragStrip({super.key, required this.desktop});

  final DesktopIntegration desktop;

  static const height = 8.0;

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<bool>(
    valueListenable: desktop.fullScreen,
    builder: (context, fullScreen, _) => fullScreen
        ? const SizedBox.shrink()
        : _Drag(
            desktop: desktop,
            child: const SizedBox(height: height),
          ),
  );
}

class _Drag extends StatelessWidget {
  const _Drag({required this.desktop, required this.child});

  final DesktopIntegration desktop;
  final Widget child;

  @override
  Widget build(BuildContext context) => GestureDetector(
    behavior: HitTestBehavior.opaque,
    onPanStart: (_) => desktop.startWindowDrag(),
    onDoubleTap: desktop.toggleMaximize,
    onSecondaryTap: Platform.isWindows ? desktop.showSystemMenu : null,
    child: child,
  );
}

/// Minimize, maximize or restore, and close, drawn like Windows 11's.
class _CaptionButtons extends StatelessWidget {
  const _CaptionButtons({required this.desktop});

  final DesktopIntegration desktop;

  @override
  Widget build(BuildContext context) => ValueListenableBuilder(
    valueListenable: desktop.maximized,
    builder: (context, maximized, _) => Row(
      children: [
        _CaptionButton(
          glyph: '\uE921',
          tooltip: 'Minimize',
          onPressed: desktop.minimize,
        ),
        _CaptionButton(
          glyph: maximized ? '\uE923' : '\uE922',
          tooltip: maximized ? 'Restore' : 'Maximize',
          onPressed: desktop.toggleMaximize,
        ),
        _CaptionButton(
          glyph: '\uE8BB',
          tooltip: 'Close',
          close: true,
          onPressed: desktop.close,
        ),
      ],
    ),
  );
}

class _CaptionButton extends StatefulWidget {
  const _CaptionButton({
    required this.glyph,
    required this.tooltip,
    required this.onPressed,
    this.close = false,
  });

  final String glyph;
  final String tooltip;
  final VoidCallback onPressed;
  final bool close;

  @override
  State<_CaptionButton> createState() => _CaptionButtonState();
}

class _CaptionButtonState extends State<_CaptionButton> {
  bool _hover = false;
  bool _down = false;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final Color background;
    final Color foreground;
    if (widget.close && (_hover || _down)) {
      background = _down ? const Color(0xFFC83C31) : const Color(0xFFC42B1C);
      foreground = Colors.white;
    } else {
      background = _down
          ? scheme.onSurface.withValues(alpha: .06)
          : _hover
          ? scheme.onSurface.withValues(alpha: .09)
          : Colors.transparent;
      foreground = scheme.onSurface;
    }
    return Semantics(
      button: true,
      label: widget.tooltip,
      child: MouseRegion(
        onEnter: (_) => setState(() => _hover = true),
        onExit: (_) => setState(() => _hover = _down = false),
        child: GestureDetector(
          onTapDown: (_) => setState(() => _down = true),
          onTapCancel: () => setState(() => _down = false),
          onTapUp: (_) => setState(() => _down = false),
          onTap: widget.onPressed,
          child: Container(
            width: 46,
            color: background,
            alignment: Alignment.center,
            child: Text(
              widget.glyph,
              style: TextStyle(
                fontFamily: 'Segoe Fluent Icons',
                fontFamilyFallback: const ['Segoe MDL2 Assets'],
                fontSize: 10,
                color: foreground,
              ),
            ),
          ),
        ),
      ),
    );
  }
}
