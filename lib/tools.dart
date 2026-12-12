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

/// One page change done on the PDF file itself.
class PageEdit {
  PageEdit.blank(this.index, this.width, this.height)
      : kind = 0,
        to = 0;
  PageEdit.duplicate(this.index)
      : kind = 1,
        to = 0,
        width = 0,
        height = 0;
  PageEdit.move(this.index, this.to)
      : kind = 2,
        width = 0,
        height = 0;
  PageEdit.delete(this.index)
      : kind = 3,
        to = 0,
        width = 0,
        height = 0;

  final int kind; // 0 blank, 1 duplicate, 2 move, 3 delete
  final int index; // 0-based
  final int to; // move: final 0-based position
  final double width;
  final double height;
}

/// Applies [edit] to a copy of [src] and writes the result to [dst].
Future<void> editPdf({
  required String src,
  required String dst,
  required PageEdit edit,
}) async {
  final doc = await PdfDocument.openFile(src);
  try {
    await doc.useNativeDocumentHandle((int handle) {
      final lib = pdfium.getPdfium();
      final d = pdfium.FPDF_DOCUMENT.fromAddress(handle);
      final count = lib.FPDF_GetPageCount(d);
      final i = edit.index;
      final limit = edit.kind == 0 ? count : count - 1;
      if (i < 0 || i > limit) {
        throw StateError('Page ${i + 1} is outside this PDF ($count pages).');
      }
      switch (edit.kind) {
        case 0:
          final page = lib.FPDFPage_New(d, i, edit.width, edit.height);
          if (page.address == 0) throw StateError('Could not add a blank page.');
          lib.FPDF_ClosePage(page);
          break;
        case 1:
          final dupIdx = calloc<ffi.Int>();
          try {
            dupIdx.value = i;
            final ok = lib.FPDF_ImportPagesByIndex(d, d, dupIdx, 1, i + 1);
            if (ok == 0) throw StateError('Could not duplicate the page.');
          } finally {
            calloc.free(dupIdx);
          }
          break;
        case 2:
          final moveIdx = calloc<ffi.Int>();
          try {
            moveIdx.value = i;
            final ok = lib.FPDF_MovePages(d, moveIdx, 1, edit.to);
            if (ok == 0) throw StateError('Could not move the page.');
          } finally {
            calloc.free(moveIdx);
          }
          break;
        default:
          lib.FPDFPage_Delete(d, i);
      }
    });
    final bytes = await doc.encodePdf();
    await File(dst).writeAsBytes(bytes, flush: true);
  } finally {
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
