import 'dart:async';
import 'dart:ffi' as ffi;
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:ffi/ffi.dart';
import 'package:pdf/pdf.dart' as pdfw;
import 'package:pdf/widgets.dart' as pw;
import 'package:pdfium_dart/pdfium_dart.dart' as pdfium;
import 'package:pdfrx/pdfrx.dart';

import 'ink.dart';

/// Makes a copy of [src] in which the chosen [pages] are wider: the original
/// page stays on the left and [notesRatio] times its width of blank space is
/// added on the right (for rough notes).
Future<void> makeHalfPdf({
  required String src,
  required String dst,
  required Set<int> pages,
  required double notesRatio,
}) async {
  final doc = await PdfDocument.openFile(src);
  try {
    await doc.useNativeDocumentHandle((int handle) {
      final lib = pdfium.getPdfium();
      final d = pdfium.FPDF_DOCUMENT.fromAddress(handle);
      final count = lib.FPDF_GetPageCount(d);
      final pl = calloc<ffi.Float>();
      final pb = calloc<ffi.Float>();
      final pr = calloc<ffi.Float>();
      final pt = calloc<ffi.Float>();
      try {
        for (final n in pages) {
          if (n < 1 || n > count) continue;
          final page = lib.FPDF_LoadPage(d, n - 1);
          if (page.address == 0) continue;
          try {
            var ok = lib.FPDFPage_GetCropBox(page, pl, pb, pr, pt) != 0;
            if (!ok) ok = lib.FPDFPage_GetMediaBox(page, pl, pb, pr, pt) != 0;
            if (!ok) continue;
            double l = pl.value, b = pb.value, r = pr.value, t = pt.value;
            final rot = lib.FPDFPage_GetRotation(page) & 3;
            final visualWidth = (rot == 1 || rot == 3) ? (t - b) : (r - l);
            final extra = visualWidth * notesRatio;
            switch (rot) {
              case 0:
                r += extra;
                break;
              case 1:
                t += extra;
                break;
              case 2:
                l -= extra;
                break;
              default:
                b -= extra;
            }
            lib.FPDFPage_SetMediaBox(page, l, b, r, t);
            lib.FPDFPage_SetCropBox(page, l, b, r, t);
          } finally {
            lib.FPDF_ClosePage(page);
          }
        }
      } finally {
        calloc.free(pl);
        calloc.free(pb);
        calloc.free(pr);
        calloc.free(pt);
      }
    });
    final bytes = await doc.encodePdf();
    await File(dst).writeAsBytes(bytes, flush: true);
  } finally {
    doc.dispose();
  }
}

Future<ui.Image> toUiImage(PdfImage img) {
  final c = Completer<ui.Image>();
  ui.decodeImageFromPixels(
    img.pixels,
    img.width,
    img.height,
    ui.PixelFormat.bgra8888,
    c.complete,
  );
  return c.future;
}

