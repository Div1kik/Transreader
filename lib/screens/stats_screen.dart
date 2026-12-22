import 'package:flutter/material.dart';
import '../db/book_database.dart';
import '../models/book_models.dart';

class StatsScreen extends StatefulWidget {
  const StatsScreen({super.key});

  @override
  State<StatsScreen> createState() => _StatsScreenState();
}

class _StatsScreenState extends State<StatsScreen> {
  static const _bg = Color(0xFF191613);
  static const _card = Color(0xFF241F1B);
  static const _accent = Color(0xFFD98A3C);
  static const _text = Color(0xFFF3ECE4);
  static const _muted = Color(0xFFA89E93);

  static const _weekdayShort = ['Пн', 'Вт', 'Ср', 'Чт', 'Пт', 'Сб', 'Вс'];
  static const _monthShort = [
    'янв',
    'фев',
    'мар',
    'апр',
    'мая',
    'июн',
    'июл',
    'авг',
    'сен',
    'окт',
    'ноя',
    'дек',
  ];

  bool _loading = true;
  List<Book> _books = [];
  Map<String, DailyReadingStat> _daily = {};
  List<BookReadingStat> _bookStats = [];
  int _selectedDayOffset = 0; // 0 = сегодня, 1 = вчера ...

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final books = await BookDatabase.instance.getBooks();
    final daily = await BookDatabase.instance.getReadingDailyMap();
    final bookStats = await BookDatabase.instance.getBookReadingStats();
    if (!mounted) return;
    setState(() {
      _books = books;
      _daily = daily;
      _bookStats = bookStats;
      _loading = false;
    });
  }

  String _formatDuration(int totalSeconds) {
    if (totalSeconds <= 0) return '0 мин';
    if (totalSeconds < 60) return '$totalSeconds сек';
    final totalMinutes = totalSeconds ~/ 60;
    final hours = totalMinutes ~/ 60;
    final minutes = totalMinutes % 60;
    if (hours > 0) {
      return minutes > 0 ? '$hours ч $minutes мин' : '$hours ч';
    }
    return '$totalMinutes мин';
  }

  int _secondsForOffset(int offset) {
    final day = DateTime.now().subtract(Duration(days: offset));
    final key = BookDatabase.dateKeyFor(day);
    return _daily[key]?.seconds ?? 0;
  }

  int _computeCurrentStreak() {
    bool active(DateTime d) =>
        (_daily[BookDatabase.dateKeyFor(d)]?.seconds ?? 0) > 0;
    final now = DateTime.now();
    var cursor = DateTime(now.year, now.month, now.day);
    if (!active(cursor)) {
      cursor = cursor.subtract(const Duration(days: 1));
      if (!active(cursor)) return 0;
    }
    int streak = 0;
    while (active(cursor)) {
      streak++;
      cursor = cursor.subtract(const Duration(days: 1));
    }
    return streak;
  }

  int _computeBestStreak() {
    final dates = _daily.values
        .where((s) => s.seconds > 0)
        .map((s) {
          final parts = s.dateKey.split('-');
          if (parts.length != 3) return null;
          return DateTime(
            int.tryParse(parts[0]) ?? 0,
            int.tryParse(parts[1]) ?? 1,
            int.tryParse(parts[2]) ?? 1,
          );
        })
        .whereType<DateTime>()
        .toList()
      ..sort();
    int best = 0;
    int current = 0;
    DateTime? prev;
    for (final d in dates) {
      if (prev != null) {
        final diff = DateTime(d.year, d.month, d.day)
            .difference(DateTime(prev.year, prev.month, prev.day))
            .inDays;
        current = diff == 1 ? current + 1 : 1;
      } else {
        current = 1;
      }
      if (current > best) best = current;
      prev = d;
    }
    return best;
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: _bg,
      appBar: AppBar(
        backgroundColor: const Color(0xFF211C18),
        foregroundColor: _text,
        elevation: 0,
        title: const Text(
          'Статистика чтения',
          style: TextStyle(fontWeight: FontWeight.w700, fontSize: 18),
        ),
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator(color: _accent))
          : RefreshIndicator(
              color: _accent,
              onRefresh: _load,
              child: ListView(
                padding: const EdgeInsets.fromLTRB(14, 14, 14, 32),
                children: [
                  _buildSummaryGrid(),
                  const SizedBox(height: 16),
                  _buildWeekChartCard(),
                  const SizedBox(height: 16),
                  _buildBooksCard(),
                ],
              ),
            ),
    );
  }

  Widget _buildSummaryGrid() {
    final totalSeconds =
        _daily.values.fold<int>(0, (acc, s) => acc + s.seconds);
    final totalPages = _daily.values.fold<int>(0, (acc, s) => acc + s.pages);
    final streak = _computeCurrentStreak();
    final bestStreak = _computeBestStreak();
    final tiles = [
      (
        icon: Icons.schedule,
        label: 'Всего за чтением',
        value: _formatDuration(totalSeconds),
      ),
      (
        icon: Icons.auto_stories_outlined,
        label: 'Страниц прочитано',
        value: '$totalPages',
      ),
      (
        icon: Icons.local_fire_department_outlined,
        label: 'Серия дней',
        value: '$streak',
      ),
      (
        icon: Icons.emoji_events_outlined,
        label: 'Рекорд серии',
        value: '$bestStreak',
      ),
    ];
    return GridView.count(
      crossAxisCount: 2,
      shrinkWrap: true,
      physics: const NeverScrollableScrollPhysics(),
      mainAxisSpacing: 10,
      crossAxisSpacing: 10,
      childAspectRatio: 1.9,
      children: tiles.map((t) {
        return Container(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
          decoration: BoxDecoration(
            color: _card,
            borderRadius: BorderRadius.circular(16),
            border: Border.all(color: _accent.withOpacity(0.18)),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Row(
                children: [
                  Icon(t.icon, size: 16, color: _accent),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      t.label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontSize: 11.5, color: _muted),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 4),
              Text(
                t.value,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  fontSize: 20,
                  fontWeight: FontWeight.w800,
                  color: _text,
                ),
              ),
            ],
          ),
        );
      }).toList(),
    );
  }

  Widget _buildWeekChartCard() {
    final values = List<int>.generate(7, (i) => _secondsForOffset(6 - i));
    final maxValue = values.fold<int>(0, (a, b) => a > b ? a : b);
    final selectedOffset = _selectedDayOffset;
    final selectedDate = DateTime.now().subtract(Duration(days: selectedOffset));
    final selectedSeconds = _secondsForOffset(selectedOffset);
    final selectedDay = selectedDate.day;
    final selectedMonth = _monthShort[selectedDate.month - 1];
    const chartHeight = 120.0;

    return Container(
      padding: const EdgeInsets.fromLTRB(16, 14, 16, 14),
      decoration: BoxDecoration(
        color: _card,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: _accent.withOpacity(0.18)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Expanded(
                child: Text(
                  'За последние 7 дней',
                  style: TextStyle(
                    fontSize: 15,
                    fontWeight: FontWeight.w700,
                    color: _text,
                  ),
                ),
              ),
              Text(
                selectedOffset == 0
                    ? 'Сегодня'
                    : '$selectedDay $selectedMonth',
                style: const TextStyle(fontSize: 12, color: _muted),
              ),
            ],
          ),
          const SizedBox(height: 2),
          Text(
            _formatDuration(selectedSeconds),
            style: const TextStyle(
              fontSize: 22,
              fontWeight: FontWeight.w800,
              color: _accent,
            ),
          ),
          const SizedBox(height: 12),
          SizedBox(
            height: chartHeight + 22,
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.end,
              children: List.generate(7, (i) {
                final offset = 6 - i;
                final date = DateTime.now().subtract(Duration(days: offset));
                final seconds = values[i];
                final ratio = maxValue <= 0 ? 0.0 : seconds / maxValue;
                final barHeight = maxValue <= 0
                    ? 0.0
                    : (ratio * (chartHeight - 8)).clamp(0.0, chartHeight);
                final isSelected = offset == selectedOffset;
                final isToday = offset == 0;
                return Expanded(
                  child: InkWell(
                    borderRadius: BorderRadius.circular(8),
                    onTap: () => setState(() => _selectedDayOffset = offset),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 5),
                      child: Column(
                        mainAxisAlignment: MainAxisAlignment.end,
                        children: [
                          Container(
                            height: barHeight < (seconds > 0 ? 4 : 0)
                                ? (seconds > 0 ? 4 : 0)
                                : barHeight,
                            decoration: BoxDecoration(
                              color: _accent.withOpacity(
                                isSelected
                                    ? 1.0
                                    : (seconds > 0 ? 0.55 : 0.0),
                              ),
                              borderRadius: const BorderRadius.vertical(
                                top: Radius.circular(4),
                              ),
                              border: isSelected
                                  ? Border.all(
                                      color: _text.withOpacity(0.35),
                                      width: 1,
                                    )
                                  : null,
                            ),
                          ),
                          const SizedBox(height: 6),
                          Container(
                            height: 1.5,
                            color: seconds > 0
                                ? Colors.transparent
                                : _muted.withOpacity(0.18),
                          ),
                          const SizedBox(height: 3),
                          Text(
                            _weekdayShort[date.weekday - 1],
                            style: TextStyle(
                              fontSize: 11,
                              fontWeight:
                                  isToday ? FontWeight.w700 : FontWeight.w500,
                              color: isSelected ? _text : _muted,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                );
              }),
            ),
          ),
          if (maxValue == 0)
            const Padding(
              padding: EdgeInsets.only(top: 8),
              child: Text(
                'Пока нет данных за эту неделю — откройте книгу и почитайте немного.',
                style: TextStyle(fontSize: 12, color: _muted),
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildBooksCard() {
    final booksById = {for (final b in _books) b.id: b};
    final bookStats = _bookStats.where((s) => s.seconds > 0).toList();
    if (bookStats.isEmpty) {
      return Container(
        padding: const EdgeInsets.all(16),
        decoration: BoxDecoration(
          color: _card,
          borderRadius: BorderRadius.circular(16),
          border: Border.all(color: _accent.withOpacity(0.18)),
        ),
        child: const Text(
          'Здесь появится время по книгам, как только вы начнёте читать.',
          style: TextStyle(fontSize: 13, color: _muted),
        ),
      );
    }
    final maxSeconds = bookStats.first.seconds;
    final visible = bookStats.take(10).toList();
    return Container(
      padding: const EdgeInsets.fromLTRB(16, 14, 16, 8),
      decoration: BoxDecoration(
        color: _card,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: _accent.withOpacity(0.18)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text(
            'Время по книгам',
            style: TextStyle(
              fontSize: 15,
              fontWeight: FontWeight.w700,
              color: _text,
            ),
          ),
          const SizedBox(height: 10),
          ...visible.map((stat) {
            final book = booksById[stat.bookId];
            final title = book?.title ?? 'Удалённая книга';
            final share = maxSeconds <= 0 ? 0.0 : stat.seconds / maxSeconds;
            return Padding(
              padding: const EdgeInsets.only(bottom: 12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w600,
                            color: _text,
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Text(
                        _formatDuration(stat.seconds),
                        style: const TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                          color: _muted,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 5),
                  ClipRRect(
                    borderRadius: BorderRadius.circular(4),
                    child: LinearProgressIndicator(
                      value: share.clamp(0.0, 1.0),
                      minHeight: 6,
                      backgroundColor: Colors.white.withOpacity(0.06),
                      color: _accent,
                    ),
                  ),
                  if (book != null) ...[
                    const SizedBox(height: 3),
                    Text(
                      'Стр. ${stat.pages} • прочитано ${(book.readingProgressPercent * 100).round()}%',
                      style: const TextStyle(fontSize: 11, color: _muted),
                    ),
                  ],
                ],
              ),
            );
          }),
        ],
      ),
    );
  }
}
