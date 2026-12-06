/// Guided "New book" flow: details -> theme -> cover -> preview & create.
///
/// Nothing is written until the final Create action: the wizard only collects a
/// [NewBookRequest] and hands it to [NewBookWizard.onCreate] (the existing
/// repository). Cancelling, going back and the preview never touch storage, so
/// no half-made book can exist.
///
/// Reused, not reinvented: [CoverDesignForm] (the Customize-cover fields),
/// [BookCoverView] / [BookCard] (shelf rendering), [ReaderPageSurface] (reader
/// pages) and the existing [BookDesign] presets.
library;

import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../../core/contracts/contracts.dart';
import '../../core/models/book.dart';
import '../../core/models/book_design.dart';
import '../../core/theme/app_theme.dart';
import '../reader/reader_models.dart' show TypographySettings;
import '../reader/reader_page_surface.dart';
import 'book_card.dart';
import 'cover_editor.dart';

/// Creates the book. Throws on failure; the wizard keeps all input and shows
/// the error so the user can retry.
typedef CreateBook = Future<Book> Function(NewBookRequest request);

/// A storage folder chosen by the user: the ref the store needs (a Windows
/// path or an Android SAF URI) and a name that is safe to show.
class PickedFolder {
  const PickedFolder({required this.ref, required this.label});
  final String ref;
  final String label;
}

/// Opens the platform folder picker and validates the pick. Null = cancelled;
/// throws when the folder cannot be used (the wizard shows the message).
typedef FolderPicker = Future<PickedFolder?> Function();

enum WizardStep {
  details('Details'),
  theme('Theme'),
  cover('Cover'),
  preview('Preview');

  const WizardStep(this.label);
  final String label;
}

enum PreviewMode { closed, twoPage, singlePage }

/// Pushes the wizard. Resolves to the created book, or null if cancelled.
Future<Book?> showNewBookWizard(
  BuildContext context, {
  required CreateBook onCreate,
  Future<String?> Function()? pickImage,
  FolderPicker? pickFolder,
  List<String> subjectSuggestions = const [],
  String Function(Object error)? describeError,
}) =>
    Navigator.of(context).push<Book>(
      MaterialPageRoute<Book>(
        fullscreenDialog: true,
        builder: (_) => NewBookWizard(
          onCreate: onCreate,
          pickImage: pickImage,
          pickFolder: pickFolder,
          subjectSuggestions: subjectSuggestions,
          describeError: describeError,
        ),
      ),
    );

const _themeBlurb = <BookTheme, String>{
  BookTheme.basic: 'Classic leather cover and cream paper.',
  BookTheme.medieval: 'Ornate frame, quill and parchment.',
  BookTheme.minecraft: 'Blocky grass top and pixel texture.',
  BookTheme.diary: 'Ribbon bookmark and ruled pages.',
  BookTheme.pixelated: 'Retro pixel star on a grid.',
};

class NewBookWizard extends StatefulWidget {
  const NewBookWizard({
    super.key,
    required this.onCreate,
    this.pickImage,
    this.pickFolder,
    this.subjectSuggestions = const [],
    this.describeError,
  });

  final CreateBook onCreate;
  final Future<String?> Function()? pickImage;

  /// When set, the preview step offers a storage-location choice. Null keeps
  /// the app's own storage with no extra UI.
  final FolderPicker? pickFolder;
  final List<String> subjectSuggestions;
  final String Function(Object error)? describeError;

  @override
  State<NewBookWizard> createState() => _NewBookWizardState();
}

class _NewBookWizardState extends State<NewBookWizard> {
  // All wizard state lives here, so moving between steps never loses input.
  final _title = TextEditingController();
  final _subject = TextEditingController();
  final _subtitle = TextEditingController();
  final _author = TextEditingController();

  WizardStep _step = WizardStep.details;
  PreviewMode _previewMode = PreviewMode.closed;
  CoverFormValue _cover = CoverFormValue(
    design: BookDesign.preset(BookTheme.basic),
    color: themeCoverColor(BookTheme.basic),
  );
  String? _titleError;
  String? _createError;
  bool _creating = false;
  bool _pickingArtwork = false;