/// Builds a new PDF of the chosen pages with your pen notes drawn on them.
/// Pages are saved as pictures, so text in the new file cannot be selected.
Future<Uint8List> exportAnnotated({
  required String path,
  required Set<int> pages,
  required InkModel ink,
  required void Function(int done, int total) onProgress,
}) async {
  final doc = await PdfDocument.openFile(path);
  try {
    await doc.loadPagesProgressively();
    final out = pw.Document();
    final list = pages.toList()..sort();
    int done = 0;
    for (final n in list) {
      if (n < 1 || n > doc.pages.length) continue;
      final page = doc.pages[n - 1];
      const targetW = 1500.0;
      final w = targetW.round();
      final h = (targetW * page.height / page.width).round();
      final img = await page.render(
        x: 0,
        y: 0,
        width: w,
        height: h,
        fullWidth: w.toDouble(),
        fullHeight: h.toDouble(),
        backgroundColor: 0xFFFFFFFF,
      );
      if (img == null) continue;
      final base = await toUiImage(img);
      final recorder = ui.PictureRecorder();
      final canvas = ui.Canvas(
        recorder,
        ui.Rect.fromLTWH(0, 0, w.toDouble(), h.toDouble()),
      );
      canvas.drawImage(base, ui.Offset.zero, ui.Paint());
      InkPainter(ink.strokesOf(n), false)
          .paint(canvas, ui.Size(w.toDouble(), h.toDouble()));
      final composed = await recorder.endRecording().toImage(w, h);
      final data = await composed.toByteData(format: ui.ImageByteFormat.png);
      final png = data!.buffer.asUint8List();
      base.dispose();
      composed.dispose();
      img.dispose();

      final pageWidth = page.width;
      final pageHeight = page.height;
      out.addPage(
        pw.Page(
          pageFormat: pdfw.PdfPageFormat(pageWidth, pageHeight),
          margin: pw.EdgeInsets.zero,
          build: (ctx) => pw.Image(
            pw.MemoryImage(png),
            width: pageWidth,
            height: pageHeight,
            fit: pw.BoxFit.fill,
          ),
        ),
      );
      done++;
      onProgress(done, list.length);
      await Future<void>.delayed(Duration.zero);
    }
    return await out.save();
  } finally {
    doc.dispose();
  }
}


// ---------------------------------------------------------------------------
// Page operations (insert blank, duplicate, move, delete)
// ---------------------------------------------------------------------------

/// One page of the rebuilt PDF: either an old page (1-based) or a blank page.
class PageSpec {
  PageSpec.page(int this.from)
      : width = 0,
        height = 0;
  PageSpec.blank(this.width, this.height) : from = null;

  final int? from;
  final double width;
  final double height;
}

Future<Uint8List> _blankPdf(double w, double h) async {
  final d = pw.Document();
  d.addPage(
    pw.Page(
      pageFormat: pdfw.PdfPageFormat(w, h),
      margin: pw.EdgeInsets.zero,
      build: (ctx) => pw.SizedBox(),
    ),
  );
  return d.save();
}

/// Writes a new PDF at [dst] made of the pages listed in [specs].
Future<void> rebuildPdf({
  required String src,
  required String dst,
  required List<PageSpec> specs,
}) async {
  final doc = await PdfDocument.openFile(src);
  final extra = <PdfDocument>[];
  try {
    await doc.loadPagesProgressively();
    final list = <PdfPage>[];
    for (final s in specs) {
      if (s.from != null) {
        list.add(doc.pages[s.from! - 1]);
      } else {
        final bytes = await _blankPdf(s.width, s.height);
        final b = await PdfDocument.openData(
          bytes,
          sourceName: 'blank-${DateTime.now().microsecondsSinceEpoch}-${extra.length}',
        );
        extra.add(b);
        await b.loadPagesProgressively();
        list.add(b.pages[0]);
      }
    }
    doc.pages = list;
    await doc.assemble();
    final out = await doc.encodePdf();
    await File(dst).writeAsBytes(out, flush: true);
  } finally {
    for (final e in extra) {
      e.dispose();
    }
    doc.dispose();
  }
}

/// Keeps small page pictures for the side panel.
class ThumbCache {
  final Map<int, ui.Image> _images = {};
  final List<int> _order = [];

  Future<ui.Image?> get(PdfDocument doc, int index) async {
    final hit = _images[index];
    if (hit != null) return hit;
    final page = doc.pages[index];
    const w = 200;
    final h = (w * page.height / page.width).round().clamp(40, 600).toInt();
    final img = await page.render(
      x: 0,
      y: 0,
      width: w,
      height: h,
      fullWidth: w.toDouble(),
      fullHeight: h.toDouble(),
      backgroundColor: 0xFFFFFFFF,
    );
    if (img == null) return null;
    final out = await toUiImage(img);
    img.dispose();
    _images[index] = out;
    _order.add(index);
    if (_order.length > 160) {
      _images.remove(_order.removeAt(0));
    }
    return out;
  }
}
