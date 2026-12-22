import 'dart:async';

import 'package:flutter/material.dart';

import '../services/sync_service.dart';

/// Вкладка «Общая»: каталог книг, опубликованных пользователями вручную.
class SharedLibraryTab extends StatefulWidget {
  final VoidCallback? onImported;

  const SharedLibraryTab({super.key, this.onImported});

  @override
  State<SharedLibraryTab> createState() => _SharedLibraryTabState();
}

class _SharedLibraryTabState extends State<SharedLibraryTab> {
  static const _accent = Color(0xFFD98A3C);
  static const _muted = Color(0xFFA89E93);
  static const _surface = Color(0xFF241F1B);

  final TextEditingController _searchCtrl = TextEditingController();
  Timer? _debounce;

  bool _loading = true;
  bool _loggedIn = false;
  String? _error;
  List<Map<String, dynamic>> _items = [];
  int? _removingId;

  @override
  void initState() {
    super.initState();
    _init();
  }

  @override
  void dispose() {
    _debounce?.cancel();
    _searchCtrl.dispose();
    super.dispose();
  }

  Future<void> _init() async {
    await SyncService.instance.load();
    if (!mounted) return;
    setState(() => _loggedIn = SyncService.instance.isLoggedIn);
    if (_loggedIn) {
      await _load();
    } else {
      setState(() => _loading = false);
    }
  }

