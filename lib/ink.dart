import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';

import 'store.dart';

enum InkTool { scroll, pen, highlighter, eraser, lasso }

enum InkStyle { ballpoint, fountain, pencil }

class InkStroke {
  InkStroke(
    this.color,
    this.width,
    this.highlighter, {
    List<Offset>? pts,
    this.style = 0,
    this.factors,
  }) : points = pts ?? <Offset>[];

  final int color; // 0xAARRGGBB
  double width; // fraction of page width
  final bool highlighter;
  final List<Offset> points; // normalised 0..1 inside the page
  final int style; // InkStyle index (0 = ballpoint)
  final List<double>? factors; // fountain pen: width factor for every point

  InkStroke copy() => InkStroke(
        color,
        width,
        highlighter,
        pts: List<Offset>.of(points),
        style: style,
        factors: factors == null ? null : List<double>.of(factors!),
      );

  void shift(double dx, double dy) {
    for (int i = 0; i < points.length; i++) {
      points[i] = points[i].translate(dx, dy);
    }
  }

  Map<String, dynamic> toJson() => {
        'c': color,
        'w': width,
        'h': highlighter,
        'p': [
          for (final o in points) ...[o.dx, o.dy]
        ],
        if (style != 0) 's': style,
        if (factors != null) 'f': factors,
      };

  factory InkStroke.fromJson(Map<String, dynamic> j) {
    final raw = (j['p'] as List).cast<num>();
    final pts = <Offset>[];
    for (int i = 0; i + 1 < raw.length; i += 2) {
      pts.add(Offset(raw[i].toDouble(), raw[i + 1].toDouble()));
    }
    final f = j['f'] as List?;
    return InkStroke(
      (j['c'] as num).toInt(),
      (j['w'] as num).toDouble(),
      j['h'] as bool,
      pts: pts,
      style: (j['s'] as num?)?.toInt() ?? 0,
      factors: f?.map((e) => (e as num).toDouble()).toList(),
    );
  }
}

class _InkAction {
  _InkAction.add(this.page, this.strokes)
      : kind = 0,
        before = null,
        beforeW = null;
  _InkAction.remove(this.page, this.strokes)
      : kind = 1,
        before = null,
        beforeW = null;
  _InkAction.transform(this.page, this.strokes, this.before, this.beforeW)
      : kind = 2;

  final int kind; // 0 added, 1 removed, 2 moved/resized
  final int page;
  final List<InkStroke> strokes;
  final List<List<Offset>>? before;
  final List<double>? beforeW;
}

class InkModel extends ChangeNotifier {
  final Map<int, List<InkStroke>> _strokes = {};
  final List<_InkAction> _history = [];

  /// True when the PDF itself must not scroll/zoom (a finger is drawing).
  final ValueNotifier<bool> drawing = ValueNotifier<bool>(false);

  InkTool _tool = InkTool.scroll;
  InkTool _activeTool = InkTool.scroll;
  int penColor = 0xFF000000;
  int highlighterColor = 0xFFFBC02D;
  double penWidth = 3;
  double highlighterWidth = 18;
  double eraserRadius = 16;
  InkStyle penStyle = InkStyle.ballpoint;
  bool invertInk = false;
  bool stylusOnly = true;
  bool scribbleErase = true;

  File? _file;
  Timer? _timer;
  int? _activePointer;
  int _page = 0;
  Size? _size;
  InkStroke? _current;
  double _lastFactor = 1.0;
  List<InkStroke> _erased = [];

  // lasso / selection
  List<Offset> _lasso = [];
  int _lassoPage = 0;
  List<InkStroke> _sel = [];
  int _selPage = 0;
  int _dragMode = 0; // 0 none, 1 lasso, 2 move, 3 resize
  Offset _dragStart = Offset.zero;
  Offset _anchor = Offset.zero;
  Offset _handlePt = Offset.zero;
  List<List<Offset>> _snapPts = [];
  List<double> _snapW = [];
  List<InkStroke> clipboard = [];

