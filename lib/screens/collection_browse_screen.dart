import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';

import '../models/book_models.dart';

/// Просмотр коллекции направления: обложки можно листать вбок
/// (cover-flow) или переключить кнопкой «Обзор» в плитку-галерею.
class CollectionBrowseScreen extends StatefulWidget {
  final String title;
  final String subtitle;
  final List<Book> books;
  final Color accentColor;
  final void Function(Book book) onOpenBook;

  const CollectionBrowseScreen({
    super.key,
    required this.title,
    required this.subtitle,
    required this.books,
    required this.accentColor,
    required this.onOpenBook,
  });

  @override
  State<CollectionBrowseScreen> createState() => _CollectionBrowseScreenState();
}

class _CollectionBrowseScreenState extends State<CollectionBrowseScreen> {
  static const _bg = Color(0xFF0F0D0B);
  static const _text = Color(0xFFF3ECE4);
  static const _muted = Color(0xFFA89E93);

  late final PageController _pageController;
  bool _grid = false;
  int _index = 0;

  @override
  void initState() {
    super.initState();
    _pageController = PageController(viewportFraction: 0.72);
  }

  @override
  void dispose() {
    _pageController.dispose();
    super.dispose();
  }

  String _progressLabel(Book book) {
    final pct = (book.readingProgressPercent * 100).round().clamp(0, 100);
    if (book.isComic) {
      return 'Стр. ${(book.lastPageIndex + 1).clamp(1, book.totalPages > 0 ? book.totalPages : 1)}'
          '/${book.totalPages} • $pct%';
    }
    return 'Гл. ${book.lastChapterIndex + 1}/${book.totalChapters} • $pct%';
  }