  Future<void> _load() async {
    if (!mounted) return;
    if (!SyncService.instance.isLoggedIn) {
      if (mounted) {
        setState(() {
          _loggedIn = false;
          _loading = false;
        });
      }
      return;
    }
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final items = await SyncService.instance.listShared(
        query: _searchCtrl.text,
      );
      if (!mounted) return;
      setState(() {
        _items = items;
        _loading = false;
      });
    } on SyncException catch (e) {
      if (!mounted) return;
      setState(() {
        _error = e.message;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = 'Ошибка загрузки каталога: $e';
        _loading = false;
      });
    }
  }

  void _onSearchChanged(String _) {
    _debounce?.cancel();
    _debounce = Timer(const Duration(milliseconds: 350), _load);
  }

  String _formatSize(int bytes) {
    if (bytes <= 0) return '—';
    if (bytes < 1024) return '$bytes Б';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(0)} КБ';
    return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} МБ';
  }

  Future<void> _confirmImport(Map<String, dynamic> item) async {
    final id = (item['id'] as num?)?.toInt() ?? 0;
    if (id <= 0) return;
    final title = (item['title'] ?? 'Книга').toString();
    final fmt = (item['format'] ?? '').toString();
    final size = _formatSize((item['size_bytes'] as num?)?.toInt() ?? 0);
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Взять книгу из общей библиотеки?'),
        content: Text(
          '«$title» ($fmt, $size) будет скачана на устройство: оригинал и '
          'перевод/заметки, если они есть. Книга появится в вашей библиотеке.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('Отмена'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('Добавить'),
          ),
        ],
      ),
    );
    if (confirmed == true) {
      await _importBook(item);
    }
  }

  Future<void> _importBook(Map<String, dynamic> item) async {
    final id = (item['id'] as num?)?.toInt() ?? 0;
    if (id <= 0 || !mounted) return;
    String status = 'Подготовка...';
    await showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) {
        return StatefulBuilder(
          builder: (ctx, setDialogState) {
            _dialogStatusSetter = (s) {
              if (mounted) setDialogState(() => status = s);
            };
            return AlertDialog(
              title: Text(
                item['title']?.toString() ?? 'Книга',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
              content: Row(
                children: [
                  const SizedBox(
                    width: 20,
                    height: 20,
                    child: CircularProgressIndicator(
                      strokeWidth: 2,
                      color: _accent,
                    ),
                  ),
                  const SizedBox(width: 14),
                  Expanded(
                    child: Text(
                      status,
                      maxLines: 3,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontSize: 13),
                    ),
                  ),
                ],
              ),
            );
          },
        );
      },
    );
    _dialogStatusSetter = null;
    try {
      await SyncService.instance.importSharedBook(
        id,
        onStatus: (s) => _dialogStatusSetter?.call(s),
      );
      if (mounted) Navigator.of(context, rootNavigator: true).pop();
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            '«${item['title'] ?? 'Книга'}» добавлена в библиотеку',
          ),
        ),
      );
      widget.onImported?.call();
      await _load();
    } on SyncException catch (e) {
      if (mounted) Navigator.of(context, rootNavigator: true).pop();
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Не удалось скачать: ${e.message}')),
      );
    } catch (e) {
      if (mounted) Navigator.of(context, rootNavigator: true).pop();
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Ошибка импорта: $e')),
      );
    }
  }

  void Function(String)? _dialogStatusSetter;

  Future<void> _removeShared(Map<String, dynamic> item) async {
    final id = (item['id'] as num?)?.toInt() ?? 0;
    if (id <= 0) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Убрать из общей библиотеки?'),
        content: Text(
          '«${item['title'] ?? ''}» перестанет быть доступна другим пользователям. '
          'Локальная книга в вашей библиотеке останется.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('Отмена'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('Убрать'),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    setState(() => _removingId = id);
    try {
      await SyncService.instance.removeShared(id);
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Публикация удалена')),
      );
      await _load();
    } on SyncException catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(e.message)),
      );
    } finally {
      if (mounted) setState(() => _removingId = null);
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_loading && !_loggedIn) {
      return const Center(child: CircularProgressIndicator(color: _accent));
    }
    if (!_loggedIn) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(Icons.public, size: 64, color: _accent),
              const SizedBox(height: 14),
              const Text(
                'Общая библиотека',
                style: TextStyle(
                  fontSize: 18,
                  fontWeight: FontWeight.w600,
                  color: Color(0xFFF3ECE4),
                ),
              ),
              const SizedBox(height: 8),
              const Text(
                'Чтобы смотреть и брать книги из общей библиотеки, войдите в аккаунт синхронизации: Настройки → «Синхронизация с сервером».',
                textAlign: TextAlign.center,
                style: TextStyle(color: _muted),
              ),
              const SizedBox(height: 14),
              OutlinedButton.icon(
                onPressed: () {
                  setState(() => _loading = true);
                  _init();
                },
                icon: const Icon(Icons.refresh, size: 18),
                label: const Text('Проверить вход'),
              ),
            ],
          ),
        ),
      );
    }

    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 10, 6, 6),
          child: Row(
            children: [
              Expanded(
                child: TextField(
                  controller: _searchCtrl,
                  onChanged: _onSearchChanged,
                  decoration: InputDecoration(
                    hintText: 'Поиск по названию, автору, циклу...',
                    prefixIcon: const Icon(Icons.search),
                    suffixIcon: _searchCtrl.text.isNotEmpty
                        ? IconButton(
                            icon: const Icon(Icons.clear),
                            onPressed: () {
                              _searchCtrl.clear();
                              _load();
                            },
                          )
                        : null,
                    isDense: true,
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(12),
                    ),
                  ),
                ),
              ),
              IconButton(
                tooltip: 'Обновить',
                icon: const Icon(Icons.refresh, color: _accent),
                onPressed: _load,
              ),
            ],
          ),
        ),
        if (_loading) LinearProgressIndicator(color: _accent, minHeight: 2),
        if (_error != null)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 10, 16, 4),
            child: Row(
              children: [
                const Icon(Icons.error_outline,
                    color: Colors.redAccent, size: 18),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    _error!,
                    style: const TextStyle(color: Colors.redAccent, fontSize: 12.5),
                  ),
                ),
                TextButton(
                  onPressed: _load,
                  child: const Text('Повторить'),
                ),
              ],
            ),
          ),
        Expanded(
          child: RefreshIndicator(
            color: _accent,
            onRefresh: _load,
            child: _items.isEmpty && !_loading
                ? ListView(
                    children: const [
                      SizedBox(height: 80),
                      Center(
                        child: Padding(
                          padding: EdgeInsets.symmetric(horizontal: 24),
                          child: Text(
                            'В общей библиотеке пока пусто.\nОпубликуйте книгу: меню ⋮ на карточке книги → «В общую библиотеку».',
                            textAlign: TextAlign.center,
                            style: TextStyle(color: _muted),
                          ),
                        ),
                      ),
                    ],
                  )
                : ListView.builder(
                    padding: const EdgeInsets.fromLTRB(12, 4, 12, 92),
                    itemCount: _items.length,
                    itemBuilder: (context, index) =>
                        _buildItemCard(_items[index]),
                  ),
          ),
        ),
      ],
    );
  }

  Widget _buildItemCard(Map<String, dynamic> item) {
    final id = (item['id'] as num?)?.toInt() ?? 0;
    final title = (item['title'] ?? 'Без названия').toString();
    final author = (item['author'] ?? '').toString();
    final series = (item['series'] ?? '').toString();
    final seriesIndex = (item['series_index'] as num?)?.toInt() ?? 0;
    final format = (item['format'] ?? '').toString();
    final owner = (item['owner'] ?? '').toString();
    final mine = item['mine'] == true;
    final downloads = (item['downloads'] as num?)?.toInt() ?? 0;
    final size = _formatSize((item['size_bytes'] as num?)?.toInt() ?? 0);
    final hasCover = item['has_cover'] == true;
    final svc = SyncService.instance;
    final removing = _removingId == id;

    Widget cover;
    if (hasCover) {
      cover = Image.network(
        svc.sharedFilePathUrl(id, 'cover.jpg'),
        headers: svc.authHeaders,
        width: 54,
        height: 78,
        fit: BoxFit.cover,
        errorBuilder: (_, __, ___) => _coverPlaceholder(format),
      );
    } else {
      cover = _coverPlaceholder(format);
    }

    return Card(
      margin: const EdgeInsets.only(bottom: 10),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            ClipRRect(
              borderRadius: BorderRadius.circular(8),
              child: SizedBox(width: 54, height: 78, child: cover),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    title,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontWeight: FontWeight.w700,
                      fontSize: 14.5,
                      color: Color(0xFFF3ECE4),
                    ),
                  ),
                  if (author.isNotEmpty) ...[
                    const SizedBox(height: 2),
                    Text(
                      author,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontSize: 12, color: _accent),
                    ),
                  ],
                  if (series.isNotEmpty) ...[
                    const SizedBox(height: 2),
                    Text(
                      '${series}${seriesIndex > 0 ? ' • #$seriesIndex' : ''}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 11.5,
                        color: _accent.withOpacity(0.85),
                      ),
                    ),
                  ],
                  const SizedBox(height: 6),
                  Text(
                    '$format • $size • ${mine ? 'моя публикация' : 'от $owner'} • ↓ $downloads',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontSize: 11, color: _muted),
                  ),
                ],
              ),
            ),
            const SizedBox(width: 6),
            if (mine)
              removing
                  ? const Padding(
                      padding: EdgeInsets.all(10),
                      child: SizedBox(
                        width: 18,
                        height: 18,
                        child: CircularProgressIndicator(
                          strokeWidth: 2,
                          color: _accent,
                        ),
                      ),
                    )
                  : IconButton(
                      tooltip: 'Убрать из общей библиотеки',
                      icon: const Icon(
                        Icons.delete_outline,
                        color: Colors.redAccent,
                        size: 20,
                      ),
                      onPressed: () => _removeShared(item),
                    )
            else
              FilledButton.tonalIcon(
                onPressed: () => _confirmImport(item),
                icon: const Icon(Icons.download, size: 16),
                label: const Text('Взять'),
                style: FilledButton.styleFrom(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 6,
                  ),
                  visualDensity: VisualDensity.compact,
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _coverPlaceholder(String format) {
    return Container(
      color: _surface,
      alignment: Alignment.center,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            format == 'CBZ' || format == 'CBR'
                ? Icons.photo_library_outlined
                : Icons.auto_stories,
            color: _accent,
            size: 20,
          ),
          const SizedBox(height: 2),
          Text(
            format,
            style: const TextStyle(
              fontSize: 9,
              fontWeight: FontWeight.w700,
              color: _accent,
            ),
          ),
        ],
      ),
    );
  }
}
