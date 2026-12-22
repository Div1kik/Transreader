import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import '../db/book_database.dart';

class SyncResult {
  final bool ok;
  final String message;
  final int pushed;
  final int pulled;

  const SyncResult({
    required this.ok,
    required this.message,
    this.pushed = 0,
    this.pulled = 0,
  });
}

class SyncException implements Exception {
  final String message;
  const SyncException(this.message);

  @override
  String toString() => message;
}

/// Клиент синхронизации TransReader с собственным сервером.
class SyncService {
  static final SyncService instance = SyncService._();
  SyncService._();

  static const _kUrl = 'sync_server_url';
  static const _kUsername = 'sync_username';
  static const _kToken = 'sync_token';
  static const _kAuto = 'sync_auto';
  static const _kLastAt = 'sync_last_at';

  String serverUrl = '';
  String username = '';
  String token = '';
  bool autoSync = false;
  int lastSyncAt = 0;

  bool get isLoggedIn => token.isNotEmpty && serverUrl.trim().isNotEmpty;

  Future<void> load() async {
    final prefs = await SharedPreferences.getInstance();
    serverUrl = prefs.getString(_kUrl) ?? '';
    username = prefs.getString(_kUsername) ?? '';
    token = prefs.getString(_kToken) ?? '';
    autoSync = prefs.getBool(_kAuto) ?? false;
    lastSyncAt = prefs.getInt(_kLastAt) ?? 0;
  }

