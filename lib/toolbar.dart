import 'package:flutter/material.dart';

import 'ink.dart';

const List<int> _palette = [
  0xFF000000, 0xFF616161, 0xFFFFFFFF, 0xFFD32F2F, 0xFFF57C00, 0xFFFBC02D,
  0xFF8BC34A, 0xFF388E3C, 0xFF00897B, 0xFF00BCD4, 0xFF1976D2, 0xFF303F9F,
  0xFF7B1FA2, 0xFFE91E63, 0xFF5D4037, 0xFFFF80AB,
];

class InkToolbar extends StatelessWidget {
  const InkToolbar({
    super.key,
    required this.model,
    this.trailing,
    this.onSettingsChanged,
    this.currentPage,
  });

  final InkModel model;
  final Widget? trailing;
  final VoidCallback? onSettingsChanged;
  final int Function()? currentPage;

  Future<void> _pickColor(BuildContext context) async {
    await showDialog<void>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setLocal) {
          final c = model.color;
          final int r = (c >> 16) & 0xFF, g = (c >> 8) & 0xFF, b = c & 0xFF;
          void setRgb(int nr, int ng, int nb) {
            model.color = 0xFF000000 | (nr << 16) | (ng << 8) | nb;
            setLocal(() {});
          }

          Widget slider(String label, int v, ValueChanged<double> f) => Row(
                children: [
                  SizedBox(width: 20, child: Text(label)),
                  Expanded(
                    child: Slider(
                      value: v.toDouble(),
                      min: 0,
                      max: 255,
                      onChanged: f,
                    ),
                  ),
                ],
              );

          return AlertDialog(
            title: const Text('Ink colour'),
            content: SizedBox(
              width: 320,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      for (final p in _palette)
                        GestureDetector(
                          onTap: () {
                            model.color = p;
                            setLocal(() {});
                          },
                          child: Container(
                            width: 36,
                            height: 36,
                            decoration: BoxDecoration(
                              color: Color(p),
                              shape: BoxShape.circle,
                              border: Border.all(
                                color: p == model.color
                                    ? Colors.indigo
                                    : Colors.grey,
                                width: p == model.color ? 3 : 1,
                              ),
                            ),
                          ),
                        ),
                    ],
                  ),
                  const SizedBox(height: 12),
                  Container(height: 28, color: Color(model.color)),
                  slider('R', r, (v) => setRgb(v.toInt(), g, b)),
                  slider('G', g, (v) => setRgb(r, v.toInt(), b)),
                  slider('B', b, (v) => setRgb(r, g, v.toInt())),
                ],
              ),
            ),
            actions: [
              FilledButton(
                onPressed: () => Navigator.pop(ctx),
                child: const Text('Done'),
              ),
            ],
          );
        },
      ),
    );
  }

  Widget _toolButton(InkTool t, IconData icon, String tip) {
    final selected = model.tool == t;
    return IconButton(
      tooltip: tip,
      isSelected: selected,
      icon: Icon(icon),
      style: selected
          ? IconButton.styleFrom(backgroundColor: Colors.indigo.withAlpha(40))
          : null,
      onPressed: () => model.setTool(t),
    );
  }

  Widget _toggle(bool on, IconData icon, String tip, ValueChanged<bool> f) {
    return IconButton(
      tooltip: tip,
      isSelected: on,
      icon: Icon(icon),
      style: on
          ? IconButton.styleFrom(backgroundColor: Colors.teal.withAlpha(50))
          : null,
      onPressed: () {
        f(!on);
        onSettingsChanged?.call();
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: model,
      builder: (context, _) {
        final t = model.tool;
        double min = 1, max = 12;
        if (t == InkTool.highlighter) {
          min = 8;
          max = 40;
        } else if (t == InkTool.eraser) {
          min = 6;
          max = 40;
        }
        return Material(
          elevation: 4,
          child: SafeArea(
            top: false,
            child: SizedBox(
              height: 60,
              child: SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: Row(
                  children: [
                    const SizedBox(width: 8),
                    _toolButton(
                        InkTool.scroll, Icons.pan_tool_alt, 'Scroll / zoom'),
                    _toolButton(InkTool.pen, Icons.edit, 'Pen'),
                    if (t == InkTool.pen)
                      PopupMenuButton<InkStyle>(
                        tooltip: 'Pen type',
                        icon: const Icon(Icons.arrow_drop_down_circle_outlined),
                        initialValue: model.penStyle,
                        onSelected: (v) {
                          model.setPenStyle(v);
                          onSettingsChanged?.call();
                        },
                        itemBuilder: (_) => const [
                          PopupMenuItem(
                              value: InkStyle.ballpoint,
                              child: Text('Ballpoint (normal)')),
                          PopupMenuItem(
                              value: InkStyle.fountain,
                              child: Text('Fountain (pressure / speed)')),
                          PopupMenuItem(
                              value: InkStyle.pencil, child: Text('Pencil (soft)')),
                        ],
                      ),
                    _toolButton(
                        InkTool.highlighter, Icons.highlight, 'Highlighter'),
                    _toolButton(
                        InkTool.eraser, Icons.auto_fix_normal, 'Eraser'),
                    _toolButton(InkTool.lasso, Icons.highlight_alt,
                        'Select (draw a loop around your ink)'),
                    if (t == InkTool.lasso && model.clipboard.isNotEmpty)
                      IconButton(
                        tooltip: 'Paste on this page',
                        icon: const Icon(Icons.content_paste),
                        onPressed: currentPage == null
                            ? null
                            : () => model.paste(currentPage!()),
                      ),
                    IconButton(
                      tooltip: 'Undo',
                      icon: const Icon(Icons.undo),
                      onPressed: model.canUndo ? model.undo : null,
                    ),
                    if (t == InkTool.pen || t == InkTool.highlighter)
                      GestureDetector(
                        onTap: () => _pickColor(context),
                        child: Container(
                          width: 34,
                          height: 34,
                          margin: const EdgeInsets.symmetric(horizontal: 8),
                          decoration: BoxDecoration(
                            color: Color(model.color),
                            shape: BoxShape.circle,
                            border: Border.all(color: Colors.grey, width: 2),
                          ),
                        ),
                      ),
                    if (t != InkTool.scroll && t != InkTool.lasso)
                      SizedBox(
                        width: 180,
                        child: Slider(
                          value: model.width.clamp(min, max).toDouble(),
                          min: min,
                          max: max,
                          onChanged: (v) => model.width = v,
                        ),
                      ),
                    _toggle(model.scribbleErase, Icons.gesture,
                        'Scribble over ink with the pen to erase it',
                        model.setScribbleErase),
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 4),
                      child: FilterChip(
                        avatar: const Icon(Icons.touch_app, size: 18),
                        label: const Text('Pen only'),
                        tooltip:
                            'On: only the pen draws and fingers scroll/zoom. Off: fingers draw too.',
                        selected: model.stylusOnly,
                        onSelected: (v) {
                          model.setStylusOnly(v);
                          onSettingsChanged?.call();
                        },
                      ),
                    ),
                    const SizedBox(width: 8),
                    if (trailing != null) trailing!,
                    const SizedBox(width: 8),
                  ],
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}
