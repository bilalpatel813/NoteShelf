import 'package:material_ui/material_ui.dart';

import '../../core/models/book.dart';
import '../../core/models/book_design.dart';
import 'book_card.dart';

/// Default cover colour for each theme preset. Shared by the cover editor and
/// the new-book wizard so both agree on what choosing a theme means.
int themeCoverColor(BookTheme theme) => switch (theme) {
      BookTheme.basic => 0xFF7A2E2E,
      BookTheme.medieval => 0xFF68432F,
      BookTheme.minecraft => 0xFF795237,
      BookTheme.diary => 0xFFB66B76,
      BookTheme.pixelated => 0xFF344D70,
    };

String themeLabel(BookTheme theme) => _label(theme.name);

/// The editable, non-text parts of a cover. Text (title, subtitle, author)
/// lives in the controllers the owner passes to [CoverDesignForm].
@immutable
class CoverFormValue {
  const CoverFormValue({required this.design, required this.color, this.image});

  final BookDesign design;
  final int color;
  final String? image;

  CoverFormValue copyWith({
    BookDesign? design,
    int? color,
    String? image,
    bool clearImage = false,
  }) =>
      CoverFormValue(
        design: design ?? this.design,
        color: color ?? this.color,
        image: clearImage ? null : (image ?? this.image),
      );
}

/// The cover fields, without a dialog or preview around them. Used by
/// [CoverEditor] (Customize cover) and by the new-book wizard, so there is one
/// cover editor, not two.
///
/// The owner holds the state: this widget reports every change through
/// [onChanged] (design/colour/artwork) and [onTextChanged] (the text fields),
/// so the owner can redraw a live preview.
class CoverDesignForm extends StatefulWidget {
  const CoverDesignForm({
    super.key,
    required this.title,
    required this.subtitle,
    required this.author,
    required this.value,
    required this.onChanged,
    required this.onTextChanged,
    this.titleError,
    this.showTheme = true,
    this.pickImage,
    this.onPickingChanged,
  });

  final TextEditingController title, subtitle, author;
  final CoverFormValue value;
  final ValueChanged<CoverFormValue> onChanged;
  final VoidCallback onTextChanged;
  final String? titleError;

  /// The wizard chooses the theme in its own step, so it hides the dropdown.
  final bool showTheme;
  final Future<String?> Function()? pickImage;
  final ValueChanged<bool>? onPickingChanged;

  static const colors = <int, String>{
    0xFF7A2E2E: 'Burgundy',
    0xFF344A38: 'Forest green',
    0xFF344D70: 'Blue',
    0xFF684B70: 'Purple',
    0xFFB66B76: 'Rose',
    0xFF8A633E: 'Brown',
    0xFF313C44: 'Slate',
    0xFFE6D4AF: 'Cream',
  };

  @override
  State<CoverDesignForm> createState() => _CoverDesignFormState();
}

class _CoverDesignFormState extends State<CoverDesignForm> {
  String? artworkError;
  bool pickingImage = false;

  CoverFormValue get value => widget.value;
  BookDesign get design => value.design;

  void _design(BookDesign d) => widget.onChanged(value.copyWith(design: d));

  Future<void> chooseImage() async {
    setState(() {
      pickingImage = true;
      artworkError = null;
    });
    widget.onPickingChanged?.call(true);
    try {
      final picked = await widget.pickImage!();
      if (mounted && picked != null && picked.trim().isNotEmpty) {
        widget.onChanged(value.copyWith(image: picked));
      }
    } catch (e) {
      if (mounted) {
        setState(() => artworkError = 'Could not choose artwork: $e');
      }
    } finally {
      if (mounted) setState(() => pickingImage = false);
      widget.onPickingChanged?.call(false);
    }
  }