  InkTool get tool => _tool;
  bool get isDrawing => _tool != InkTool.scroll;
  bool get canUndo => _history.isNotEmpty;
  bool get hasSelection => _sel.isNotEmpty;

  int get color => _tool == InkTool.highlighter ? highlighterColor : penColor;
  set color(int v) {
    if (_tool == InkTool.highlighter) {
      highlighterColor = v;
    } else {
      penColor = v;
    }
    notifyListeners();
  }

  double get width {
    switch (_tool) {
      case InkTool.highlighter:
        return highlighterWidth;
      case InkTool.eraser:
        return eraserRadius;
      default:
        return penWidth;
    }
  }

  set width(double v) {
    switch (_tool) {
      case InkTool.highlighter:
        highlighterWidth = v;
        break;
      case InkTool.eraser:
        eraserRadius = v;
        break;
      default:
        penWidth = v;
    }
    notifyListeners();
  }

  List<InkStroke> strokesOf(int page) => _strokes[page] ?? const [];

  Set<int> get pagesWithInk => {
        for (final e in _strokes.entries)
          if (e.value.isNotEmpty) e.key
      };

  void _syncDrawing() {
    drawing.value = isDrawing && !stylusOnly;
  }

  void setTool(InkTool t) {
    _tool = t;
    if (t != InkTool.lasso) {
      _sel = [];
      _lasso = [];
      _dragMode = 0;
    }
    _syncDrawing();
    notifyListeners();
  }

  void setPenStyle(InkStyle s) {
    penStyle = s;
    notifyListeners();
  }

  void setInvert(bool v) {
    invertInk = v;
    notifyListeners();
  }

  void setStylusOnly(bool v) {
    stylusOnly = v;
    _syncDrawing();
    notifyListeners();
  }

  void setScribbleErase(bool v) {
    scribbleErase = v;
    notifyListeners();
  }

  // ----- load / save -----

  Future<void> attach(String pdfPath) async {
    _strokes.clear();
    _history.clear();
    _sel = [];
    final key = await Store.keyFor(pdfPath);
    final dir = await Store.docs();
    final f = File('${dir.path}/ink_$key.json');
    _file = f;
    if (await f.exists()) {
      try {
        final data = jsonDecode(await f.readAsString()) as Map<String, dynamic>;
        final pages = data['pages'] as Map<String, dynamic>;
        for (final e in pages.entries) {
          _strokes[int.parse(e.key)] = [
            for (final s in (e.value as List))
              InkStroke.fromJson(s as Map<String, dynamic>)
          ];
        }
      } catch (_) {}
    }
    notifyListeners();
  }

  Map<String, dynamic> _data() => {
        'pages': {
          for (final e in _strokes.entries)
            if (e.value.isNotEmpty)
              '${e.key}': [for (final s in e.value) s.toJson()]
        }
      };

  void _scheduleSave() {
    _timer?.cancel();
    _timer = Timer(const Duration(milliseconds: 400), flush);
  }

  /// Writes the notes to disk right now.
  void flush() {
    _timer?.cancel();
    _timer = null;
    final f = _file;
    if (f == null) return;
    try {
      f.writeAsStringSync(jsonEncode(_data()));
    } catch (_) {}
  }

  /// Copies the notes of one PDF to another PDF whose chosen pages were
  /// widened by [factor] (new width = old width * factor).
  static Future<void> migrate({
    required String fromPdf,
    required String toPdf,
    required Set<int> widenedPages,
    required double factor,
  }) async {
    try {
      final fk = await Store.keyFor(fromPdf);
      final tk = await Store.keyFor(toPdf);
      final src = await Store.readJson('ink_$fk.json');
      final pages = src['pages'] as Map<String, dynamic>?;
      if (pages == null) return;
      final out = <String, dynamic>{};
      for (final e in pages.entries) {
        final n = int.parse(e.key);
        if (!widenedPages.contains(n)) {
          out[e.key] = e.value;
          continue;
        }
        out[e.key] = [
          for (final s in (e.value as List))
            () {
              final m = Map<String, dynamic>.from(s as Map);
              final raw = (m['p'] as List).cast<num>();
              m['p'] = [
                for (int i = 0; i < raw.length; i++)
                  i.isEven ? raw[i].toDouble() / factor : raw[i].toDouble()
              ];
              m['w'] = (m['w'] as num).toDouble() / factor;
              return m;
            }()
        ];
      }
      await Store.writeJson('ink_$tk.json', {'pages': out});
    } catch (_) {}
  }

