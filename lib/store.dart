import 'dart:convert';
import 'dart:io';

import 'package:path_provider/path_provider.dart';

int fnv(String s) {
  int h = 0x811c9dc5;
  for (final u in s.codeUnits) {
    h ^= u;
    h = (h * 0x01000193) & 0xFFFFFFFF;
  }
  return h;
}

/// Small helpers for files kept inside the app's private storage.
class Store {
  static Directory? _docs;

  static Future<Directory> docs() async =>
      _docs ??= await getApplicationDocumentsDirectory();

  /// Folder where every PDF you open is kept (a private copy).
  static Future<Directory> library() async {
    final d = Directory('${(await docs()).path}/library');
    if (!await d.exists()) await d.create(recursive: true);
    return d;
  }

  /// Folder where your notebooks (PDF files made by the app) are kept.
  static Future<Directory> notebooks() async {
    final d = Directory('${(await docs()).path}/notebooks');
    if (!await d.exists()) await d.create(recursive: true);
    return d;
  }

  static String baseName(String path) => path.split('/').last;

  /// Copies pen notes + bookmarks when a file is renamed (the key depends on
  /// the file name).
  static Future<void> copyNotes(String oldPath, String newPath) async {
    try {
      final len = await File(oldPath).length();
      final ok = keyForNameLen(baseName(oldPath), len);
      final nk = keyForNameLen(baseName(newPath), len);
      for (final prefix in ['ink_', 'meta_']) {
        final src = await fileNamed('$prefix$ok.json');
        if (await src.exists()) {
          final dst = await fileNamed('$prefix$nk.json');
          await dst.writeAsString(await src.readAsString());
        }
      }
    } catch (_) {}
  }

  /// Removes the saved notes of a file (used when a notebook is deleted).
  static Future<void> deleteNotes(String path) async {
    try {
      final len = await File(path).length();
      final k = keyForNameLen(baseName(path), len);
      for (final prefix in ['ink_', 'meta_']) {
        final f = await fileNamed('$prefix$k.json');
        if (await f.exists()) await f.delete();
      }
    } catch (_) {}
  }

  /// Same PDF (same name and size) always gives the same key.
  static Future<String> keyFor(String pdfPath) async {
    final len = await File(pdfPath).length();
    return fnv('${baseName(pdfPath)}:$len').toRadixString(16);
  }

  /// Key for a file with the given name and size (used after a PDF is rebuilt).
  static String keyForNameLen(String name, int len) =>
      fnv('$name:$len').toRadixString(16);

  static Future<File> fileNamed(String name) async =>
      File('${(await docs()).path}/$name');

  static Future<Map<String, dynamic>> readJson(String name) async {
    try {
      final f = await fileNamed(name);
      if (await f.exists()) {
        return jsonDecode(await f.readAsString()) as Map<String, dynamic>;
      }
    } catch (_) {}
    return <String, dynamic>{};
  }

  static Future<void> writeJson(String name, Map<String, dynamic> data) async {
    try {
      final f = await fileNamed(name);
      await f.writeAsString(jsonEncode(data));
    } catch (_) {}
  }

  /// Adds/changes some keys in settings.json without losing the others.
  static Future<void> updateSettings(Map<String, dynamic> patch) async {
    final s = await readJson('settings.json');
    s.addAll(patch);
    await writeJson('settings.json', s);
  }

  /// Picks a file name inside the library that does not exist yet.
  static Future<String> uniqueLibraryPath(String fileName) async =>
      uniquePathIn(await library(), fileName);

  static Future<String> uniquePathIn(Directory lib, String fileName) async {
    String dot = '';
    String stem = fileName;
    final i = fileName.lastIndexOf('.');
    if (i > 0) {
      stem = fileName.substring(0, i);
      dot = fileName.substring(i);
    }
    var candidate = '${lib.path}/$fileName';
    var n = 2;
    while (await File(candidate).exists()) {
      candidate = '${lib.path}/$stem ($n)$dot';
      n++;
    }
    return candidate;
  }
}

/// Turns "10-25, 40" into {10..25, 40}. "all" or empty gives every page.
Set<int> parseRanges(String text, int maxPage) {
  final t = text.trim().toLowerCase();
  if (t.isEmpty || t == 'all') {
    return {for (int i = 1; i <= maxPage; i++) i};
  }
  final out = <int>{};
  for (final part in t.split(RegExp(r'[,;\s]+'))) {
    if (part.isEmpty) continue;
    final bits = part.split('-');
    final a = int.tryParse(bits[0]);
    final b = bits.length > 1 ? int.tryParse(bits[1]) : a;
    if (a == null || b == null) continue;
    final lo = a < b ? a : b;
    final hi = a < b ? b : a;
    for (int i = lo; i <= hi; i++) {
      if (i >= 1 && i <= maxPage) out.add(i);
    }
  }
  return out;
}

/// {1,2,3,7} -> "1-3, 7"
String formatRanges(Iterable<int> pages) {
  final list = pages.toList()..sort();
  if (list.isEmpty) return 'all';
  final parts = <String>[];
  int start = list.first, prev = list.first;
  for (int i = 1; i <= list.length; i++) {
    final cur = i < list.length ? list[i] : -1;
    if (cur != prev + 1) {
      parts.add(start == prev ? '$start' : '$start-$prev');
      start = cur;
    }
    prev = cur;
  }
  return parts.join(', ');
}
