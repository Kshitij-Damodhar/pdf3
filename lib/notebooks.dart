import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:pdf/pdf.dart' as pdfw;
import 'package:pdf/widgets.dart' as pw;

import 'store.dart';

enum NotebookTemplate { blank, lined, grid, dotted }

class NotebookSpec {
  NotebookSpec(this.title, this.template, this.paper, this.landscape);
  final String title;
  final NotebookTemplate template;
  final int paper; // 0xAARRGGBB
  final bool landscape;
}

const List<(String, int)> _papers = [
  ('White', 0xFFFFFFFF),
  ('Cream', 0xFFFFF6DC),
  ('Grey', 0xFFECECEC),
  ('Blue', 0xFFE6F0FA),
  ('Green', 0xFFE8F4E5),
];

/// A PDF with [pages] empty sheets drawn in the chosen style.
Future<Uint8List> buildNotebookPdf(NotebookSpec spec, {int pages = 1}) async {
  final w = spec.landscape ? 842.0 : 595.0;
  final h = spec.landscape ? 595.0 : 842.0;
  final paper = pdfw.PdfColor.fromInt(spec.paper);
  final lineColor = pdfw.PdfColor.fromInt(0xFFA9B8CC);
  final doc = pw.Document();
  for (int p = 0; p < pages; p++) {
    doc.addPage(
      pw.Page(
        pageFormat: pdfw.PdfPageFormat(w, h),
        margin: pw.EdgeInsets.zero,
        build: (ctx) => pw.SizedBox.expand(
          child: pw.CustomPaint(
            painter: (canvas, size) {
              canvas
                ..setFillColor(paper)
                ..drawRect(0, 0, size.x, size.y)
                ..fillPath();
              canvas
                ..setStrokeColor(lineColor)
                ..setLineWidth(0.6);
              switch (spec.template) {
                case NotebookTemplate.lined:
                  for (double y = size.y - 90; y > 40; y -= 28) {
                    canvas.drawLine(40, y, size.x - 40, y);
                  }
                  canvas.strokePath();
                  break;
                case NotebookTemplate.grid:
                  for (double x = 0; x <= size.x; x += 20) {
                    canvas.drawLine(x, 0, x, size.y);
                  }
                  for (double y = 0; y <= size.y; y += 20) {
                    canvas.drawLine(0, y, size.x, y);
                  }
                  canvas.strokePath();
                  break;
                case NotebookTemplate.dotted:
                  canvas.setFillColor(lineColor);
                  for (double x = 20; x < size.x; x += 20) {
                    for (double y = 20; y < size.y; y += 20) {
                      canvas.drawEllipse(x, y, 1.1, 1.1);
                    }
                  }
                  canvas.fillPath();
                  break;
                case NotebookTemplate.blank:
                  break;
              }
            },
          ),
        ),
      ),
    );
  }
  return doc.save();
}

/// Writes a new notebook into the notebooks folder and returns its path.
Future<String> createNotebookFile(NotebookSpec spec) async {
  var name = spec.title.trim().replaceAll(RegExp(r'[\\/:*?"<>|]'), '_');
  if (name.isEmpty) name = 'Notebook';
  final dir = await Store.notebooks();
  final path = await Store.uniquePathIn(dir, '$name.pdf');
  final bytes = await buildNotebookPdf(spec);
  await File(path).writeAsBytes(bytes, flush: true);
  return path;
}

String notebookTitle(String path) {
  final n = Store.baseName(path);
  return n.toLowerCase().endsWith('.pdf') ? n.substring(0, n.length - 4) : n;
}

Future<NotebookSpec?> showNewNotebookDialog(BuildContext context) {
  final ctl = TextEditingController(text: 'My notebook');
  NotebookTemplate template = NotebookTemplate.lined;
  int paper = _papers.first.$2;
  bool landscape = false;
  return showDialog<NotebookSpec>(
    context: context,
    builder: (ctx) => StatefulBuilder(
      builder: (ctx, setLocal) => AlertDialog(
        title: const Text('New notebook'),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              TextField(
                controller: ctl,
                autofocus: true,
                decoration: const InputDecoration(labelText: 'Name'),
              ),
              const SizedBox(height: 16),
              const Text('Page style'),
              const SizedBox(height: 6),
              Wrap(
                spacing: 8,
                children: [
                  for (final t in NotebookTemplate.values)
                    ChoiceChip(
                      label: Text(
                          '${t.name[0].toUpperCase()}${t.name.substring(1)}'),
                      selected: template == t,
                      onSelected: (_) => setLocal(() => template = t),
                    ),
                ],
              ),
              const SizedBox(height: 16),
              const Text('Paper colour'),
              const SizedBox(height: 6),
              Wrap(
                spacing: 10,
                children: [
                  for (final p in _papers)
                    GestureDetector(
                      onTap: () => setLocal(() => paper = p.$2),
                      child: Container(
                        width: 38,
                        height: 38,
                        decoration: BoxDecoration(
                          color: Color(p.$2),
                          shape: BoxShape.circle,
                          border: Border.all(
                            color: paper == p.$2 ? Colors.indigo : Colors.grey,
                            width: paper == p.$2 ? 3 : 1,
                          ),
                        ),
                      ),
                    ),
                ],
              ),
              const SizedBox(height: 16),
              const Text('Page shape'),
              const SizedBox(height: 6),
              Wrap(
                spacing: 8,
                children: [
                  ChoiceChip(
                    label: const Text('Portrait'),
                    selected: !landscape,
                    onSelected: (_) => setLocal(() => landscape = false),
                  ),
                  ChoiceChip(
                    label: const Text('Landscape'),
                    selected: landscape,
                    onSelected: (_) => setLocal(() => landscape = true),
                  ),
                ],
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(
              ctx,
              NotebookSpec(ctl.text, template, paper, landscape),
            ),
            child: const Text('Create'),
          ),
        ],
      ),
    ),
  );
}