  /// After pages were inserted/moved/deleted: [oldPages][i] says which old
  /// page (1-based, or null for a new blank page) is now page i+1.
  static Future<void> remapPages({
    required String oldKey,
    required String newKey,
    required List<int?> oldPages,
  }) async {
    try {
      final src = await Store.readJson('ink_$oldKey.json');
      final pages = src['pages'] as Map<String, dynamic>?;
      if (pages == null) return;
      final out = <String, dynamic>{};
      for (int i = 0; i < oldPages.length; i++) {
        final from = oldPages[i];
        if (from == null) continue;
        final v = pages['$from'];
        if (v != null) out['${i + 1}'] = v;
      }
      await Store.writeJson('ink_$newKey.json', {'pages': out});
    } catch (_) {}
  }

  // ----- pen pointer handling -----

  double _factorFor(double? pressure, Offset prev, Offset cur) {
    double target;
    if (pressure != null) {
      target = 0.35 + 1.1 * pressure;
    } else {
      target = (1.3 - (cur - prev).distance / 10).clamp(0.4, 1.3).toDouble();
    }
    _lastFactor = _lastFactor * 0.6 + target * 0.4;
    return _lastFactor;
  }

  void down(int id, int page, Offset pos, Size size, {double? pressure}) {
    if (_activePointer != null || _tool == InkTool.scroll) return;
    _activePointer = id;
    _activeTool = _tool;
    _page = page;
    _size = size;
    if (_tool == InkTool.lasso) {
      _lassoDown(page, pos, size);
      notifyListeners();
      return;
    }
    if (_tool == InkTool.eraser) {
      _erased = [];
      _eraseAt(page, pos, size);
    } else {
      final hl = _tool == InkTool.highlighter;
      final px = hl ? highlighterWidth : penWidth;
      final style = hl ? InkStyle.ballpoint : penStyle;
      _lastFactor = 1.0;
      final s = InkStroke(
        hl ? highlighterColor : penColor,
        px / size.width,
        hl,
        pts: [Offset(pos.dx / size.width, pos.dy / size.height)],
        style: style.index,
        factors: style == InkStyle.fountain
            ? [_factorFor(pressure, pos, pos)]
            : null,
      );
      _current = s;
      (_strokes[page] ??= []).add(s);
    }
    notifyListeners();
  }

  void move(int id, Offset pos, Size size, {double? pressure}) {
    if (id != _activePointer) return;
    if (_activeTool == InkTool.lasso) {
      _lassoMove(pos, size);
    } else if (_activeTool == InkTool.eraser) {
      _eraseAt(_page, pos, size);
    } else {
      final c = _current;
      if (c == null) return;
      final p = Offset(pos.dx / size.width, pos.dy / size.height);
      final last = c.points.last;
      if ((p - last).distance * size.width < 0.8) return;
      if (c.factors != null) {
        final prevPx = Offset(last.dx * size.width, last.dy * size.height);
        c.factors!.add(_factorFor(pressure, prevPx, pos));
      }
      c.points.add(p);
    }
    notifyListeners();
  }

  void up(int id) {
    if (id != _activePointer) return;
    _activePointer = null;
    if (_activeTool == InkTool.lasso) {
      _lassoUp();
    } else if (_activeTool == InkTool.eraser) {
      if (_erased.isNotEmpty) {
        _history.add(_InkAction.remove(_page, _erased));
        _scheduleSave();
      }
      _erased = [];
    } else if (_current != null) {
      final s = _current!;
      _current = null;
      if (scribbleErase && _activeTool == InkTool.pen && _scribbleErase(s)) {
        // the scribble removed older strokes and vanished itself
      } else {
        _history.add(_InkAction.add(_page, [s]));
      }
      _scheduleSave();
    }
    notifyListeners();
  }

