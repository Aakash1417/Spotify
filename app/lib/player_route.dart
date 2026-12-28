import 'package:material_ui/material_ui.dart';

/// Slides a page up from the bottom, and lets it be dragged back down to close.
class SwipeDownRoute extends PageRoute<void> {
  SwipeDownRoute({required this.builder});

  final WidgetBuilder builder;

  // While a finger moves the page it must follow exactly, without easing.
  bool _dragged = false;

  // The page underneath shows while this one is dragged.
  @override
  bool get opaque => false;

  @override
  bool get maintainState => true;

  @override
  Color? get barrierColor => null;

  @override
  String? get barrierLabel => null;

  @override
  Duration get transitionDuration => const Duration(milliseconds: 300);

  void _dragUpdate(DragUpdateDetails details, double height) {
    if (!isCurrent) return;
    _dragged = true;
    controller!.value -= details.primaryDelta! / height;
  }

  void _dragEnd(double velocity) {
    if (!isCurrent || !_dragged) return;
    if (velocity > 700 || (velocity > -700 && controller!.value < 0.7)) {
      navigator!.pop();
    } else {
      controller!.forward().whenComplete(() => _dragged = false);
    }
  }

  @override
  Widget buildPage(
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
  ) => GestureDetector(
    onVerticalDragUpdate: (details) =>
        _dragUpdate(details, MediaQuery.sizeOf(context).height),
    onVerticalDragEnd: (details) => _dragEnd(details.primaryVelocity ?? 0),
    onVerticalDragCancel: () => _dragEnd(0),
    child: builder(context),
  );

  @override
  Widget buildTransitions(
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
    Widget child,
  ) => AnimatedBuilder(
    animation: animation,
    builder: (context, child) {
      final shown = _dragged
          ? animation.value
          : Curves.easeOutCubic.transform(animation.value);
      return FractionalTranslation(
        translation: Offset(0, 1 - shown),
        child: child,
      );
    },
    child: child,
  );
}