  Future<void> save() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_kUrl, serverUrl);
    await prefs.setString(_kUsername, username);
    await prefs.setString(_kToken, token);
    await prefs.setBool(_kAuto, autoSync);
    await prefs.setInt(_kLastAt, lastSyncAt);
  }

  static String normalizeUrl(String raw) {
    var url = raw.trim();
    if (url.isEmpty) return '';
    if (!url.startsWith('http://') && !url.startsWith('https://')) {
      url = 'http://$url';
    }
    while (url.endsWith('/')) {
      url = url.substring(0, url.length - 1);
    }
    return url;
  }

  Uri _uri(String path) => Uri.parse('${normalizeUrl(serverUrl)}$path');

  Future<({int status, Map<String, dynamic> body})> _request(
    String method,
    String path, {
    Map<String, dynamic>? body,
    bool auth = true,
    Duration timeout = const Duration(seconds: 60),
  }) async {
    final headers = <String, String>{
      'Content-Type': 'application/json',
      'Accept': 'application/json',
      if (auth && token.isNotEmpty) 'Authorization': 'Bearer $token',
    };
    try {
      http.Response resp;
      if (method == 'GET') {
        resp = await http.get(_uri(path), headers: headers).timeout(timeout);
      } else {
        resp = await http
            .post(
              _uri(path),
              headers: headers,
              body: jsonEncode(body ?? const {}),
            )
            .timeout(timeout);
      }
      Map<String, dynamic> decoded = {};
      if (resp.bodyBytes.isNotEmpty) {
        try {
          final raw = jsonDecode(utf8.decode(resp.bodyBytes));
          if (raw is Map) decoded = Map<String, dynamic>.from(raw);
        } catch (_) {}
      }
      return (status: resp.statusCode, body: decoded);
    } on SyncException {
      rethrow;
    } catch (e) {
      throw SyncException('Не удалось подключиться к серверу: $e');
    }
  }

  Future<({int status, Map<String, dynamic> body})> _uploadBytes(
    String pathWithQuery,
    List<int> bytes,
  ) async {
    final headers = <String, String>{
      'Content-Type': 'application/octet-stream',
      'Accept': 'application/json',
      if (token.isNotEmpty) 'Authorization': 'Bearer $token',
    };
    try {
      final resp = await http
          .post(_uri(pathWithQuery), headers: headers, body: bytes)
          .timeout(const Duration(seconds: 300));
      Map<String, dynamic> decoded = {};
      try {
        final raw = jsonDecode(utf8.decode(resp.bodyBytes));
        if (raw is Map) decoded = Map<String, dynamic>.from(raw);
      } catch (_) {}
      return (status: resp.statusCode, body: decoded);
    } on SyncException {
      rethrow;
    } catch (e) {
      throw SyncException('Ошибка сети при загрузке файла: $e');
    }
  }

  Future<Uint8List> _downloadBytes(String pathWithQuery) async {
    final headers = <String, String>{
      if (token.isNotEmpty) 'Authorization': 'Bearer $token',
    };
    http.Response resp;
    try {
      resp = await http
          .get(_uri(pathWithQuery), headers: headers)
          .timeout(const Duration(seconds: 300));
    } catch (e) {
      throw SyncException('Ошибка сети при скачивании файла: $e');
    }
    if (resp.statusCode == 401) {
      token = '';
      await save();
      throw const SyncException('Сессия истекла — войдите заново');
    }
    if (resp.statusCode != 200) {
      throw SyncException('Не удалось скачать файл (${resp.statusCode})');
    }
    return resp.bodyBytes;
  }

  String _errorMessage(Map<String, dynamic> body, int status) {
    final err = body['error']?.toString();
    if (err != null && err.isNotEmpty) return err;
    if (status == 401) return 'Требуется вход';
    return 'Ошибка сервера (код $status)';
  }

  Future<void> testConnection(String url) async {
    final prevUrl = serverUrl;
    serverUrl = normalizeUrl(url);
    try {
      final resp = await _request(
        'GET',
        '/api/health',
        auth: false,
        timeout: const Duration(seconds: 10),
      );
      if (resp.status != 200 || resp.body['ok'] != true) {
        throw const SyncException('Сервер не ответил как TransReader sync');
      }
    } finally {
      serverUrl = prevUrl;
    }
  }

  Future<void> _auth(String path, String url, String user, String password) async {
    serverUrl = normalizeUrl(url);
    if (serverUrl.isEmpty) {
      throw const SyncException('Укажите адрес сервера');
    }
    final resp = await _request(
      'POST',
      path,
      body: {'username': user.trim(), 'password': password},
      auth: false,
      timeout: const Duration(seconds: 20),
    );
    if (resp.status != 200 && resp.status != 201) {
      throw SyncException(_errorMessage(resp.body, resp.status));
    }
    final newToken = (resp.body['token'] ?? '').toString();
    if (newToken.isEmpty) {
      throw const SyncException('Сервер не вернул токен');
    }
    token = newToken;
    username = (resp.body['username'] ?? user.trim()).toString();
    await save();
  }

  Future<void> register({
    required String url,
    required String username,
    required String password,
  }) async {
    await _auth('/api/auth/register', url, username, password);
    // Первый вход: помечаем все локальные данные к отправке и начинаем
    // выкачивать данные с нуля.
    await BookDatabase.instance.resetSyncPullCursor();
    await BookDatabase.instance.markAllLocalDirty();
  }

  Future<void> login({
    required String url,
    required String username,
    required String password,
  }) async {
    await _auth('/api/auth/login', url, username, password);
    // Если локальная база ещё не синхронизировалась — загрузим всё локальное,
    // иначе просто продолжим с последнего курсора.
    final hasCursor =
        (await BookDatabase.instance.getSyncState('last_pull_at')) != null;
    if (!hasCursor) {
      await BookDatabase.instance.resetSyncPullCursor();
      await BookDatabase.instance.markAllLocalDirty();
    }
  }

  Future<void> logout() async {
    if (token.isNotEmpty && serverUrl.trim().isNotEmpty) {
      try {
        await _request(
          'POST',
          '/api/auth/logout',
          body: const {},
          timeout: const Duration(seconds: 10),
        );
      } catch (_) {}
    }
    token = '';
    username = '';
    await save();
  }

  Future<SyncResult> syncNow({
    void Function(String status)? onStatus,
  }) async {
    if (!isLoggedIn) {
      return const SyncResult(
        ok: false,
        message: 'Войдите в аккаунт синхронизации',
      );
    }
    int pushed = 0;
    int pulled = 0;
    int pushedFiles = 0;
    int pulledFiles = 0;

    try {
      await BookDatabase.instance.ensureFilesAndComicPagesQueued();
      // ---------------- Отправка локальных изменений ----------------
      int guard = 0;
      while (guard++ < 200) {
        onStatus?.call('Отправка изменений...');
        final dirty = await BookDatabase.instance.getDirtyEntries();
        if (dirty.isEmpty) break;
        final batch = <Map<String, dynamic>>[];
        for (final d in dirty) {
          final collection = d['collection']?.toString() ?? '';
          if (collection == 'book_content' && batch.isNotEmpty) break;
          batch.add(d);
          if (collection == 'book_content' || batch.length >= 25) break;
        }
        if (batch.isEmpty) break;

        final items = <Map<String, dynamic>>[];
        final skipped = <Map<String, dynamic>>[];
        for (final d in batch) {
          final collection = d['collection']?.toString() ?? '';
          final itemId = d['itemId']?.toString() ?? '';
          final updatedAt = (d['updatedAt'] as num?)?.toInt() ?? 0;
          final deleted = ((d['deleted'] as num?)?.toInt() ?? 0) == 1;
          Map<String, dynamic> payload = {};
          if (!deleted) {
            final built = await BookDatabase.instance
                .buildSyncPayload(collection, itemId);
            if (built == null) {
              // Локально элемент уже исчез — снимаем отметку.
              skipped.add(d);
              continue;
            }
            payload = built;
          }
          items.add({
            'collection': collection,
            'id': itemId,
            'updated_at': updatedAt,
            'deleted': deleted,
            'data': payload,
          });
        }
        for (final d in skipped) {
          await BookDatabase.instance.clearDirty(
            d['collection'].toString(),
            d['itemId'].toString(),
            (d['updatedAt'] as num?)?.toInt() ?? 0,
          );
        }
        if (items.isEmpty) continue;

        final resp = await _request(
          'POST',
          '/api/sync/push',
          body: {'items': items},
          timeout: const Duration(seconds: 180),
        );
        if (resp.status == 401) {
          token = '';
          await save();
          return const SyncResult(
            ok: false,
            message: 'Сессия истекла — войдите заново',
          );
        }
        if (resp.status != 200) {
          return SyncResult(
            ok: false,
            message: _errorMessage(resp.body, resp.status),
          );
        }
        final rejectedRaw = (resp.body['rejected'] as List?) ?? const [];
        final rejectedKeys = <String>{};
        for (final r in rejectedRaw) {
          if (r is Map) rejectedKeys.add('${r['collection']}|${r['id']}');
        }
        bool anyRejected = false;
        for (final d in batch) {
          final collection = d['collection'].toString();
          final itemId = d['itemId'].toString();
          final updatedAt = (d['updatedAt'] as num?)?.toInt() ?? 0;
          final key = '$collection|$itemId';
          await BookDatabase.instance.clearDirty(collection, itemId, updatedAt);
          if (rejectedKeys.contains(key)) {
            anyRejected = true;
          } else {
            await BookDatabase.instance.setSyncMetaUpdatedAt(key, updatedAt);
            pushed++;
          }
        }
        if (anyRejected) {
          // На сервере более свежие версии — перечитаем всё заново.
          await BookDatabase.instance.resetSyncPullCursor();
        }
      }

      // ---------------- Отправка файлов (картинки, оригиналы) ----------------
      pushedFiles = await _pushFiles(onStatus);

      // ---------------- Получение изменений сервера ----------------
      int pullGuard = 0;
      while (pullGuard++ < 50) {
        onStatus?.call('Получение изменений...');
        final since = int.tryParse(
              await BookDatabase.instance.getSyncState('last_pull_at') ?? '',
            ) ??
            0;
        final resp = await _request(
          'GET',
          '/api/sync/changes?since=$since',
          timeout: const Duration(seconds: 180),
        );
        if (resp.status == 401) {
          token = '';
          await save();
          return const SyncResult(
            ok: false,
            message: 'Сессия истекла — войдите заново',
          );
        }
        if (resp.status != 200) {
          return SyncResult(
            ok: false,
            message: _errorMessage(resp.body, resp.status),
          );
        }
        final items = (resp.body['items'] as List?) ?? const [];
        for (final raw in items) {
          if (raw is! Map) continue;
          final collection = raw['collection']?.toString() ?? '';
          final itemId = raw['id']?.toString() ?? '';
          if (collection.isEmpty || itemId.isEmpty) continue;
          final updatedAt = (raw['updated_at'] as num?)?.toInt() ?? 0;
          final deleted = raw['deleted'] == true;
          final data = raw['data'] is Map
              ? Map<String, dynamic>.from(raw['data'] as Map)
              : <String, dynamic>{};
          await BookDatabase.instance.applyRemoteSyncItem(
            collection: collection,
            itemId: itemId,
            updatedAt: updatedAt,
            deleted: deleted,
            data: data,
          );
          pulled++;
        }
        final cursor =
            (resp.body['server_time'] as num?)?.toInt() ?? since;
        await BookDatabase.instance.setSyncState('last_pull_at', '$cursor');
        if (items.isEmpty) break;
      }

      // ---------------- Получение файлов ----------------
      pulledFiles = await _pullFiles(onStatus);
      await BookDatabase.instance.refreshComicCoverPaths();

      lastSyncAt = DateTime.now().millisecondsSinceEpoch;
      await save();
      onStatus?.call('Готово');
      return SyncResult(
        ok: true,
        message: 'Синхронизировано: записей +$pushed / -$pulled, '
            'файлов +$pushedFiles / -$pulledFiles',
        pushed: pushed,
        pulled: pulled,
      );
    } on SyncException catch (e) {
      return SyncResult(ok: false, message: e.message);
    } catch (e) {
      return SyncResult(ok: false, message: 'Ошибка синхронизации: $e');
    }
  }

  Future<int> _pushFiles(void Function(String status)? onStatus) async {
    int pushed = 0;
    int guard = 0;
    while (guard++ < 5000) {
      final dirty = await BookDatabase.instance.getDirtySyncFiles();
      if (dirty.isEmpty) break;
      final d = dirty.first;
      final key = d['fileKey']?.toString() ?? '';
      final ts = (d['updatedAt'] as num?)?.toInt() ?? 0;
      final deleted = ((d['deleted'] as num?)?.toInt() ?? 0) == 1;
      if (key.isEmpty) {
        await BookDatabase.instance.clearSyncFileDirty(key, ts);
        continue;
      }
      if (deleted) {
        final resp = await _request(
          'POST',
          '/api/files/delete',
          body: {'key': key},
          timeout: const Duration(seconds: 30),
        );
        if (resp.status == 401) {
          token = '';
          await save();
          throw const SyncException('Сессия истекла — войдите заново');
        }
        await BookDatabase.instance.clearSyncFileDirty(key, ts);
        await BookDatabase.instance.deleteRemoteSyncFile(key);
        pushed++;
        continue;
      }
      onStatus?.call('Загрузка файлов: $key');
      final absPath = await BookDatabase.instance.absoluteDocsPath(key);
      final file = File(absPath);
      if (!await file.exists()) {
        // Локального файла уже нет — убираем и с сервера.
        final resp = await _request(
          'POST',
          '/api/files/delete',
          body: {'key': key},
          timeout: const Duration(seconds: 30),
        );
        if (resp.status == 401) {
          token = '';
          await save();
          throw const SyncException('Сессия истекла — войдите заново');
        }
        await BookDatabase.instance.clearSyncFileDirty(key, ts);
        await BookDatabase.instance.deleteRemoteSyncFile(key);
        continue;
      }
      final bytes = await file.readAsBytes();
      if (bytes.length > 60 * 1024 * 1024) {
        // Слишком большой файл — пропускаем, чтобы не блокировать синк.
        await BookDatabase.instance.clearSyncFileDirty(key, ts);
        continue;
      }
      final resp = await _uploadBytes(
        '/api/files/upload?key=${Uri.encodeQueryComponent(key)}',
        bytes,
      );
      if (resp.status == 401) {
        token = '';
        await save();
        throw const SyncException('Сессия истекла — войдите заново');
      }
      if (resp.status != 200) {
        throw SyncException(
          'Не удалось загрузить файл $key: ${_errorMessage(resp.body, resp.status)}',
        );
      }
      final serverTs = (resp.body['updated_at'] as num?)?.toInt() ?? ts;
      await BookDatabase.instance.clearSyncFileDirty(key, ts);
      await BookDatabase.instance.setRemoteSyncFile(key, serverTs);
      pushed++;
    }
    return pushed;
  }

  Future<int> _pullFiles(void Function(String status)? onStatus) async {
    final resp = await _request(
      'GET',
      '/api/files/list',
      timeout: const Duration(seconds: 60),
    );
    if (resp.status == 401) {
      token = '';
      await save();
      throw const SyncException('Сессия истекла — войдите заново');
    }
    if (resp.status != 200) {
      throw SyncException(_errorMessage(resp.body, resp.status));
    }
    final rawFiles = (resp.body['files'] as List?) ?? const [];
    final serverFiles = <String, int>{};
    for (final raw in rawFiles) {
      if (raw is! Map) continue;
      final key = raw['key']?.toString() ?? '';
      if (key.isEmpty) continue;
      serverFiles[key] = (raw['updated_at'] as num?)?.toInt() ?? 0;
    }

    final remote = await BookDatabase.instance.getRemoteSyncFiles();
    final dirty = await BookDatabase.instance.getDirtySyncFiles();
    final dirtyKeys =
        dirty.map((d) => d['fileKey']?.toString() ?? '').toSet();
    int pulled = 0;

    for (final entry in serverFiles.entries) {
      final key = entry.key;
      final ts = entry.value;
      if (dirtyKeys.contains(key)) continue;
      final absPath = await BookDatabase.instance.absoluteDocsPath(key);
      if (remote[key] == ts && File(absPath).existsSync()) continue;
      onStatus?.call('Скачивание файлов: $key');
      final bytes = await _downloadBytes(
        '/api/files/download?key=${Uri.encodeQueryComponent(key)}',
      );
      final file = File(absPath);
      await file.parent.create(recursive: true);
      await file.writeAsBytes(bytes, flush: false);
      await BookDatabase.instance.setRemoteSyncFile(key, ts);
      pulled++;
    }

    for (final entry in remote.entries) {
      final key = entry.key;
      if (serverFiles.containsKey(key) || dirtyKeys.contains(key)) continue;
      final absPath = await BookDatabase.instance.absoluteDocsPath(key);
      final file = File(absPath);
      try {
        if (await file.exists()) await file.delete();
      } catch (_) {}
      await BookDatabase.instance.deleteRemoteSyncFile(key);
    }
    return pulled;
  }

  // ---------------------------------------------------------------------------
  // Общая библиотека
  // ---------------------------------------------------------------------------

  Map<String, String> get authHeaders => {
        if (token.isNotEmpty) 'Authorization': 'Bearer $token',
      };

  String sharedFilePathUrl(int sharedId, String path) {
    return '${normalizeUrl(serverUrl)}/api/shared/file'
        '?book=$sharedId&path=${Uri.encodeQueryComponent(path)}';
  }

  Future<int> publishBook(
    String bookId, {
    void Function(String status)? onStatus,
  }) async {
    if (!isLoggedIn) {
      throw const SyncException('Войдите в аккаунт синхронизации');
    }
    final payload = await BookDatabase.instance.buildPublishPayload(bookId);
    if (payload == null) {
      throw const SyncException('Книга не найдена');
    }
    onStatus?.call('Создание публикации...');
    final publishResp = await _request(
      'POST',
      '/api/shared/publish',
      body: {
        'title': payload['title'],
        'author': payload['author'],
        'series': payload['series'],
        'series_index': payload['series_index'],
        'format': payload['format'],
        'data': payload['data'],
        'files': payload['files'],
      },
      timeout: const Duration(seconds: 120),
    );
    if (publishResp.status == 401) {
      token = '';
      await save();
      throw const SyncException('Сессия истекла — войдите заново');
    }
    if (publishResp.status != 201 && publishResp.status != 200) {
      throw SyncException(
        _errorMessage(publishResp.body, publishResp.status),
      );
    }
    final sharedId = (publishResp.body['id'] as num?)?.toInt() ?? 0;
    if (sharedId <= 0) {
      throw const SyncException('Сервер не вернул id публикации');
    }
    try {
      final files = ((payload['files'] as List?) ?? const [])
          .map((e) => e.toString())
          .toList();
      final coverBase64 = payload['coverBase64']?.toString() ?? '';
      if (files.contains('cover.jpg') && coverBase64.isNotEmpty) {
        onStatus?.call('Загрузка обложки...');
        final resp = await _uploadBytes(
          '/api/shared/file?book=$sharedId&path=${Uri.encodeQueryComponent('cover.jpg')}',
          base64Decode(coverBase64),
        );
        if (resp.status != 200) {
          throw SyncException(_errorMessage(resp.body, resp.status));
        }
      }
      for (final path in files) {
        if (path == 'cover.jpg') continue;
        onStatus?.call('Загрузка файла: $path');
        final abs = await BookDatabase.instance.absoluteDocsPath(path);
        final f = File(abs);
        if (!await f.exists()) {
          throw SyncException('Файл не найден на устройстве: $path');
        }
        final bytes = await f.readAsBytes();
        final resp = await _uploadBytes(
          '/api/shared/file?book=$sharedId&path=${Uri.encodeQueryComponent(path)}',
          bytes,
        );
        if (resp.status != 200) {
          throw SyncException(_errorMessage(resp.body, resp.status));
        }
      }
      onStatus?.call('Завершение публикации...');
      final fin = await _request(
        'POST',
        '/api/shared/finalize',
        body: {'id': sharedId},
        timeout: const Duration(seconds: 60),
      );
      if (fin.status != 200) {
        throw SyncException(_errorMessage(fin.body, fin.status));
      }
      return sharedId;
    } catch (_) {
      try {
        await _request(
          'POST',
          '/api/shared/remove',
          body: {'id': sharedId},
          timeout: const Duration(seconds: 20),
        );
      } catch (_) {}
      rethrow;
    }
  }

  Future<List<Map<String, dynamic>>> listShared({String query = ''}) async {
    if (!isLoggedIn) {
      throw const SyncException('Войдите в аккаунт синхронизации');
    }
    final q = query.trim();
    final path = q.isEmpty
        ? '/api/shared/list'
        : '/api/shared/list?q=${Uri.encodeQueryComponent(q)}';
    final resp = await _request(
      'GET',
      path,
      timeout: const Duration(seconds: 40),
    );
    if (resp.status != 200) {
      throw SyncException(_errorMessage(resp.body, resp.status));
    }
    final items = (resp.body['items'] as List?) ?? const [];
    return items
        .whereType<Map>()
        .map((e) => Map<String, dynamic>.from(e))
        .toList();
  }

  Future<void> removeShared(int id) async {
    final resp = await _request(
      'POST',
      '/api/shared/remove',
      body: {'id': id},
      timeout: const Duration(seconds: 40),
    );
    if (resp.status != 200) {
      throw SyncException(_errorMessage(resp.body, resp.status));
    }
  }

  Future<String> importSharedBook(
    int id, {
    void Function(String status)? onStatus,
  }) async {
    if (!isLoggedIn) {
      throw const SyncException('Войдите в аккаунт синхронизации');
    }
    onStatus?.call('Получение книги...');
    final resp = await _request(
      'GET',
      '/api/shared/get?id=$id',
      timeout: const Duration(seconds: 60),
    );
    if (resp.status != 200) {
      throw SyncException(_errorMessage(resp.body, resp.status));
    }
    final book = Map<String, dynamic>.from((resp.body['book'] as Map?) ?? {});
    final data = Map<String, dynamic>.from((book['data'] as Map?) ?? {});
    final filesRaw = (book['files'] as List?) ?? const [];
    final filesByPath = <String, Uint8List>{};
    Uint8List? coverBytes;
    for (final raw in filesRaw) {
      if (raw is! Map) continue;
      final path = raw['path']?.toString() ?? '';
      if (path.isEmpty) continue;
      onStatus?.call('Скачивание: $path');
      final bytes = await _downloadBytes(
        '/api/shared/file?book=$id&path=${Uri.encodeQueryComponent(path)}',
      );
      if (path == 'cover.jpg') coverBytes = bytes;
      filesByPath[path] = bytes;
    }
    onStatus?.call('Сохранение в библиотеку...');
    return BookDatabase.instance.importPublishedBook(
      data: data,
      coverBytes: coverBytes,
      filesByPath: filesByPath,
    );
  }
}