  void undo() {
    if (_history.isEmpty || _activePointer != null) return;
    _sel = [];
    final a = _history.removeLast();
    final list = (_strokes[a.page] ??= []);
    switch (a.kind) {
      case 0:
        for (final s in a.strokes) {
          list.remove(s);
        }
        break;
      case 1:
        list.addAll(a.strokes);
        break;
      default:
        for (int i = 0; i < a.strokes.length; i++) {
          a.strokes[i].points
            ..clear()
            ..addAll(a.before![i]);
          a.strokes[i].width = a.beforeW![i];
        }
    }
    _scheduleSave();
    notifyListeners();
  }

  // ----- lasso select -----

  List<Offset>? lassoFor(int page) =>
      (_dragMode == 1 && _lassoPage == page && _lasso.length > 1)
          ? _lasso
          : null;

  /// Bounding box of the selection (normalised), or null.
  Rect? selRectFor(int page) {
    if (_sel.isEmpty || _selPage != page) return null;
    double minX = 2, minY = 2, maxX = -1, maxY = -1;
    for (final s in _sel) {
      for (final p in s.points) {
        minX = math.min(minX, p.dx);
        maxX = math.max(maxX, p.dx);
        minY = math.min(minY, p.dy);
        maxY = math.max(maxY, p.dy);
      }
    }
    if (maxX < minX) return null;
    const pad = 0.012;
    return Rect.fromLTRB(minX - pad, minY - pad, maxX + pad, maxY + pad);
  }

  void _snapshot() {
    _snapPts = [for (final s in _sel) List<Offset>.of(s.points)];
    _snapW = [for (final s in _sel) s.width];
  }

  void _lassoDown(int page, Offset pos, Size size) {
    _dragMode = 1;
    final r = selRectFor(page);
    if (r != null) {
      final px = Rect.fromLTRB(r.left * size.width, r.top * size.height,
          r.right * size.width, r.bottom * size.height);
      final corners = [px.topLeft, px.topRight, px.bottomRight, px.bottomLeft];
      int hit = -1;
      for (int i = 0; i < 4; i++) {
        if ((corners[i] - pos).distance <= 32) {
          hit = i;
          break;
        }
      }
      if (hit >= 0) {
        _dragMode = 3;
        _handlePt = corners[hit];
        _anchor = corners[(hit + 2) % 4];
        _snapshot();
      } else if (px.inflate(10).contains(pos)) {
        _dragMode = 2;
        _dragStart = pos;
        _snapshot();
      }
    }
    if (_dragMode == 1) {
      _sel = [];
      _lasso = [Offset(pos.dx / size.width, pos.dy / size.height)];
      _lassoPage = page;
    }
  }

  void _lassoMove(Offset pos, Size size) {
    if (_dragMode == 1) {
      final p = Offset(pos.dx / size.width, pos.dy / size.height);
      if ((p - _lasso.last).distance * size.width >= 2) _lasso.add(p);
    } else if (_dragMode == 2) {
      final dn = Offset((pos.dx - _dragStart.dx) / size.width,
          (pos.dy - _dragStart.dy) / size.height);
      for (int i = 0; i < _sel.length; i++) {
        final pts = _sel[i].points;
        for (int j = 0; j < pts.length; j++) {
          pts[j] = _snapPts[i][j] + dn;
        }
      }
    } else if (_dragMode == 3) {
      final v = _handlePt - _anchor;
      final vv = v.dx * v.dx + v.dy * v.dy;
      if (vv == 0) return;
      final w = pos - _anchor;
      final sc = ((w.dx * v.dx + w.dy * v.dy) / vv).clamp(0.1, 8.0).toDouble();
      final an = Offset(_anchor.dx / size.width, _anchor.dy / size.height);
      for (int i = 0; i < _sel.length; i++) {
        final pts = _sel[i].points;
        for (int j = 0; j < pts.length; j++) {
          pts[j] = an + (_snapPts[i][j] - an) * sc;
        }
        _sel[i].width = _snapW[i] * sc;
      }
    }
  }

