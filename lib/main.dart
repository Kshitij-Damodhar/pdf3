import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:pdfrx/pdfrx.dart';

import 'ink.dart';
import 'notebooks.dart';
import 'store.dart';
import 'toolbar.dart';
import 'tools.dart';

/// Light / dark / same-as-phone for the whole app.
final ValueNotifier<ThemeMode> appThemeMode =
    ValueNotifier<ThemeMode>(ThemeMode.system);

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await pdfrxFlutterInitialize();
  final s = await Store.readJson('settings.json');
  final t = (s['appTheme'] as int?) ?? 0;
  appThemeMode.value = ThemeMode.values[t >= 0 && t < 3 ? t : 0];
  runApp(const PdfNotesApp());
}

Future<void> showAppThemeDialog(BuildContext context) async {
  await showDialog<void>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: const Text('App theme'),
      content: ValueListenableBuilder<ThemeMode>(
        valueListenable: appThemeMode,
        builder: (_, mode, __) => Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            for (final e in const [
              (ThemeMode.system, 'Same as the tablet'),
              (ThemeMode.light, 'Light'),
              (ThemeMode.dark, 'Dark'),
            ])
              ListTile(
                title: Text(e.$2),
                trailing: mode == e.$1 ? const Icon(Icons.check) : null,
                onTap: () {
                  appThemeMode.value = e.$1;
                  Store.updateSettings({'appTheme': e.$1.index});
                },
              ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(ctx),
          child: const Text('Close'),
        ),
      ],
    ),
  );
}

class PdfNotesApp extends StatelessWidget {
  const PdfNotesApp({super.key});

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<ThemeMode>(
      valueListenable: appThemeMode,
      builder: (_, mode, __) => MaterialApp(
        title: 'PDF Notes',
        themeMode: mode,
        theme: ThemeData(colorSchemeSeed: Colors.indigo, useMaterial3: true),
        darkTheme: ThemeData(
          colorSchemeSeed: Colors.indigo,
          brightness: Brightness.dark,
          useMaterial3: true,
        ),
        home: const LibraryPage(),
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// Library: the list of PDFs kept inside the app
// ---------------------------------------------------------------------------

class LibraryPage extends StatefulWidget {
  const LibraryPage({super.key});

  @override
  State<LibraryPage> createState() => _LibraryPageState();
}

class _LibraryPageState extends State<LibraryPage>
    with SingleTickerProviderStateMixin {
  late final TabController _tabs = TabController(length: 2, vsync: this);
  List<File> _files = [];
  List<File> _books = [];
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _tabs.addListener(() {
      if (mounted) setState(() {});
    });
    _refresh();
  }

  @override
  void dispose() {
    _tabs.dispose();
    super.dispose();
  }

  Future<List<File>> _pdfsIn(Directory dir) async {
    final list = <File>[];
    await for (final e in dir.list()) {
      if (e is File && e.path.toLowerCase().endsWith('.pdf')) list.add(e);
    }
    list.sort((a, b) => b.lastModifiedSync().compareTo(a.lastModifiedSync()));
    return list;
  }

  Future<void> _refresh() async {
    final files = await _pdfsIn(await Store.library());
    final books = await _pdfsIn(await Store.notebooks());
    if (!mounted) return;
    setState(() {
      _files = files;
      _books = books;
      _loading = false;
    });
  }

  Future<void> _open(String path) async {
    await Navigator.push(
      context,
      MaterialPageRoute(builder: (_) => ReaderPage(path: path)),
    );
    if (mounted) _refresh();
  }

  Future<void> _import() async {
    final result = await FilePicker.platform.pickFiles(
      type: FileType.custom,
      allowedExtensions: ['pdf'],
    );
    final src = result?.files.single.path;
    if (src == null) return;
    final name = result!.files.single.name;
    final lib = await Store.library();
    final existing = File('${lib.path}/$name');
    String dest;
    if (await existing.exists() &&
        await existing.length() == await File(src).length()) {
      dest = existing.path;
    } else {
      dest = await Store.uniqueLibraryPath(name);
      await File(src).copy(dest);
    }
    if (!mounted) return;
    await _open(dest);
  }

  Future<void> _newNotebook() async {
    final spec = await showNewNotebookDialog(context);
    if (spec == null) return;
    try {
      final path = await createNotebookFile(spec);
      if (!mounted) return;
      await _open(path);
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text('Could not create it: $e')));
    }
  }