  /// Chosen storage folder (null = app storage) and any picker error.
  PickedFolder? _folder;
  String? _folderError;
  bool _pickingFolder = false;

  @override
  void dispose() {
    _title.dispose();
    _subject.dispose();
    _subtitle.dispose();
    _author.dispose();
    super.dispose();
  }

  // ------------------------------------------------------------------ model

  String get _subjectValue {
    final s = _subject.text.trim();
    return s.isEmpty ? 'General' : s;
  }

  /// The design as it will be stored: preset choices + the typed text.
  BookDesign get _design => _cover.design.copyWith(
        subtitle: _subtitle.text.trim(),
        author: _author.text.trim(),
      );

  Book _previewBookFor(BookDesign design, int color, String? image) {
    final t = _title.text.trim();
    return Book(
      id: 'preview',
      title: t.isEmpty ? 'Untitled' : t,
      subject: _subjectValue,
      folderRef: 'preview://new-book',
      cover: BookCoverRef(imagePath: image, colorValue: color, design: design),
      pageCount: 1,
    );
  }

  Book get _previewBook => _previewBookFor(_design, _cover.color, _cover.image);

  NewBookRequest _request() => NewBookRequest(
        title: _title.text.trim(),
        subject: _subjectValue,
        coverColorValue: _cover.color,
        coverImagePath: _cover.image,
        design: _design,
        parentFolderRef: _folder?.ref,
      );

  Future<void> _chooseFolder() async {
    final pick = widget.pickFolder;
    if (pick == null || _pickingFolder || _creating) return;
    setState(() {
      _pickingFolder = true;
      _folderError = null;
    });
    try {
      final f = await pick();
      if (!mounted) return;
      // Cancelling keeps whatever was chosen before.
      if (f != null) setState(() => _folder = f);
    } catch (e) {
      if (!mounted) return;
      // A folder that cannot be used is reported; the previous choice stays
      // and nothing falls back to another place on its own.
      setState(() => _folderError = (widget.describeError ?? _defaultError)(e));
    } finally {
      if (mounted) setState(() => _pickingFolder = false);
    }
  }