  void _lassoUp() {
    if (_dragMode == 1) {
      final poly = _lasso;
      final found = <InkStroke>[];
      if (poly.length >= 3) {
        for (final s in strokesOf(_lassoPage)) {
          if (s.points.isEmpty) continue;
          int inside = 0;
          for (final p in s.points) {
            if (_inPoly(p, poly)) inside++;
          }
          if (inside / s.points.length >= 0.5) found.add(s);
        }
      }
      _sel = found;
      _selPage = _lassoPage;
      _lasso = [];
    } else if (_dragMode == 2 || _dragMode == 3) {
      _history.add(_InkAction.transform(
          _selPage, List<InkStroke>.of(_sel), _snapPts, _snapW));
      _scheduleSave();
    }
    _dragMode = 0;
  }

  bool _inPoly(Offset p, List<Offset> poly) {
    bool c = false;
    for (int i = 0, j = poly.length - 1; i < poly.length; j = i++) {
      final a = poly[i], b = poly[j];
      if ((a.dy > p.dy) != (b.dy > p.dy) &&
          p.dx < (b.dx - a.dx) * (p.dy - a.dy) / (b.dy - a.dy) + a.dx) {
        c = !c;
      }
    }
    return c;
  }

  void clearSelection() {
    _sel = [];
    notifyListeners();
  }

  void deleteSelection() {
    if (_sel.isEmpty) return;
    final list = _strokes[_selPage];
    if (list != null) {
      for (final s in _sel) {
        list.remove(s);
      }
    }
    _history.add(_InkAction.remove(_selPage, List<InkStroke>.of(_sel)));
    _sel = [];
    _scheduleSave();
    notifyListeners();
  }

  void copySelection() {
    if (_sel.isEmpty) return;
    clipboard = [for (final s in _sel) s.copy()];
    notifyListeners();
  }

  void duplicateSelection() {
    if (_sel.isEmpty) return;
    final copies = [for (final s in _sel) s.copy()..shift(0.03, 0.03)];
    (_strokes[_selPage] ??= []).addAll(copies);
    _history.add(_InkAction.add(_selPage, List<InkStroke>.of(copies)));
    _sel = copies;
    _scheduleSave();
    notifyListeners();
  }

  void paste(int page) {
    if (clipboard.isEmpty) return;
    final copies = [for (final s in clipboard) s.copy()..shift(0.02, 0.02)];
    (_strokes[page] ??= []).addAll(copies);
    _history.add(_InkAction.add(page, List<InkStroke>.of(copies)));
    _sel = copies;
    _selPage = page;
    _scheduleSave();
    notifyListeners();
  }

  // ----- scribble to erase -----

