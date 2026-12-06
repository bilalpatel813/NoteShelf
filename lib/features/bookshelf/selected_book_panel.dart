import 'package:material_ui/material_ui.dart';

import '../../core/models/book.dart';

/// One action offered for the selected book.
@immutable
class BookActionSpec {
  const BookActionSpec({
    required this.id,
    required this.label,
    required this.icon,
    required this.onPressed,
    this.destructive = false,
  });

  /// Stable id (used for widget keys and tests), e.g. 'duplicate'.
  final String id;
  final String label;
  final IconData icon;

  /// Null disables the button (e.g. while that action is running).
  final VoidCallback? onPressed;
  final bool destructive;
}

/// Contextual action area for the single selected book.
///
/// It is shown by the shelf only while exactly one book is selected (the
/// shelf collapses it to zero height otherwise). It only presents actions: each
/// callback is the shelf's existing handler, so Delete keeps its confirmation
/// and Export keeps the existing export flow.
///
/// The actions scroll sideways, so the panel fits a 360 px phone as well as a
/// desktop window without wrapping into a tall block. Buttons use text labels
/// rather than tooltips so they do not duplicate the app-bar tooltips.
class SelectedBookPanel extends StatelessWidget {
  const SelectedBookPanel({
    super.key,
    required this.book,
    required this.actions,
  });

  final Book book;
  final List<BookActionSpec> actions;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Semantics(
      container: true,
      label: 'Actions for ${book.title}',
      child: Material(
        key: const ValueKey('selected-book-panel'),
        elevation: 8,
        color: scheme.surfaceContainerHigh,
        child: SafeArea(
          top: false,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 6),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  book.title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(context).textTheme.titleSmall,
                ),
                const SizedBox(height: 2),
                SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: Row(
                    children: [
                      for (final a in actions)
                        Padding(
                          padding: const EdgeInsets.only(right: 4),
                          child: TextButton.icon(
                            key: ValueKey('book-action:${a.id}'),
                            onPressed: a.onPressed,
                            style: a.destructive
                                ? TextButton.styleFrom(
                                    foregroundColor: scheme.error,
                                  )
                                : null,
                            icon: Icon(a.icon, size: 20),
                            label: Text(a.label),
                          ),
                        ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