  Widget _locationCard() {
    final theme = Theme.of(context);
    return Card(
      key: const ValueKey('wizard-location'),
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                const Icon(Icons.folder_outlined),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    'Stored in: ${_folder?.label ?? 'App storage (default)'}',
                    key: const ValueKey('wizard-location-label'),
                    style: theme.textTheme.titleSmall,
                  ),
                ),
              ],
            ),
            if (_folderError != null) ...[
              const SizedBox(height: 6),
              Text(
                '${_folderError!} Choose another folder, or use app storage.',
                key: const ValueKey('wizard-location-error'),
                style: TextStyle(color: theme.colorScheme.error),
              ),
            ],
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              children: [
                OutlinedButton.icon(
                  key: const ValueKey('wizard-choose-folder'),
                  onPressed: _pickingFolder || _creating ? null : _chooseFolder,
                  icon: const Icon(Icons.folder_open),
                  label: const Text('Choose folder…'),
                ),
                if (_folder != null || _folderError != null)
                  TextButton(
                    key: const ValueKey('wizard-use-app-storage'),
                    onPressed: _creating
                        ? null
                        : () => setState(() {
                              _folder = null;
                              _folderError = null;
                            }),
                    child: const Text('Use app storage'),
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  // ------------------------------------------------------------- navigation

  bool _validateTitle() {
    final ok = _title.text.trim().isNotEmpty;
    setState(() => _titleError = ok ? null : 'A title is required');
    return ok;
  }

  void _goTo(WizardStep target) {
    if (_creating || _pickingArtwork) return;
    // Going forward is only allowed from a valid first step.
    if (target.index > WizardStep.details.index && !_validateTitle()) {
      setState(() => _step = WizardStep.details);
      return;
    }
    setState(() => _step = target);
  }

  void _next() {
    if (_step.index < WizardStep.values.length - 1) {
      _goTo(WizardStep.values[_step.index + 1]);
    }
  }

  void _back() {
    if (_step.index > 0) _goTo(WizardStep.values[_step.index - 1]);
  }

  void _chooseTheme(BookTheme theme) {
    if (theme == _cover.design.theme) return; // keep any customisation
    setState(() {
      _cover = CoverFormValue(
        design: BookDesign.preset(theme),
        color: themeCoverColor(theme),
        image: _cover.image,
      );
    });
  }

  // ----------------------------------------------------------------- create

  Future<void> _create() async {
    if (_creating || _pickingArtwork) return; // blocks repeated taps/clicks
    if (!_validateTitle()) {
      setState(() => _step = WizardStep.details);
      return;
    }
    setState(() {
      _creating = true;
      _createError = null;
    });
    try {
      final book = await widget.onCreate(_request());
      if (!mounted) return;
      // _creating stays true: the route is closing and must not run twice.
      Navigator.of(context).pop(book);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _creating = false;
        _createError = (widget.describeError ?? _defaultError)(e);
      });
    }
  }

  static String _defaultError(Object e) => 'Something went wrong: $e';

  // ------------------------------------------------------------------ build

  @override
  Widget build(BuildContext context) {
    final wide = MediaQuery.sizeOf(context).width >= 640;
    final index = _step.index;
    final last = _step == WizardStep.preview;
    return PopScope(
      canPop: !_creating,
      child: Scaffold(
        appBar: AppBar(
          leading: CloseButton(
            onPressed: _creating ? null : () => Navigator.of(context).pop(),
          ),
          title: const Text('New book'),
        ),
        body: SafeArea(
          child: Column(
            children: [
              _header(index),
              Expanded(
                child: SingleChildScrollView(
                  padding: EdgeInsets.fromLTRB(
                      wide ? 32 : 16, 8, wide ? 32 : 16, 24),
                  child: Center(
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 760),
                      child: switch (_step) {
                        WizardStep.details => _detailsStep(),
                        WizardStep.theme => _themeStep(),
                        WizardStep.cover => _coverStep(wide),
                        WizardStep.preview => _previewStep(wide),
                      },
                    ),
                  ),
                ),
              ),
              if (_createError != null) _errorBanner(),
              _footer(last),
            ],
          ),
        ),
      ),
    );
  }

  Widget _header(int index) {
    final total = WizardStep.values.length;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
      child: Semantics(
        container: true,
        label: 'Step ${index + 1} of $total, ${_step.label}',
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            ExcludeSemantics(
              child: Text(
                'Step ${index + 1} of $total · ${_step.label}',
                style: Theme.of(context).textTheme.labelLarge,
              ),
            ),
            const SizedBox(height: 6),
            Row(
              children: [
                for (final s in WizardStep.values)
                  Expanded(
                    child: Padding(
                      padding: const EdgeInsets.only(right: 4),
                      child: InkWell(
                        key: ValueKey('wizard-step:${s.name}'),
                        // Earlier steps are always reachable; later ones only
                        // through Next, so required fields are checked first.
                        onTap: s.index < index ? () => _goTo(s) : null,
                        child: Padding(
                          padding: const EdgeInsets.symmetric(vertical: 6),
                          child: LinearProgressIndicator(
                            value: s.index <= index ? 1 : 0,
                            minHeight: 4,
                          ),
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _errorBanner() => Semantics(
        liveRegion: true,
        child: Container(
          width: double.infinity,
          color: Theme.of(context).colorScheme.errorContainer,
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
          child: Text(
            '${_createError!}\nNothing was lost: your choices are still here. '
            'Try again, or go back to change them.',
            style: TextStyle(
              color: Theme.of(context).colorScheme.onErrorContainer,
            ),
          ),
        ),
      );

  Widget _footer(bool last) => Material(
        elevation: 4,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
          child: Row(
            children: [
              if (_step.index > 0)
                TextButton.icon(
                  key: const ValueKey('wizard-back'),
                  onPressed: _creating ? null : _back,
                  icon: const Icon(Icons.arrow_back),
                  label: const Text('Back'),
                ),
              const Spacer(),
              if (!last)
                FilledButton.icon(
                  key: const ValueKey('wizard-next'),
                  onPressed: (_creating || _pickingArtwork) ? null : _next,
                  icon: const Icon(Icons.arrow_forward),
                  label: const Text('Next'),
                )
              else
                FilledButton.icon(
                  key: const ValueKey('wizard-create'),
                  onPressed: (_creating ||
                          _pickingArtwork ||
                          _pickingFolder ||
                          _folderError != null)
                      ? null
                      : _create,
                  icon: _creating
                      ? const SizedBox(
                          width: 16,
                          height: 16,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.check),
                  label: Text(_creating ? 'Creating…' : 'Create book'),
                ),
            ],
          ),
        ),
      );

  // ------------------------------------------------------------ step 1: info

  Widget _detailsStep() => Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            'Name your book',
            style: Theme.of(context).textTheme.titleLarge,
          ),
          const SizedBox(height: 12),
          TextField(
            key: const ValueKey('wizard-title'),
            controller: _title,
            autofocus: true,
            textInputAction: TextInputAction.next,
            decoration: InputDecoration(
              labelText: 'Title',
              errorText: _titleError,
            ),
            onChanged: (_) => setState(() => _titleError = null),
            onSubmitted: (_) => _next(),
          ),
          const SizedBox(height: 12),
          TextField(
            key: const ValueKey('wizard-subject'),
            controller: _subject,
            textInputAction: TextInputAction.next,
            decoration: const InputDecoration(
              labelText: 'Subject',
              hintText: 'General',
            ),
            onChanged: (_) => setState(() {}),
          ),
          if (widget.subjectSuggestions.isNotEmpty) ...[
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              runSpacing: 4,
              children: [
                for (final s in widget.subjectSuggestions)
                  ActionChip(
                    label: Text(s),
                    onPressed: () => setState(() => _subject.text = s),
                  ),
              ],
            ),
          ],
          const SizedBox(height: 12),
          TextField(
            key: const ValueKey('wizard-subtitle'),
            controller: _subtitle,
            textInputAction: TextInputAction.done,
            decoration: const InputDecoration(
              labelText: 'Subtitle (optional)',
            ),
            onChanged: (_) => setState(() {}),
            onSubmitted: (_) => _next(),
          ),
        ],
      );

  // ----------------------------------------------------------- step 2: theme

  Widget _themeStep() => Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            'Choose a theme',
            style: Theme.of(context).textTheme.titleLarge,
          ),
          const SizedBox(height: 4),
          Text(
            'Sets the cover and the look of every page. '
            'Changing it later resets the cover style you picked.',
            style: Theme.of(context).textTheme.bodySmall,
          ),
          const SizedBox(height: 16),
          Wrap(
            alignment: WrapAlignment.center,
            spacing: 16,
            runSpacing: 16,
            children: [
              for (final theme in BookTheme.values)
                _ThemeChoice(
                  theme: theme,
                  blurb: _themeBlurb[theme]!,
                  selected: theme == _cover.design.theme,
                  book: _previewBookFor(
                    BookDesign.preset(theme).copyWith(
                      subtitle: _subtitle.text.trim(),
                      author: _author.text.trim(),
                    ),
                    themeCoverColor(theme),
                    null,
                  ),
                  onTap: () => _chooseTheme(theme),
                ),
            ],
          ),
        ],
      );

  // ----------------------------------------------------------- step 3: cover

  Widget _coverStep(bool wide) {
    final preview = Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        SizedBox(
          key: const ValueKey('wizard-cover-preview'),
          width: 150,
          height: 225,
          child: MediaQuery.withNoTextScaling(
            child: BookCoverView(book: _previewBook, width: 150),
          ),
        ),
        const SizedBox(height: 8),
        Text(
          'Theme: ${themeLabel(_cover.design.theme)}',
          style: Theme.of(context).textTheme.labelMedium,
        ),
        TextButton(
          onPressed: () => _goTo(WizardStep.theme),
          child: const Text('Change theme'),
        ),
      ],
    );
    final form = CoverDesignForm(
      title: _title,
      subtitle: _subtitle,
      author: _author,
      value: _cover,
      showTheme: false, // chosen in the previous step
      titleError: _titleError,
      pickImage: widget.pickImage,
      onChanged: (v) => setState(() => _cover = v),
      onTextChanged: () => setState(() => _titleError = null),
      onPickingChanged: (busy) {
        if (mounted) setState(() => _pickingArtwork = busy);
      },
    );
    final heading = Text(
      'Design the cover',
      style: Theme.of(context).textTheme.titleLarge,
    );
    if (wide) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          heading,
          const SizedBox(height: 12),
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              preview,
              const SizedBox(width: 32),
              Expanded(child: form),
            ],
          ),
        ],
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        heading,
        const SizedBox(height: 12),
        Center(child: preview),
        const SizedBox(height: 8),
        form,
      ],
    );
  }

  // --------------------------------------------------------- step 4: preview

  Widget _previewStep(bool wide) {
    final reduce = MediaQuery.disableAnimationsOf(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          'Preview your book',
          style: Theme.of(context).textTheme.titleLarge,
        ),
        const SizedBox(height: 4),
        Text(
          '${_previewBook.title} · $_subjectValue · '
          '${themeLabel(_cover.design.theme)} theme',
          style: Theme.of(context).textTheme.bodyMedium,
        ),
        const SizedBox(height: 12),
        SegmentedButton<PreviewMode>(
          key: const ValueKey('wizard-preview-modes'),
          showSelectedIcon: false,
          segments: [
            ButtonSegment(
              value: PreviewMode.closed,
              label: const Text('Closed'),
              icon: wide ? const Icon(Icons.book_outlined) : null,
            ),
            ButtonSegment(
              value: PreviewMode.twoPage,
              label: const Text('Two pages'),
              icon: wide ? const Icon(Icons.auto_stories_outlined) : null,
            ),
            ButtonSegment(
              value: PreviewMode.singlePage,
              label: const Text('One page'),
              icon: wide ? const Icon(Icons.description_outlined) : null,
            ),
          ],
          selected: {_previewMode},
          onSelectionChanged: (s) => setState(() => _previewMode = s.first),
        ),
        const SizedBox(height: 16),
        AnimatedSwitcher(
          duration: reduce ? Duration.zero : const Duration(milliseconds: 220),
          child: KeyedSubtree(
            key: ValueKey(_previewMode),
            child: switch (_previewMode) {
              PreviewMode.closed => _closedPreview(),
              PreviewMode.twoPage => _twoPagePreview(),
              PreviewMode.singlePage => _singlePagePreview(),
            },
          ),
        ),
        if (widget.pickFolder != null) ...[
          const SizedBox(height: 16),
          _locationCard(),
        ],
        const SizedBox(height: 12),
        Text(
          'Preview only. Nothing is saved until you create the book.',
          textAlign: TextAlign.center,
          style: Theme.of(context).textTheme.bodySmall,
        ),
      ],
    );
  }

  /// The real shelf card, inert: no taps, focus or hero.
  Widget _closedPreview() {
    final palette = ShelfPalette.of(context);
    return Center(
      child: DecoratedBox(
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(12),
          gradient: LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: [palette.wallTop, palette.wallBottom],
          ),
        ),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(32, 28, 32, 12),
          child: Semantics(
            label: 'Closed book preview',
            child: HeroMode(
              enabled: false,
              child: ExcludeFocus(
                child: IgnorePointer(
                  child: BookCard(
                    book: _previewBook,
                    width: 200,
                    selected: false,
                    desktop: false,
                    onTap: () {},
                    onOpen: () {},
                    onContextMenu: (_) {},
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _twoPagePreview() => Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 720),
          child: Semantics(
            label: 'Open book preview, two pages',
            child: AspectRatio(
              aspectRatio: 1.5,
              child: DecoratedBox(
                decoration: BoxDecoration(
                  color: Color(_cover.color),
                  borderRadius: BorderRadius.circular(8),
                  boxShadow: const [
                    BoxShadow(
                      color: Colors.black38,
                      blurRadius: 14,
                      offset: Offset(0, 6),
                    ),
                  ],
                ),
                child: Padding(
                  padding: const EdgeInsets.all(8),
                  child: Row(
                    children: [
                      Expanded(
                        child: ReaderPageSurface(
                          design: _design,
                          leftSide: true,
                          child: const _PreviewPageContent(number: 1),
                        ),
                      ),
                      // An odd, single-page book shows a blank right page,
                      // exactly like the reader does.
                      Expanded(
                        child: ReaderPageSurface(
                          design: _design,
                          blank: true,
                          child: const SizedBox.expand(),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      );

  Widget _singlePagePreview() => Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 380),
          child: Semantics(
            label: 'Single page preview',
            child: AspectRatio(
              aspectRatio: 0.75,
              child: DecoratedBox(
                decoration: const BoxDecoration(
                  boxShadow: [
                    BoxShadow(
                      color: Colors.black26,
                      blurRadius: 12,
                      offset: Offset(0, 5),
                    ),
                  ],
                ),
                child: ReaderPageSurface(
                  design: _design,
                  child: const _PreviewPageContent(number: 1),
                ),
              ),
            ),
          ),
        ),
      );
}

/// What the first page of a new book shows: its heading and a writing hint.
/// The real page is created empty; this is only a stand-in for the preview.
class _PreviewPageContent extends StatelessWidget {
  const _PreviewPageContent({required this.number});

  final int number;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
        builder: (context, box) {
          final size = math.max(9.0, math.min(18.0, box.maxWidth / 16));
          final muted = Theme.of(context).colorScheme.onSurface.withValues(
                alpha: 0.5,
              );
          final base = const TypographySettings().toTextStyle(context);
          return Padding(
            padding: EdgeInsets.all(math.max(12.0, box.maxWidth * 0.1)),
            child: ClipRect(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    'Page $number',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    textScaler: TextScaler.noScaling,
                    style: base.copyWith(
                      fontSize: size * 1.2,
                      fontWeight: FontWeight.w700,
                      color: muted,
                    ),
                  ),
                  SizedBox(height: size * 0.6),
                  Text(
                    'Start writing here…',
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    textScaler: TextScaler.noScaling,
                    style: base.copyWith(fontSize: size, color: muted),
                  ),
                ],
              ),
            ),
          );
        },
      );
}

class _ThemeChoice extends StatelessWidget {
  const _ThemeChoice({
    required this.theme,
    required this.blurb,
    required this.selected,
    required this.book,
    required this.onTap,
  });

  final BookTheme theme;
  final String blurb;
  final bool selected;
  final Book book;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Semantics(
      button: true,
      selected: selected,
      inMutuallyExclusiveGroup: true,
      label: '${themeLabel(theme)} theme. $blurb',
      onTap: onTap,
      child: ExcludeSemantics(
        child: InkWell(
          key: ValueKey('wizard-theme:${theme.name}'),
          onTap: onTap,
          borderRadius: BorderRadius.circular(12),
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 150),
            width: 156,
            padding: const EdgeInsets.all(10),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(12),
              border: Border.all(
                color: selected ? scheme.primary : scheme.outlineVariant,
                width: selected ? 3 : 1,
              ),
            ),
            child: Column(
              children: [
                SizedBox(
                  width: 104,
                  height: 156,
                  child: MediaQuery.withNoTextScaling(
                    child: BookCoverView(book: book, width: 104),
                  ),
                ),
                const SizedBox(height: 8),
                Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    if (selected)
                      Padding(
                        padding: const EdgeInsets.only(right: 4),
                        child: Icon(
                          Icons.check_circle,
                          size: 16,
                          color: scheme.primary,
                        ),
                      ),
                    Text(
                      themeLabel(theme),
                      style: Theme.of(context).textTheme.titleSmall,
                    ),
                  ],
                ),
                const SizedBox(height: 2),
                Text(
                  blurb,
                  textAlign: TextAlign.center,
                  style: Theme.of(context).textTheme.bodySmall,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