  bool _scribbleErase(InkStroke s) {
    final size = _size;
    if (size == null) return false;
    final pts = [
      for (final p in s.points) Offset(p.dx * size.width, p.dy * size.height)
    ];
    if (pts.length < 12) return false;

    final simp = <Offset>[pts.first];
    for (final p in pts) {
      if ((p - simp.last).distance >= 8) simp.add(p);
    }
    if (simp.length < 8) return false;

    double len = 0;
    double minX = simp.first.dx, maxX = simp.first.dx;
    double minY = simp.first.dy, maxY = simp.first.dy;
    for (int i = 0; i < simp.length; i++) {
      if (i > 0) len += (simp[i] - simp[i - 1]).distance;
      minX = math.min(minX, simp[i].dx);
      maxX = math.max(maxX, simp[i].dx);
      minY = math.min(minY, simp[i].dy);
      maxY = math.max(maxY, simp[i].dy);
    }
    final diag =
        math.sqrt((maxX - minX) * (maxX - minX) + (maxY - minY) * (maxY - minY));
    if (diag < 20 || len < 3.5 * diag) return false;

    int reversals = 0;
    for (int i = 2; i < simp.length; i++) {
      final a = simp[i - 1] - simp[i - 2];
      final b = simp[i] - simp[i - 1];
      final cos = (a.dx * b.dx + a.dy * b.dy) / (a.distance * b.distance);
      if (cos < -0.3) {
        reversals++;
        i++;
      }
    }
    if (reversals < 4) return false;

    final list = _strokes[_page];
    if (list == null) return false;
    final hit = <InkStroke>[];
    for (final t in list) {
      if (identical(t, s)) continue;
      final tp = [
        for (final p in t.points) Offset(p.dx * size.width, p.dy * size.height)
      ];
      if (tp.isEmpty) continue;
      final r = 14 + t.width * size.width / 2;
      int near = 0;
      for (final p in tp) {
        for (int i = 1; i < simp.length; i++) {
          if (_segDist(p, simp[i - 1], simp[i]) <= r) {
            near++;
            break;
          }
        }
      }
      if (near / tp.length >= 0.4) hit.add(t);
    }
    if (hit.isEmpty) return false;

    list.remove(s);
    for (final t in hit) {
      list.remove(t);
    }
    _history.add(_InkAction.remove(_page, hit));
    return true;
  }

  // ----- erasing -----

  void _eraseAt(int page, Offset pos, Size size) {
    final list = _strokes[page];
    if (list == null) return;
    list.removeWhere((s) {
      final r = eraserRadius + s.width * size.width / 2;
      final hit = _hits(s, pos, size, r);
      if (hit) _erased.add(s);
      return hit;
    });
  }

  bool _hits(InkStroke s, Offset pos, Size size, double r) {
    Offset px(Offset n) => Offset(n.dx * size.width, n.dy * size.height);
    final pts = s.points;
    if (pts.length == 1) return (px(pts[0]) - pos).distance <= r;
    for (int i = 1; i < pts.length; i++) {
      if (_segDist(pos, px(pts[i - 1]), px(pts[i])) <= r) return true;
    }
    return false;
  }

  double _segDist(Offset p, Offset a, Offset b) {
    final ab = b - a;
    final l2 = ab.dx * ab.dx + ab.dy * ab.dy;
    if (l2 == 0) return (p - a).distance;
    final ap = p - a;
    final t = ((ap.dx * ab.dx + ap.dy * ab.dy) / l2).clamp(0.0, 1.0).toDouble();
    final proj = Offset(a.dx + ab.dx * t, a.dy + ab.dy * t);
    return (p - proj).distance;
  }

  @override
  void dispose() {
    flush();
    drawing.dispose();
    super.dispose();
  }
}

// ---------------------------------------------------------------------------
// Painting
// ---------------------------------------------------------------------------

Path _dashed(Path source, double on, double off) {
  final out = Path();
  for (final m in source.computeMetrics()) {
    double d = 0;
    while (d < m.length) {
      out.addPath(m.extractPath(d, math.min(d + on, m.length)), Offset.zero);
      d += on + off;
    }
  }
  return out;
}

class InkPainter extends CustomPainter {
  InkPainter(this.strokes, this.invert, {this.lasso, this.selRect});
  final List<InkStroke> strokes;
  final bool invert;
  final List<Offset>? lasso; // normalised
  final Rect? selRect; // normalised