  @override
  Widget build(BuildContext context) {
    final accent = widget.accentColor;
    final books = widget.books;

    return Scaffold(
      backgroundColor: _bg,
      appBar: AppBar(
        backgroundColor: _bg,
        foregroundColor: _text,
        elevation: 0,
        title: Text(
          widget.title,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
        ),
        actions: [
          Padding(
            padding: const EdgeInsets.only(right: 8),
            child: TextButton.icon(
              onPressed: () => setState(() => _grid = !_grid),
              icon: Icon(
                _grid ? Icons.view_carousel_outlined : Icons.grid_view_rounded,
                size: 18,
                color: accent,
              ),
              label: Text(
                _grid ? 'Обложки' : 'Обзор',
                style: TextStyle(
                  color: accent,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ),
          ),
        ],
      ),
      body: books.isEmpty
          ? const Center(
              child: Text(
                'Коллекция пока пуста',
                style: TextStyle(color: _muted),
              ),
            )
          : Column(
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 6),
                  child: Row(
                    children: [
                      Expanded(
                        child: Text(
                          widget.subtitle,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(color: _muted, fontSize: 12),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Text(
                        _grid
                            ? '${books.length}'
                            : '${_index + 1} / ${books.length}',
                        style: TextStyle(
                          color: accent,
                          fontSize: 12,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ],
                  ),
                ),
                if (!_grid)
                  const Padding(
                    padding: EdgeInsets.only(bottom: 2),
                    child: Text(
                      'Листайте вбок • нажмите на обложку, чтобы открыть',
                      style: TextStyle(color: _muted, fontSize: 11),
                    ),
                  ),
                Expanded(
                  child: _grid ? _buildGrid(accent) : _buildCarousel(accent),
                ),
              ],
            ),
    );
  }

  // ---------------------------------------------------------------------------
  // Режим обложек (cover-flow)
  // ---------------------------------------------------------------------------

  Widget _buildCarousel(Color accent) {
    final books = widget.books;
    return PageView.builder(
      controller: _pageController,
      itemCount: books.length,
      onPageChanged: (i) => setState(() => _index = i),
      itemBuilder: (context, i) {
        final book = books[i];
        return AnimatedBuilder(
          animation: _pageController,
          builder: (context, _) {
            double delta = 0;
            if (_pageController.hasClients &&
                _pageController.position.haveDimensions) {
              delta = i - (_pageController.page ?? i.toDouble());
            }
            final d = delta.clamp(-1.0, 1.0);
            final ad = d.abs();
            final scale = 1 - 0.16 * ad;
            final matrix = Matrix4.identity()
              ..setEntry(3, 2, 0.0012)
              ..rotateY(d * 0.32);
            return Column(
              children: [
                Expanded(
                  child: Center(
                    child: Transform.scale(
                      scale: scale,
                      child: Transform(
                        alignment: Alignment.center,
                        transform: matrix,
                        child: GestureDetector(
                          behavior: HitTestBehavior.opaque,
                          onTap: () => widget.onOpenBook(book),
                          child: Padding(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 8,
                              vertical: 10,
                            ),
                            child: AspectRatio(
                              aspectRatio: 0.68,
                              child: _CoverArt(
                                book: book,
                                accent: accent,
                                radius: 18,
                                large: true,
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
                Opacity(
                  opacity: (1 - 0.6 * ad).clamp(0.0, 1.0),
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(10, 4, 10, 16),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          book.title,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          textAlign: TextAlign.center,
                          style: const TextStyle(
                            color: _text,
                            fontSize: 16,
                            fontWeight: FontWeight.w700,
                            height: 1.2,
                          ),
                        ),
                        const SizedBox(height: 3),
                        Text(
                          book.author.trim().isNotEmpty
                              ? book.author
                              : 'Автор не указан',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          textAlign: TextAlign.center,
                          style: TextStyle(
                            color: book.author.trim().isNotEmpty
                                ? accent
                                : _muted,
                            fontSize: 12,
                          ),
                        ),
                        const SizedBox(height: 8),
                        ClipRRect(
                          borderRadius: BorderRadius.circular(4),
                          child: LinearProgressIndicator(
                            value: book.readingProgressPercent,
                            minHeight: 4,
                            backgroundColor: Colors.white10,
                            color: accent,
                          ),
                        ),
                        const SizedBox(height: 5),
                        Text(
                          _progressLabel(book),
                          style: const TextStyle(color: _muted, fontSize: 11),
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            );
          },
        );
      },
    );
  }

  // ---------------------------------------------------------------------------
  // Режим плитки («Обзор»)
  // ---------------------------------------------------------------------------

  Widget _buildGrid(Color accent) {
    final books = widget.books;
    return GridView.builder(
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 24),
      gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
        crossAxisCount: 3,
        mainAxisSpacing: 14,
        crossAxisSpacing: 10,
        childAspectRatio: 0.53,
      ),
      itemCount: books.length,
      itemBuilder: (context, i) {
        final book = books[i];
        return GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: () => widget.onOpenBook(book),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Expanded(
                child: _CoverArt(
                  book: book,
                  accent: accent,
                  radius: 12,
                  large: false,
                ),
              ),
              const SizedBox(height: 5),
              Text(
                book.title,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                textAlign: TextAlign.center,
                style: const TextStyle(
                  color: _text,
                  fontSize: 11,
                  fontWeight: FontWeight.w600,
                  height: 1.15,
                ),
              ),
              const SizedBox(height: 2),
              Text(
                '${(book.readingProgressPercent * 100).round()}%',
                textAlign: TextAlign.center,
                style: const TextStyle(color: _muted, fontSize: 10),
              ),
            ],
          ),
        );
      },
    );
  }
}

/// Обложка книги/комикса для галереи: файл, base64 или стильная заглушка.
class _CoverArt extends StatelessWidget {
  final Book book;
  final Color accent;
  final double radius;
  final bool large;

  const _CoverArt({
    required this.book,
    required this.accent,
    required this.radius,
    required this.large,
  });

  static List<Color> _gradientFor(String title) {
    const palettes = <List<Color>>[
      [Color(0xFF4A2E1B), Color(0xFF23150C)],
      [Color(0xFF1F363D), Color(0xFF101D21)],
      [Color(0xFF3B2338), Color(0xFF1C101A)],
      [Color(0xFF283828), Color(0xFF131C13)],
    ];
    final idx = title.runes.fold<int>(0, (acc, r) => acc + r) % palettes.length;
    return palettes[idx];
  }

  Widget _placeholder(BoxConstraints constraints) {
    final grad = _gradientFor(book.title);
    final w = constraints.maxWidth;
    final titleSize = large ? (w * 0.085).clamp(13.0, 20.0) : (w * 0.11).clamp(9.0, 12.0);
    return Container(
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: grad,
        ),
        borderRadius: BorderRadius.circular(radius),
        border: Border.all(color: accent.withOpacity(0.35)),
      ),
      padding: EdgeInsets.all(large ? 14 : 7),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Icon(
                book.format.toUpperCase() == 'PDF'
                    ? Icons.picture_as_pdf
                    : book.isComic
                        ? Icons.photo_library_outlined
                        : Icons.auto_stories,
                size: large ? 18 : 12,
                color: accent,
              ),
              Text(
                book.format.toUpperCase(),
                style: TextStyle(
                  fontSize: large ? 10 : 8,
                  fontWeight: FontWeight.w800,
                  color: accent,
                ),
              ),
            ],
          ),
          Text(
            book.title,
            maxLines: large ? 5 : 3,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: titleSize,
              fontWeight: FontWeight.w700,
              height: 1.15,
              color: const Color(0xFFF3ECE4),
            ),
          ),
          Container(
            height: large ? 3 : 2,
            width: large ? 34 : 22,
            color: accent.withOpacity(0.75),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    Widget imageFallback(BoxConstraints c) => _placeholder(c);
    Widget frame(Widget child) => Container(
          decoration: BoxDecoration(
            color: const Color(0xFF1B1714),
            borderRadius: BorderRadius.circular(radius),
            boxShadow: [
              BoxShadow(
                color: Colors.black.withOpacity(0.55),
                blurRadius: large ? 24 : 10,
                offset: Offset(0, large ? 12 : 4),
              ),
            ],
          ),
          child: ClipRRect(
            borderRadius: BorderRadius.circular(radius),
            child: child,
          ),
        );

    final coverFile = book.coverPath.trim();
    if (coverFile.isNotEmpty && File(coverFile).existsSync()) {
      return frame(
        Image.file(
          File(coverFile),
          fit: BoxFit.cover,
          width: double.infinity,
          height: double.infinity,
          cacheWidth: large ? 720 : 260,
          gaplessPlayback: true,
          errorBuilder: (_, __, ___) => LayoutBuilder(
            builder: (_, c) => _placeholder(c),
          ),
        ),
      );
    }

    if (book.coverBase64 != null && book.coverBase64!.isNotEmpty) {
      try {
        final bytes = base64Decode(book.coverBase64!);
        return frame(
          Image.memory(
            bytes,
            fit: BoxFit.cover,
            width: double.infinity,
            height: double.infinity,
            gaplessPlayback: true,
            errorBuilder: (_, __, ___) => LayoutBuilder(
              builder: (_, c) => _placeholder(c),
            ),
          ),
        );
      } catch (_) {}
    }

    return frame(
      LayoutBuilder(builder: (_, c) => imageFallback(c)),
    );
  }
}