  @override
  Widget build(BuildContext context) => Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          TextField(
            controller: widget.title,
            decoration: InputDecoration(
              labelText: 'Title',
              errorText: widget.titleError,
            ),
            onChanged: (_) => widget.onTextChanged(),
          ),
          TextField(
            controller: widget.subtitle,
            decoration: const InputDecoration(labelText: 'Subtitle'),
            onChanged: (_) => widget.onTextChanged(),
          ),
          TextField(
            controller: widget.author,
            decoration: const InputDecoration(labelText: 'Author'),
            onChanged: (_) => widget.onTextChanged(),
          ),
          if (widget.showTheme) ...[
            const SizedBox(height: 12),
            DropdownButtonFormField<BookTheme>(
              isExpanded: true,
              initialValue: design.theme,
              decoration: const InputDecoration(labelText: 'Theme'),
              items: [
                for (final item in BookTheme.values)
                  DropdownMenuItem(value: item, child: Text(themeLabel(item))),
              ],
              onChanged: (theme) {
                if (theme == null) return;
                widget.onChanged(
                  value.copyWith(
                    design: BookDesign.preset(theme).copyWith(
                      subtitle: widget.subtitle.text,
                      author: widget.author.text,
                    ),
                    color: themeCoverColor(theme),
                  ),
                );
              },
            ),
          ],
          const SizedBox(height: 12),
          Text('Cover color', style: Theme.of(context).textTheme.labelLarge),
          Wrap(
            spacing: 4,
            children: [
              for (final c in CoverDesignForm.colors.keys)
                IconButton(
                  tooltip:
                      '${CoverDesignForm.colors[c]}${value.color == c ? ', selected' : ''}',
                  onPressed: () => widget.onChanged(value.copyWith(color: c)),
                  icon: Icon(
                    value.color == c ? Icons.check_circle : Icons.circle,
                    color: Color(c),
                  ),
                ),
            ],
          ),
          DropdownButtonFormField<CoverIcon>(
            key: ValueKey(design.icon),
            isExpanded: true,
            initialValue: design.icon,
            decoration: const InputDecoration(labelText: 'Icon'),
            items: [
              for (final item in CoverIcon.values)
                DropdownMenuItem(value: item, child: Text(_label(item.name))),
            ],
            onChanged: (v) {
              if (v != null) _design(design.copyWith(icon: v));
            },
          ),
          DropdownButtonFormField<CoverDecoration>(
            key: ValueKey(design.decoration),
            isExpanded: true,
            initialValue: design.decoration,
            decoration: const InputDecoration(labelText: 'Border / decoration'),
            items: [
              for (final item in CoverDecoration.values)
                DropdownMenuItem(value: item, child: Text(_label(item.name))),
            ],
            onChanged: (v) {
              if (v != null) _design(design.copyWith(decoration: v));
            },
          ),
          DropdownButtonFormField<BookTexture>(
            key: ValueKey(design.texture),
            isExpanded: true,
            initialValue: design.texture,
            decoration: const InputDecoration(labelText: 'Texture'),
            items: [
              for (final item in BookTexture.values)
                DropdownMenuItem(value: item, child: Text(_label(item.name))),
            ],
            onChanged: (v) {
              if (v != null) _design(design.copyWith(texture: v));
            },
          ),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('Decorative bookmark'),
            value: design.bookmark,
            onChanged: (v) => _design(design.copyWith(bookmark: v)),
          ),
          Wrap(
            spacing: 8,
            children: [
              if (widget.pickImage != null)
                OutlinedButton.icon(
                  onPressed: pickingImage ? null : chooseImage,
                  icon: const Icon(Icons.image_outlined),
                  label: const Text('Choose artwork'),
                ),
              if (value.image != null)
                TextButton(
                  onPressed: pickingImage
                      ? null
                      : () =>
                          widget.onChanged(value.copyWith(clearImage: true)),
                  child: const Text('Use generated cover'),
                ),
            ],
          ),
          if (value.image != null)
            const Text(
              'Artwork replaces the generated cover. Other choices still apply to pages.',
            ),
          if (artworkError != null)
            Text(
              artworkError!,
              style: TextStyle(color: Theme.of(context).colorScheme.error),
            ),
        ],
      );
}

/// Returns a draft only on Save; the caller owns persistence and error handling.
class CoverEditor extends StatefulWidget {
  const CoverEditor({super.key, required this.book, this.pickImage});
  final Book book;
  final Future<String?> Function()? pickImage;

  @override
  State<CoverEditor> createState() => _CoverEditorState();
}

class _CoverEditorState extends State<CoverEditor> {
  late final TextEditingController title, subtitle, author;
  late CoverFormValue value;
  String? error;
  bool picking = false;

  @override
  void initState() {
    super.initState();
    final design =
        widget.book.cover.design ?? BookDesign.preset(BookTheme.basic);
    value = CoverFormValue(
      design: design,
      color: widget.book.cover.colorValue,
      image: widget.book.cover.imagePath,
    );
    title = TextEditingController(text: widget.book.title);
    subtitle = TextEditingController(
      text: widget.book.cover.design?.subtitle ?? widget.book.subject,
    );
    author = TextEditingController(text: design.author);
  }

  @override
  void dispose() {
    title.dispose();
    subtitle.dispose();
    author.dispose();
    super.dispose();
  }

  Book get draft => widget.book.copyWith(
        title:
            title.text.trim().isEmpty ? widget.book.title : title.text.trim(),
        cover: BookCoverRef(
          imagePath: value.image,
          colorValue: value.color,
          design: value.design.copyWith(
            subtitle: subtitle.text.trim(),
            author: author.text.trim(),
          ),
        ),
      );

  @override
  Widget build(BuildContext context) => AlertDialog(
        title: const Text('Customize cover'),
        content: SizedBox(
          width: 520,
          child: SingleChildScrollView(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: [
                Center(
                  child: SizedBox(
                    width: 120,
                    height: 180,
                    child: MediaQuery.withNoTextScaling(
                      child: BookCoverView(book: draft, width: 120),
                    ),
                  ),
                ),
                const SizedBox(height: 16),
                CoverDesignForm(
                  title: title,
                  subtitle: subtitle,
                  author: author,
                  value: value,
                  titleError: error,
                  pickImage: widget.pickImage,
                  onChanged: (v) => setState(() => value = v),
                  onTextChanged: () => setState(() => error = null),
                  onPickingChanged: (busy) {
                    if (mounted) setState(() => picking = busy);
                  },
                ),
              ],
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: picking
                ? null
                : () {
                    if (title.text.trim().isEmpty) {
                      setState(() => error = 'A title is required');
                      return;
                    }
                    Navigator.pop(context, draft);
                  },
            child: const Text('Save'),
          ),
        ],
      );
}

String _label(String name) => '${name[0].toUpperCase()}${name.substring(1)}';