  @override
  void paint(Canvas canvas, Size size) {
    for (final s in strokes) {
      _paintStroke(canvas, size, s);
    }
    final l = lasso;
    if (l != null && l.length > 1) {
      final path = Path()..moveTo(l[0].dx * size.width, l[0].dy * size.height);
      for (int i = 1; i < l.length; i++) {
        path.lineTo(l[i].dx * size.width, l[i].dy * size.height);
      }
      path.close();
      canvas.drawPath(
        _dashed(path, 7, 5),
        Paint()
          ..color = const Color(0xFF1565C0)
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.6,
      );
    }
    final r = selRect;
    if (r != null) {
      final px = Rect.fromLTRB(r.left * size.width, r.top * size.height,
          r.right * size.width, r.bottom * size.height);
      canvas.drawPath(
        _dashed(Path()..addRect(px), 7, 5),
        Paint()
          ..color = const Color(0xFF1565C0)
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.6,
      );
      for (final c in [px.topLeft, px.topRight, px.bottomRight, px.bottomLeft]) {
        canvas.drawCircle(c, 8, Paint()..color = Colors.white);
        canvas.drawCircle(
          c,
          8,
          Paint()
            ..color = const Color(0xFF1565C0)
            ..style = PaintingStyle.stroke
            ..strokeWidth = 2,
        );
      }
    }
  }

  void _paintStroke(Canvas canvas, Size size, InkStroke s) {
    int c = s.color;
    if (invert) c = (c & 0xFF000000) | (~c & 0x00FFFFFF);
    if (s.highlighter) {
      c = (0x59 << 24) | (c & 0x00FFFFFF);
    } else if (s.style == InkStyle.pencil.index) {
      c = (0xA6 << 24) | (c & 0x00FFFFFF);
    }
    double w = math.max(s.width * size.width, 0.5);
    if (s.style == InkStyle.pencil.index && !s.highlighter) w *= 0.85;
    final paint = Paint()
      ..color = Color(c)
      ..style = PaintingStyle.stroke
      ..strokeWidth = w
      ..strokeCap = s.highlighter ? StrokeCap.butt : StrokeCap.round
      ..strokeJoin = StrokeJoin.round
      ..isAntiAlias = true;
    final pts = [
      for (final p in s.points) Offset(p.dx * size.width, p.dy * size.height)
    ];
    if (pts.isEmpty) return;
    final f = s.factors;
    if (!s.highlighter &&
        s.style == InkStyle.fountain.index &&
        f != null &&
        f.length == pts.length) {
      if (pts.length == 1) {
        paint.style = PaintingStyle.fill;
        canvas.drawCircle(pts[0], w * f[0] / 2, paint);
        return;
      }
      for (int i = 1; i < pts.length; i++) {
        paint.strokeWidth = math.max(w * (f[i - 1] + f[i]) / 2, 0.5);
        canvas.drawLine(pts[i - 1], pts[i], paint);
      }
      return;
    }
    if (pts.length == 1) {
      paint.style = PaintingStyle.fill;
      canvas.drawCircle(pts[0], w / 2, paint);
      return;
    }
    final path = Path()..moveTo(pts[0].dx, pts[0].dy);
    for (int i = 1; i < pts.length - 1; i++) {
      final mx = (pts[i].dx + pts[i + 1].dx) / 2;
      final my = (pts[i].dy + pts[i + 1].dy) / 2;
      path.quadraticBezierTo(pts[i].dx, pts[i].dy, mx, my);
    }
    path.lineTo(pts.last.dx, pts.last.dy);
    canvas.drawPath(path, paint);
  }

  @override
  bool shouldRepaint(covariant InkPainter oldDelegate) => true;
}

// ---------------------------------------------------------------------------
// Input
// ---------------------------------------------------------------------------

double? _pressureOf(PointerEvent e) {
  if (e.pressureMax > e.pressureMin) {
    return ((e.pressure - e.pressureMin) / (e.pressureMax - e.pressureMin))
        .clamp(0.0, 1.0)
        .toDouble();
  }
  return null;
}

/// Wins the touch contest only for pen (and mouse) input, so fingers keep
/// scrolling and zooming the PDF underneath.
class _PenRecognizer extends OneSequenceGestureRecognizer {
  _PenRecognizer()
      : super(supportedDevices: {
          PointerDeviceKind.stylus,
          PointerDeviceKind.invertedStylus,
          PointerDeviceKind.mouse,
        });

  void Function(PointerDownEvent e)? onPenDown;
  void Function(PointerMoveEvent e)? onPenMove;
  void Function(PointerEvent e)? onPenEnd;