  Future<void> _delete(File f, {required bool book}) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(book ? 'Delete this notebook?' : 'Remove this PDF?'),
        content: Text(book
            ? '"${notebookTitle(f.path)}" and everything you wrote in it will be deleted.'
            : '${Store.baseName(f.path)} will be removed from the app. Your original file is not touched.'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('Cancel')),
          FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: Text(book ? 'Delete' : 'Remove')),
        ],
      ),
    );
    if (ok == true) {
      try {
        if (book) await Store.deleteNotes(f.path);
        await f.delete();
      } catch (_) {}
      _refresh();
    }
  }

  Future<void> _rename(File f) async {
    final ctl = TextEditingController(text: notebookTitle(f.path));
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Rename notebook'),
        content: TextField(
          controller: ctl,
          autofocus: true,
          decoration: const InputDecoration(labelText: 'Name'),
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('Cancel')),
          FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('Rename')),
        ],
      ),
    );
    if (ok != true) return;
    var name = ctl.text.trim().replaceAll(RegExp(r'[\\/:*?"<>|]'), '_');
    if (name.isEmpty || name == notebookTitle(f.path)) return;
    final dir = await Store.notebooks();
    final newPath = await Store.uniquePathIn(dir, '$name.pdf');
    await Store.copyNotes(f.path, newPath);
    await f.rename(newPath);
    _refresh();
  }

  Widget _list(List<File> files, {required bool book}) {
    if (_loading) return const Center(child: CircularProgressIndicator());
    if (files.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Text(
            book
                ? 'No notebooks yet.\nTap "New notebook" to start one.'
                : 'No PDFs yet.\nTap "Open PDF" to add one.',
            textAlign: TextAlign.center,
          ),
        ),
      );
    }
    return ListView.builder(
      itemCount: files.length,
      itemBuilder: (context, i) {
        final f = files[i];
        final mb = f.lengthSync() / (1024 * 1024);
        final when = f.lastModifiedSync().toString().substring(0, 16);
        return ListTile(
          leading: Icon(book ? Icons.menu_book : Icons.picture_as_pdf),
          title: Text(book ? notebookTitle(f.path) : Store.baseName(f.path)),
          subtitle: Text(book
              ? 'Last changed $when'
              : '${mb.toStringAsFixed(1)} MB'),
          onTap: () => _open(f.path),
          trailing: book
              ? PopupMenuButton<String>(
                  onSelected: (v) {
                    if (v == 'rename') _rename(f);
                    if (v == 'delete') _delete(f, book: true);
                  },
                  itemBuilder: (_) => const [
                    PopupMenuItem(value: 'rename', child: Text('Rename')),
                    PopupMenuItem(value: 'delete', child: Text('Delete')),
                  ],
                )
              : IconButton(
                  tooltip: 'Remove',
                  icon: const Icon(Icons.delete_outline),
                  onPressed: () => _delete(f, book: false),
                ),
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final onPdfs = _tabs.index == 0;
    return Scaffold(
      appBar: AppBar(
        title: const Text('PDF Notes'),
        actions: [
          IconButton(
            tooltip: 'App theme (light / dark)',
            icon: const Icon(Icons.brightness_6),
            onPressed: () => showAppThemeDialog(context),
          ),
        ],
        bottom: TabBar(
          controller: _tabs,
          tabs: const [
            Tab(icon: Icon(Icons.picture_as_pdf), text: 'My PDFs'),
            Tab(icon: Icon(Icons.menu_book), text: 'My notebooks'),
          ],
        ),
      ),
      body: TabBarView(
        controller: _tabs,
        children: [
          _list(_files, book: false),
          _list(_books, book: true),
        ],
      ),
      floatingActionButton: onPdfs
          ? FloatingActionButton.extended(
              onPressed: _import,
              icon: const Icon(Icons.folder_open),
              label: const Text('Open PDF'),
            )
          : FloatingActionButton.extended(
              onPressed: _newNotebook,
              icon: const Icon(Icons.add),
              label: const Text('New notebook'),
            ),
    );
  }
}

// ---------------------------------------------------------------------------
// Reader
// ---------------------------------------------------------------------------

class _OutlineItem {
  _OutlineItem(this.title, this.page, this.depth);
  final String title;
  final int? page;
  final int depth;
}

class PageTheme {
  final String name;
  final ColorFilter? filter;
  const PageTheme(this.name, this.filter);
}

const List<double> _invert = <double>[
  -1, 0, 0, 0, 255,
  0, -1, 0, 0, 255,
  0, 0, -1, 0, 255,
  0, 0, 0, 1, 0,
];

class ReaderPage extends StatefulWidget {
  const ReaderPage({super.key, required this.path, this.startPage});
  final String path;
  final int? startPage;

  @override
  State<ReaderPage> createState() => _ReaderPageState();
}

class _ReaderPageState extends State<ReaderPage> with WidgetsBindingObserver {
  final InkModel _ink = InkModel();
  final PdfViewerController _controller = PdfViewerController();
  final GlobalKey<ScaffoldState> _scaffoldKey = GlobalKey<ScaffoldState>();
  final ValueNotifier<int> _pageNo = ValueNotifier<int>(1);
  final ValueNotifier<String> _busyText = ValueNotifier<String>('');

  bool _ready = false;
  int _themeIndex = 0;
  int _customInt = 0xFFE8F5E9;
  String _key = '';
  int _lastPage = 1;
  int _fileLen = 0;
  int _fileMod = 0;
  int _pageCount = 0;
  Set<int> _bookmarks = {};
  List<_OutlineItem> _outline = [];
  Timer? _metaTimer;
  PdfDocument? _doc;
  final ThumbCache _thumbs = ThumbCache();
  final ScrollController _thumbScroll = ScrollController();
  final TextEditingController _jumpCtl = TextEditingController();
  static const double _thumbExtent = 214;

  bool get _isNotebook => widget.path.contains('/notebooks/');
  String get _name => Store.baseName(widget.path);
  String get _stem {
    final i = _name.lastIndexOf('.');
    return i > 0 ? _name.substring(0, i) : _name;
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _init();
  }

  Future<void> _init() async {
    final s = await Store.readJson('settings.json');
    _themeIndex = (s['theme'] as int?) ?? 0;
    _customInt = (s['custom'] as int?) ?? 0xFFE8F5E9;
    _ink.stylusOnly = (s['stylus'] as bool?) ?? true;
    _ink.scribbleErase = (s['scribble'] as bool?) ?? true;
    final ps = (s['penStyle'] as int?) ?? 0;
    _ink.penStyle = InkStyle.values[ps >= 0 && ps < InkStyle.values.length ? ps : 0];
    _ink.invertInk = _themeIndex == 2;
    _key = await Store.keyFor(widget.path);
    final pdfFile = File(widget.path);
    _fileLen = await pdfFile.length();
    _fileMod = (await pdfFile.lastModified()).millisecondsSinceEpoch;
    final m = await Store.readJson('meta_$_key.json');
    _lastPage = widget.startPage ?? (m['page'] as int?) ?? 1;
    _bookmarks = {
      for (final b in (m['bookmarks'] as List? ?? const [])) (b as num).toInt()
    };
    await _ink.attach(widget.path);
    if (!mounted) return;
    _pageNo.value = _lastPage;
    _jumpCtl.text = '$_lastPage';
    setState(() => _ready = true);
  }

  void _saveSettings() {
    Store.updateSettings({
      'theme': _themeIndex,
      'custom': _customInt,
      'stylus': _ink.stylusOnly,
      'scribble': _ink.scribbleErase,
      'penStyle': _ink.penStyle.index,
    });
  }

  void _saveMetaNow() {
    _metaTimer?.cancel();
    if (_key.isEmpty) return;
    Store.writeJson('meta_$_key.json', {
      'page': _lastPage,
      'bookmarks': _bookmarks.toList()..sort(),
    });
  }

  void _saveMetaSoon() {
    _metaTimer?.cancel();
    _metaTimer = Timer(const Duration(milliseconds: 600), _saveMetaNow);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) {
      _ink.flush();
      _saveMetaNow();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _saveMetaNow();
    _ink.dispose();
    _pageNo.dispose();
    _busyText.dispose();
    _thumbScroll.dispose();
    _jumpCtl.dispose();
    super.dispose();
  }

  // ----- viewer callbacks -----

  void _onPageChanged(int? n) {
    if (n == null) return;
    _pageNo.value = n;
    _jumpCtl.text = '$n';
    _lastPage = n;
    _saveMetaSoon();
  }

  void _onViewerReady(PdfDocument doc, PdfViewerController controller) {
    if (mounted) {
      setState(() {
        _doc = doc;
        _pageCount = doc.pages.length;
      });
    }
    doc.loadOutline().then((nodes) {
      final items = <_OutlineItem>[];
      void walk(List<PdfOutlineNode> list, int depth) {
        for (final n in list) {
          items.add(_OutlineItem(n.title, n.dest?.pageNumber, depth));
          walk(n.children, depth + 1);
        }
      }

      walk(nodes, 0);
      if (mounted) setState(() => _outline = items);
    }).catchError((Object _) {});
  }

  List<Widget> _overlays(BuildContext context, Rect pageRect, PdfPage page) {
    return [Positioned.fill(child: PageInk(model: _ink, page: page.pageNumber))];
  }

  /// Pages keep their real size. If some pages are wider (notes mode), all
  /// pages are lined up on the left so the notes area sits to the right.
  PdfPageLayout _layoutPages(List<PdfPage> pages, PdfViewerParams params) {
    double maxW = 0, minW = double.infinity;
    for (final p in pages) {
      maxW = math.max(maxW, p.width);
      minW = math.min(minW, p.width);
    }
    final mixed = maxW > minW * 1.2;
    final width = maxW + params.margin * 2;
    final rects = <Rect>[];
    var y = params.margin;
    for (final p in pages) {
      final x = mixed ? params.margin : (width - p.width) / 2;
      rects.add(Rect.fromLTWH(x, y, p.width, p.height));
      y += p.height + params.margin;
    }
    return PdfPageLayout(pageLayouts: rects, documentSize: Size(width, y));
  }

  // ----- page colour -----

  List<PageTheme> get _themes => [
        const PageTheme('Normal', null),
        const PageTheme(
            'Sepia', ColorFilter.mode(Color(0xFFF1E0B8), BlendMode.multiply)),
        const PageTheme('Night', ColorFilter.matrix(_invert)),
        const PageTheme('Soft green',
            ColorFilter.mode(Color(0xFFD9EDD3), BlendMode.multiply)),
        const PageTheme('Light blue',
            ColorFilter.mode(Color(0xFFD6E6F5), BlendMode.multiply)),
        PageTheme(
            'Custom', ColorFilter.mode(Color(_customInt), BlendMode.multiply)),
      ];

  void _setTheme(int i) {
    setState(() => _themeIndex = i);
    _ink.setInvert(i == 2);
    _saveSettings();
  }

  Future<void> _pickCustomColor() async {
    double r = ((_customInt >> 16) & 0xFF).toDouble();
    double g = ((_customInt >> 8) & 0xFF).toDouble();
    double b = (_customInt & 0xFF).toDouble();
    await showDialog<void>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setLocal) {
          final c = Color.fromARGB(255, r.toInt(), g.toInt(), b.toInt());
          Widget slider(String label, double v, ValueChanged<double> f) =>
              Row(children: [
                SizedBox(width: 20, child: Text(label)),
                Expanded(
                    child: Slider(value: v, min: 0, max: 255, onChanged: f)),
              ]);
          return AlertDialog(
            title: const Text('Custom page colour'),
            content: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Container(height: 50, color: c),
                slider('R', r, (v) => setLocal(() => r = v)),
                slider('G', g, (v) => setLocal(() => g = v)),
                slider('B', b, (v) => setLocal(() => b = v)),
              ],
            ),
            actions: [
              TextButton(
                  onPressed: () => Navigator.pop(ctx),
                  child: const Text('Cancel')),
              FilledButton(
                onPressed: () {
                  _customInt =
                      0xFF000000 | (r.toInt() << 16) | (g.toInt() << 8) | b.toInt();
                  _setTheme(5);
                  Navigator.pop(ctx);
                },
                child: const Text('Apply'),
              ),
            ],
          );
        },
      ),
    );
  }

  // ----- navigation, bookmarks -----

  void _goTo(int page) {
    if (!_controller.isReady) return;
    final max = _pageCount > 0 ? _pageCount : page;
    _controller.goToPage(pageNumber: page.clamp(1, max).toInt());
  }

  void _toggleBookmark(int page) {
    setState(() {
      if (!_bookmarks.remove(page)) _bookmarks.add(page);
    });
    _saveMetaSoon();
  }

  Future<void> _goToDialog() async {
    final ctl = TextEditingController();
    final go = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('Go to page (1-$_pageCount)'),
        content: TextField(
          controller: ctl,
          autofocus: true,
          keyboardType: TextInputType.number,
          decoration: const InputDecoration(labelText: 'Page number'),
          onSubmitted: (_) => Navigator.pop(ctx, true),
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('Cancel')),
          FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('Go')),
        ],
      ),
    );
    final n = int.tryParse(ctl.text.trim());
    if (go == true && n != null) _goTo(n);
  }

  Widget _drawer() {
    final marks = _bookmarks.toList()..sort();
    return Drawer(
      child: SafeArea(
        child: ListView(
          children: [
            const ListTile(
              title: Text('Bookmarks',
                  style: TextStyle(fontWeight: FontWeight.bold)),
            ),
            if (marks.isEmpty)
              const ListTile(
                  title: Text('None yet. Tap the bookmark icon on a page.')),
            for (final p in marks)
              ListTile(
                leading: const Icon(Icons.bookmark),
                title: Text('Page $p'),
                onTap: () {
                  Navigator.pop(context);
                  _goTo(p);
                },
              ),
            const Divider(),
            const ListTile(
              title: Text('Contents',
                  style: TextStyle(fontWeight: FontWeight.bold)),
            ),
            if (_outline.isEmpty)
              const ListTile(title: Text('This PDF has no contents list.')),
            for (final o in _outline)
              ListTile(
                contentPadding:
                    EdgeInsets.only(left: 16 + 16.0 * o.depth, right: 16),
                title: Text(o.title, maxLines: 2, overflow: TextOverflow.ellipsis),
                trailing: o.page == null ? null : Text('${o.page}'),
                onTap: o.page == null
                    ? null
                    : () {
                        Navigator.pop(context);
                        _goTo(o.page!);
                      },
              ),
          ],
        ),
      ),
    );
  }

  // ----- page panel (thumbnails) and page operations -----

  void _onDrawerChanged(bool open) {
    if (!open) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_thumbScroll.hasClients) {
        final target = ((_pageNo.value - 1) * _thumbExtent - 100)
            .clamp(0.0, _thumbScroll.position.maxScrollExtent)
            .toDouble();
        _thumbScroll.jumpTo(target);
      }
    });
  }

  Widget? _pagesDrawer() {
    final doc = _doc;
    if (doc == null) return null;
    final n = doc.pages.length;
    return Drawer(
      width: 300,
      child: SafeArea(
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
              child: Row(
                children: [
                  const Text('Page '),
                  SizedBox(
                    width: 70,
                    child: TextField(
                      controller: _jumpCtl,
                      keyboardType: TextInputType.number,
                      textAlign: TextAlign.center,
                      decoration: const InputDecoration(
                        isDense: true,
                        border: OutlineInputBorder(),
                      ),
                      onSubmitted: (v) {
                        final p = int.tryParse(v.trim());
                        if (p != null) _goTo(p);
                      },
                    ),
                  ),
                  Text('  /  $n'),
                ],
              ),
            ),
            const Divider(height: 1),
            Expanded(
              child: Scrollbar(
                controller: _thumbScroll,
                interactive: true,
                thumbVisibility: true,
                child: ReorderableListView.builder(
                  scrollController: _thumbScroll,
                  buildDefaultDragHandles: false,
                  itemExtent: _thumbExtent,
                  itemCount: n,
                  onReorder: _onReorder,
                  itemBuilder: (context, i) =>
                      ReorderableDelayedDragStartListener(
                    key: ValueKey('thumb$i'),
                    index: i,
                    child: _thumbTile(doc, i, n),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _thumbTile(PdfDocument doc, int i, int n) {
    return ValueListenableBuilder<int>(
      valueListenable: _pageNo,
      builder: (context, cur, _) {
        final selected = cur == i + 1;
        return Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
          child: Material(
            color: selected ? Colors.indigo.withAlpha(40) : Colors.transparent,
            borderRadius: BorderRadius.circular(10),
            child: InkWell(
              borderRadius: BorderRadius.circular(10),
              onTap: () => _goTo(i + 1),
              child: Column(
                children: [
                  Expanded(
                    child: Padding(
                      padding: const EdgeInsets.all(6),
                      child: _Thumb(
                        key: ValueKey('t$i-${doc.hashCode}'),
                        doc: doc,
                        index: i,
                        cache: _thumbs,
                      ),
                    ),
                  ),
                  SizedBox(
                    height: 34,
                    child: Row(
                      children: [
                        const SizedBox(width: 10),
                        Text(
                          '${i + 1}',
                          style: TextStyle(
                            fontWeight:
                                selected ? FontWeight.bold : FontWeight.normal,
                          ),
                        ),
                        const Spacer(),
                        PopupMenuButton<String>(
                          tooltip: 'Page options',
                          padding: EdgeInsets.zero,
                          icon: const Icon(Icons.more_vert, size: 20),
                          onSelected: (v) => _pageMenu(v, i),
                          itemBuilder: (_) => [
                            const PopupMenuItem(
                                value: 'before',
                                child: Text('Insert blank page before')),
                            const PopupMenuItem(
                                value: 'after',
                                child: Text('Insert blank page after')),
                            const PopupMenuItem(
                                value: 'dup', child: Text('Duplicate page')),
                            if (i > 0)
                              const PopupMenuItem(
                                  value: 'up', child: Text('Move up')),
                            if (i < n - 1)
                              const PopupMenuItem(
                                  value: 'down', child: Text('Move down')),
                            const PopupMenuItem(
                                value: 'to',
                                child: Text('Move to between pages...')),
                            const PopupMenuItem(
                                value: 'del', child: Text('Delete page')),
                          ],
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  List<PageSpec> _identity() =>
      [for (int i = 1; i <= _doc!.pages.length; i++) PageSpec.page(i)];

  void _onReorder(int oldIndex, int newIndex) {
    if (newIndex > oldIndex) newIndex -= 1;
    if (newIndex == oldIndex) return;
    _movePage(oldIndex, newIndex);
  }

  void _movePage(int from, int to) {
    final specs = _identity();
    final s = specs.removeAt(from);
    specs.insert(to, s);
    _applyOps(PageEdit.move(from, to), specs, to + 1);
  }

  Future<void> _pageMenu(String v, int i) async {
    final doc = _doc;
    if (doc == null) return;
    final n = doc.pages.length;
    switch (v) {
      case 'before':
      case 'after':
        final ref = doc.pages[i];
        final after = v == 'after';
        final specs = _identity();
        specs.insert(after ? i + 1 : i, PageSpec.blank(ref.width, ref.height));
        // In a notebook the new page is a copy of this page's paper (lines,
        // grid...) but without any writing.
        _applyOps(
          _isNotebook
              ? PageEdit.duplicate(i)
              : PageEdit.blank(after ? i + 1 : i, ref.width, ref.height),
          specs,
          after ? i + 2 : i + 1,
        );
        break;
      case 'dup':
        final dupSpecs = _identity();
        dupSpecs.insert(i + 1, PageSpec.page(i + 1));
        _applyOps(PageEdit.duplicate(i), dupSpecs, i + 2);
        break;
      case 'up':
        _movePage(i, i - 1);
        break;
      case 'down':
        _movePage(i, i + 1);
        break;
      case 'to':
        final ctl = TextEditingController();
        final go = await showDialog<bool>(
          context: context,
          builder: (ctx) => AlertDialog(
            title: Text('Move page ${i + 1}'),
            content: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                    'Put it between page X and page X+1. Type X (0 = at the very start, '
                    'or the last page number = at the very end).'),
                const SizedBox(height: 12),
                TextField(
                  controller: ctl,
                  autofocus: true,
                  keyboardType: TextInputType.number,
                  decoration: InputDecoration(labelText: 'X (0 to $n)'),
                ),
              ],
            ),
            actions: [
              TextButton(
                  onPressed: () => Navigator.pop(ctx, false),
                  child: const Text('Cancel')),
              FilledButton(
                  onPressed: () => Navigator.pop(ctx, true),
                  child: const Text('Move')),
            ],
          ),
        );
        final x = int.tryParse(ctl.text.trim());
        if (go == true && x != null && x >= 0 && x <= n) {
          if (x == i || x == i + 1) return; // stays where it is
          final to = x > i ? x - 1 : x;
          _movePage(i, to);
        }
        break;
      case 'del':
        if (n <= 1) {
          _snack('A PDF needs at least one page.');
          return;
        }
        final ok = await showDialog<bool>(
          context: context,
          builder: (ctx) => AlertDialog(
            title: Text('Delete page ${i + 1}?'),
            content: const Text('Your pen notes on this page are deleted too.'),
            actions: [
              TextButton(
                  onPressed: () => Navigator.pop(ctx, false),
                  child: const Text('Cancel')),
              FilledButton(
                  onPressed: () => Navigator.pop(ctx, true),
                  child: const Text('Delete')),
            ],
          ),
        );
        if (ok == true) {
          final delSpecs = _identity()..removeAt(i);
          _applyOps(PageEdit.delete(i), delSpecs,
              i + 1 > delSpecs.length ? delSpecs.length : i + 1);
        }
        break;
    }
  }

  /// Rebuilds the PDF from [specs], carries the notes and bookmarks over,
  /// then reopens the document at page [goTo].
  Future<void> _applyOps(
      PageEdit edit, List<PageSpec> specs, int goTo) async {
    _ink.flush();
    _saveMetaNow();
    _showBusy('Updating pages...');
    try {
      final tmp = '${widget.path}.tmp';
      await editPdf(src: widget.path, dst: tmp, edit: edit);
      final newLen = await File(tmp).length();
      final newKey = Store.keyForNameLen(_name, newLen);
      await InkModel.remapPages(
        oldKey: _key,
        newKey: newKey,
        oldPages: [for (final s in specs) s.from],
      );
      final marks = <int>{};
      final seen = <int>{};
      for (int i = 0; i < specs.length; i++) {
        final f = specs[i].from;
        if (f != null && _bookmarks.contains(f) && seen.add(f)) marks.add(i + 1);
      }
      await Store.writeJson('meta_$newKey.json', {
        'page': goTo,
        'bookmarks': marks.toList()..sort(),
      });
      await File(tmp).rename(widget.path);
      if (!mounted) return;
      _hideBusy();
      Navigator.pushReplacement(
        context,
        MaterialPageRoute(
          builder: (_) => ReaderPage(path: widget.path, startPage: goTo),
        ),
      );
    } catch (e, st) {
      _hideBusy();
      _showError('Could not change the pages', '$e\n\n$st');
    }
  }

  void _showError(String title, String details) {
    if (!mounted) return;
    showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(title),
        content: SingleChildScrollView(child: SelectableText(details)),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('Close'),
          ),
        ],
      ),
    );
  }

  // ----- busy dialog + messages -----

  void _showBusy(String text) {
    _busyText.value = text;
    showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (_) => PopScope(
        canPop: false,
        child: AlertDialog(
          content: Row(
            children: [
              const CircularProgressIndicator(),
              const SizedBox(width: 20),
              Expanded(
                child: ValueListenableBuilder<String>(
                  valueListenable: _busyText,
                  builder: (_, t, __) => Text(t),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  void _hideBusy() {
    if (mounted) Navigator.of(context, rootNavigator: true).pop();
  }

  void _snack(String text) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(text)));
  }

  // ----- half-page notes mode -----

  Future<void> _halfDialog() async {
    final ctl = TextEditingController();
    double ratio = 1.0;
    final go = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setLocal) => AlertDialog(
          title: const Text('Half-page notes mode'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                  'Choose the pages that get an empty notes area on the right, like choosing pages when printing. Example: 10-25, 40  (or: all)'),
              const SizedBox(height: 12),
              TextField(
                controller: ctl,
                decoration: const InputDecoration(
                  labelText: 'Pages',
                  hintText: '10-25, 40',
                ),
              ),
              const SizedBox(height: 16),
              Text('Notes area: ${(ratio * 100).round()}% of the page width'),
              Slider(
                value: ratio,
                min: 0.5,
                max: 1.0,
                divisions: 10,
                onChanged: (v) => setLocal(() => ratio = v),
              ),
              const Text(
                  'A new copy is made (this PDF stays as it is). Your pen notes on it are carried over.',
                  style: TextStyle(fontSize: 12)),
            ],
          ),
          actions: [
            TextButton(
                onPressed: () => Navigator.pop(ctx, false),
                child: const Text('Cancel')),
            FilledButton(
                onPressed: () => Navigator.pop(ctx, true),
                child: const Text('Create')),
          ],
        ),
      ),
    );
    if (go != true) return;
    final pages = parseRanges(ctl.text, _pageCount);
    if (pages.isEmpty) {
      _snack('No valid pages in that range.');
      return;
    }
    _ink.flush();
    final dst = await Store.uniqueLibraryPath('$_stem (notes).pdf');
    if (!mounted) return;
    _showBusy('Making the notes copy...');
    try {
      await makeHalfPdf(
        src: widget.path,
        dst: dst,
        pages: pages,
        notesRatio: ratio,
      );
      await InkModel.migrate(
        fromPdf: widget.path,
        toPdf: dst,
        widenedPages: pages,
        factor: 1 + ratio,
      );
      if (!mounted) return;
      _hideBusy();
      Navigator.pushReplacement(
        context,
        MaterialPageRoute(builder: (_) => ReaderPage(path: dst)),
      );
    } catch (e) {
      _hideBusy();
      _snack('Could not make the notes copy: $e');
    }
  }

  // ----- export / save a copy -----

  Future<void> _exportDialog() async {
    final withInk = _ink.pagesWithInk;
    final ctl = TextEditingController(
        text: withInk.isEmpty ? 'all' : formatRanges(withInk));
    final go = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Export PDF with my notes'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text(
                'Pages to include (the pages where you wrote are filled in for you). Example: 3-10, 15  (or: all)'),
            const SizedBox(height: 12),
            TextField(
              controller: ctl,
              decoration: const InputDecoration(labelText: 'Pages'),
            ),
            const SizedBox(height: 12),
            const Text(
                'Pages are saved as pictures with your notes on them, so text in the new file cannot be selected.',
                style: TextStyle(fontSize: 12)),
          ],
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('Cancel')),
          FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('Export')),
        ],
      ),
    );
    if (go != true) return;
    final pages = parseRanges(ctl.text, _pageCount);
    if (pages.isEmpty) {
      _snack('No valid pages in that range.');
      return;
    }
    _ink.flush();
    _showBusy('Preparing...');
    Uint8List? bytes;
    try {
      bytes = await exportAnnotated(
        path: widget.path,
        pages: pages,
        ink: _ink,
        onProgress: (done, total) => _busyText.value = 'Page $done of $total',
      );
    } catch (e) {
      _hideBusy();
      _snack('Export failed: $e');
      return;
    }
    _hideBusy();
    final saved = await FilePicker.platform.saveFile(
      dialogTitle: 'Save PDF',
      fileName: '$_stem (with notes).pdf',
      type: FileType.custom,
      allowedExtensions: ['pdf'],
      bytes: bytes,
    );
    _snack(saved == null ? 'Not saved.' : 'Saved.');
  }

  Future<void> _saveCopy() async {
    final bytes = await File(widget.path).readAsBytes();
    final saved = await FilePicker.platform.saveFile(
      dialogTitle: 'Save a copy of this PDF',
      fileName: _name,
      type: FileType.custom,
      allowedExtensions: ['pdf'],
      bytes: bytes,
    );
    _snack(saved == null ? 'Not saved.' : 'Saved.');
  }

  void _menuAction(String v) {
    switch (v) {
      case 'goto':
        _goToDialog();
        break;
      case 'half':
        _halfDialog();
        break;
      case 'export':
        _exportDialog();
        break;
      case 'copy':
        _saveCopy();
        break;
      case 'theme':
        showAppThemeDialog(context);
        break;
    }
  }

  /// Notebook: adds a fresh page (same paper) at the end and goes to it.
  void _addNotebookPage() {
    final doc = _doc;
    if (doc == null) return;
    final n = doc.pages.length;
    final last = doc.pages[n - 1];
    final specs = _identity()..add(PageSpec.blank(last.width, last.height));
    _applyOps(PageEdit.duplicate(n - 1), specs, n + 1);
  }

  Widget _pageNav() {
    return Row(
      children: [
        if (_isNotebook)
          IconButton(
            tooltip: 'Add a new page at the end',
            icon: const Icon(Icons.note_add_outlined),
            onPressed: _addNotebookPage,
          ),
        IconButton(
          tooltip: 'Previous page',
          icon: const Icon(Icons.chevron_left),
          onPressed: () => _goTo(_pageNo.value - 1),
        ),
        ValueListenableBuilder<int>(
          valueListenable: _pageNo,
          builder: (_, p, __) => TextButton(
            onPressed: _goToDialog,
            child: Text(_pageCount > 0 ? '$p / $_pageCount' : '$p'),
          ),
        ),
        IconButton(
          tooltip: 'Next page',
          icon: const Icon(Icons.chevron_right),
          onPressed: () {
            if (_isNotebook && _pageCount > 0 && _pageNo.value >= _pageCount) {
              _addNotebookPage();
            } else {
              _goTo(_pageNo.value + 1);
            }
          },
        ),
      ],
    );
  }

  // ----- build -----

  @override
  Widget build(BuildContext context) {
    if (!_ready) {
      return Scaffold(
        appBar: AppBar(title: Text(_name, overflow: TextOverflow.ellipsis)),
        body: const Center(child: CircularProgressIndicator()),
      );
    }
    final themes = _themes;
    return Scaffold(
      key: _scaffoldKey,
      appBar: AppBar(
        leadingWidth: 104,
        leading: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            IconButton(
              tooltip: 'Back to my PDFs',
              icon: const Icon(Icons.arrow_back),
              onPressed: () => Navigator.maybePop(context),
            ),
            IconButton(
              tooltip: 'Pages',
              icon: const Icon(Icons.menu),
              onPressed: () => _scaffoldKey.currentState?.openDrawer(),
            ),
          ],
        ),
        title: Text(_name, overflow: TextOverflow.ellipsis),
        actions: [
          ValueListenableBuilder<int>(
            valueListenable: _pageNo,
            builder: (_, p, __) => IconButton(
              tooltip: 'Bookmark this page',
              icon: Icon(
                  _bookmarks.contains(p) ? Icons.bookmark : Icons.bookmark_border),
              onPressed: () => _toggleBookmark(p),
            ),
          ),
          IconButton(
            tooltip: 'Bookmarks and contents',
            icon: const Icon(Icons.list),
            onPressed: () => _scaffoldKey.currentState?.openEndDrawer(),
          ),
          PopupMenuButton<int>(
            tooltip: 'Page colour',
            icon: const Icon(Icons.palette),
            onSelected: (i) {
              if (i == 5) {
                _pickCustomColor();
              } else {
                _setTheme(i);
              }
            },
            itemBuilder: (_) => [
              for (int i = 0; i < themes.length; i++)
                CheckedPopupMenuItem<int>(
                  value: i,
                  checked: i == _themeIndex,
                  child: Text(themes[i].name),
                ),
            ],
          ),
          PopupMenuButton<String>(
            onSelected: _menuAction,
            itemBuilder: (_) => const [
              PopupMenuItem(value: 'goto', child: Text('Go to page...')),
              PopupMenuItem(
                  value: 'half', child: Text('Half-page notes mode...')),
              PopupMenuItem(
                  value: 'export',
                  child: Text('Export PDF with my notes...')),
              PopupMenuItem(
                  value: 'copy', child: Text('Save a copy of this PDF...')),
              PopupMenuItem(
                  value: 'theme', child: Text('App theme (light / dark)...')),
            ],
          ),
        ],
      ),
      drawer: _pagesDrawer(),
      onDrawerChanged: _onDrawerChanged,
      endDrawer: _drawer(),
      body: Container(
        color: _themeIndex == 2
            ? Colors.black
            : (Theme.of(context).brightness == Brightness.dark
                ? Colors.grey.shade900
                : Colors.grey.shade300),
        child: ColorFiltered(
          colorFilter: themes[_themeIndex].filter ??
              const ColorFilter.mode(Colors.transparent, BlendMode.dst),
          child: ValueListenableBuilder<bool>(
            valueListenable: _ink.drawing,
            builder: (context, drawing, _) => PdfViewer(
              // The key includes size and time, so after a page change the
              // viewer loads the new file instead of a cached old copy.
              PdfDocumentRefFile(
                widget.path,
                key: PdfDocumentRefKey(widget.path, [_fileLen, _fileMod]),
              ),
              key: ValueKey('${widget.path}-$_fileLen-$_fileMod'),
              controller: _controller,
              initialPageNumber: _lastPage,
              params: PdfViewerParams(
                panEnabled: !drawing,
                scaleEnabled: !drawing,
                layoutPages: _layoutPages,
                onPageChanged: _onPageChanged,
                onViewerReady: _onViewerReady,
                pageOverlaysBuilder: _overlays,
              ),
            ),
          ),
        ),
      ),
      bottomNavigationBar: InkToolbar(
        model: _ink,
        trailing: _pageNav(),
        onSettingsChanged: _saveSettings,
        currentPage: () => _pageNo.value,
      ),
    );
  }
}


class _Thumb extends StatefulWidget {
  const _Thumb({
    super.key,
    required this.doc,
    required this.index,
    required this.cache,
  });
  final PdfDocument doc;
  final int index;
  final ThumbCache cache;

  @override
  State<_Thumb> createState() => _ThumbState();
}

class _ThumbState extends State<_Thumb> {
  ui.Image? _img;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final img = await widget.cache.get(widget.doc, widget.index);
      if (mounted && img != null) setState(() => _img = img);
    } catch (_) {}
  }

  @override
  Widget build(BuildContext context) {
    final img = _img;
    if (img == null) {
      return const Center(
        child: SizedBox(
          width: 20,
          height: 20,
          child: CircularProgressIndicator(strokeWidth: 2),
        ),
      );
    }
    return Center(
      child: AspectRatio(
        aspectRatio: img.width / img.height,
        child: DecoratedBox(
          decoration: const BoxDecoration(
            color: Colors.white,
            boxShadow: [BoxShadow(blurRadius: 3, color: Colors.black26)],
          ),
          child: RawImage(image: img, fit: BoxFit.fill),
        ),
      ),
    );
  }
}
