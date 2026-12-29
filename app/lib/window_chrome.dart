// The Windows app has no system title bar: the app draws the minimize,
// maximize and close buttons itself, level with its own top row.

import 'package:material_ui/material_ui.dart';
import 'package:window_manager/window_manager.dart';

import 'desktop.dart';

const windowBarHeight = 48.0;
const windowButtonsWidth = 3 * 46.0;

Future<void> initWindowChrome() async {
  await windowManager.ensureInitialized();
  await windowManager.setTitleBarStyle(
    TitleBarStyle.hidden,
    windowButtonVisibility: false,
  );
  await windowManager.setMinimumSize(const Size(940, 600));
}

/// Puts the window buttons over every screen; for `MaterialApp.builder`.
Widget windowFrame(BuildContext context, Widget? child) {
  if (!isWindows) return child!;
  final media = MediaQuery.of(context);
  return DragToResizeArea(
    // Windows still handles the other edges itself.
    enableResizeEdges: const [
      ResizeEdge.topLeft,
      ResizeEdge.top,
      ResizeEdge.topRight,
    ],
    resizeEdgeSize: 5,
    child: Stack(
      children: [
        // Keeps app bars and pages clear of the buttons.
        MediaQuery(
          data: media.copyWith(
            padding: media.padding.copyWith(top: windowBarHeight),
          ),
          child: child!,
        ),
        const Positioned(top: 0, right: 0, child: _WindowButtons()),
      ],
    ),
  );
}

/// Lets the window be moved by the empty strip at the top of [child].
Widget draggablePage(Widget child) {
  if (!isWindows) return child;
  return Stack(
    fit: StackFit.expand,
    children: [
      child,
      const Positioned(
        top: 0,
        left: 0,
        right: 0,
        height: windowBarHeight,
        child: DragToMoveArea(child: SizedBox.expand()),
      ),
    ],
  );
}

class _WindowButtons extends StatefulWidget {
  const _WindowButtons();

  @override
  State<_WindowButtons> createState() => _WindowButtonsState();
}

class _WindowButtonsState extends State<_WindowButtons> with WindowListener {
  bool _maximized = false;

  @override
  void initState() {
    super.initState();
    windowManager.addListener(this);
    windowManager.isMaximized().then((maximized) {
      if (mounted) setState(() => _maximized = maximized);
    });
  }

  @override
  void dispose() {
    windowManager.removeListener(this);
    super.dispose();
  }

  @override
  void onWindowMaximize() => setState(() => _maximized = true);

  @override
  void onWindowUnmaximize() => setState(() => _maximized = false);

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: windowButtonsWidth,
      height: windowBarHeight,
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Expanded(
            child: WindowCaptionButton.minimize(
              brightness: Brightness.dark,
              onPressed: windowManager.minimize,
            ),
          ),
          Expanded(
            child: _maximized
                ? WindowCaptionButton.unmaximize(
                    brightness: Brightness.dark,
                    onPressed: windowManager.unmaximize,
                  )
                : WindowCaptionButton.maximize(
                    brightness: Brightness.dark,
                    onPressed: windowManager.maximize,
                  ),
          ),
          Expanded(
            child: WindowCaptionButton.close(
              brightness: Brightness.dark,
              onPressed: windowManager.close,
            ),
          ),
        ],
      ),
    );
  }
}