  @override
  void addAllowedPointer(PointerDownEvent event) {
    startTrackingPointer(event.pointer, event.transform);
    resolve(GestureDisposition.accepted);
    onPenDown?.call(event);
  }

  @override
  void handleEvent(PointerEvent event) {
    if (event is PointerMoveEvent) {
      onPenMove?.call(event);
    } else if (event is PointerUpEvent || event is PointerCancelEvent) {
      onPenEnd?.call(event);
      stopTrackingPointer(event.pointer);
    }
  }

  @override
  String get debugDescription => 'pen';

  @override
  void didStopTrackingLastPointer(int pointer) {}
}

/// Sits on top of one PDF page: draws saved strokes and catches pen input.
class PageInk extends StatelessWidget {
  const PageInk({super.key, required this.model, required this.page});
  final InkModel model;
  final int page;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: model,
      builder: (context, _) {
        return LayoutBuilder(
          builder: (context, constraints) {
            final size = constraints.biggest;
            final selRect = model.selRectFor(page);
            final canvas = CustomPaint(
              size: size,
              painter: InkPainter(
                List<InkStroke>.of(model.strokesOf(page)),
                model.invertInk,
                lasso: model.lassoFor(page),
                selRect: selRect,
              ),
            );

            Widget surface;
            if (!model.isDrawing) {
              surface = IgnorePointer(child: canvas);
            } else if (model.stylusOnly) {
              surface = RawGestureDetector(
                behavior: HitTestBehavior.translucent,
                gestures: {
                  _PenRecognizer:
                      GestureRecognizerFactoryWithHandlers<_PenRecognizer>(
                    () => _PenRecognizer(),
                    (r) {
                      r.onPenDown = (e) => model.down(
                          e.pointer, page, e.localPosition, size,
                          pressure: _pressureOf(e));
                      r.onPenMove = (e) => model.move(
                          e.pointer, e.localPosition, size,
                          pressure: _pressureOf(e));
                      r.onPenEnd = (e) => model.up(e.pointer);
                    },
                  ),
                },
                // IgnorePointer: the drawing itself must not "hit", otherwise
                // it would block fingers from reaching the PDF underneath.
                child: IgnorePointer(child: canvas),
              );
            } else {
              surface = Listener(
                behavior: HitTestBehavior.opaque,
                onPointerDown: (e) => model.down(
                    e.pointer, page, e.localPosition, size,
                    pressure: _pressureOf(e)),
                onPointerMove: (e) => model.move(
                    e.pointer, e.localPosition, size,
                    pressure: _pressureOf(e)),
                onPointerUp: (e) => model.up(e.pointer),
                onPointerCancel: (e) => model.up(e.pointer),
                child: canvas,
              );
            }

            Widget? bar;
            if (selRect != null) {
              final left = (selRect.left * size.width)
                  .clamp(0.0, math.max(0.0, size.width - 190.0))
                  .toDouble();
              double top = selRect.top * size.height - 54;
              if (top < 0) top = selRect.bottom * size.height + 8;
              bar = Positioned(
                left: left,
                top: top,
                child: Material(
                  elevation: 6,
                  borderRadius: BorderRadius.circular(24),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      IconButton(
                        tooltip: 'Copy',
                        icon: const Icon(Icons.copy),
                        onPressed: model.copySelection,
                      ),
                      IconButton(
                        tooltip: 'Duplicate',
                        icon: const Icon(Icons.control_point_duplicate),
                        onPressed: model.duplicateSelection,
                      ),
                      IconButton(
                        tooltip: 'Delete',
                        icon: const Icon(Icons.delete_outline),
                        onPressed: model.deleteSelection,
                      ),
                      IconButton(
                        tooltip: 'Deselect',
                        icon: const Icon(Icons.close),
                        onPressed: model.clearSelection,
                      ),
                    ],
                  ),
                ),
              );
            }
            return Stack(
              clipBehavior: Clip.none,
              children: [
                Positioned.fill(child: surface),
                if (bar != null) bar,
              ],
            );
          },
        );
      },
    );
  }
}
