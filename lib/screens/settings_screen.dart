import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:url_launcher/url_launcher.dart';
import '../db/book_database.dart';
import '../services/neural_translator_service.dart';
import '../services/offline_translator_service.dart';
import '../services/settings_service.dart';
import '../services/sync_service.dart';

class _ProviderWizardStep {
  final String fixedId;
  final String title;
  final String url;
  final String keyPrefixHint;

  const _ProviderWizardStep({
    required this.fixedId,
    required this.title,
    required this.url,
    required this.keyPrefixHint,
  });
}

class SettingsScreen extends StatefulWidget {
  final TranslatorSettings initialSettings;

  const SettingsScreen({
    super.key,
    required this.initialSettings,
  });

  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends State<SettingsScreen>
    with WidgetsBindingObserver {
  final SettingsService _settingsService = SettingsService();
  late TranslationEngineMode _engineMode;
  late TranslationStyleMode _styleMode;
  late TranslationDepth _translationDepth;
  late bool _fallbackToOfflineOnError;
  late TextEditingController _langController;

  late TextEditingController _groqKeyCtrl;
  late TextEditingController _groqModelsCtrl;
  bool _groqEnabled = true;
  bool _obscureGroq = true;

  late TextEditingController _geminiKeyCtrl;
  late TextEditingController _geminiModelsCtrl;
  bool _geminiEnabled = true;
  bool _obscureGemini = true;

  late TextEditingController _openRouterKeyCtrl;
  late TextEditingController _openRouterModelsCtrl;
  bool _openRouterEnabled = true;
  bool _obscureOpenRouter = true;

  late List<ApiProviderProfile> _extraProviders;

  bool _downloadingOfflineModel = false;
  String? _offlineStatusStep;
  bool _offlineModelReady = false;
  bool _backupBusy = false;

  // Офлайн-нейроперевод (OPUS-MT / ONNX)
  final Map<String, bool> _neuralInstalled = {};
  final Map<String, String> _neuralProgress = {};
  final Map<String, double> _neuralFraction = {};
  final Set<String> _neuralDownloading = {};

  // Синхронизация
  late TextEditingController _syncUrlCtrl;
  late TextEditingController _syncUserCtrl;
  late TextEditingController _syncPassCtrl;
  bool _syncLoggedIn = false;
  bool _syncAuto = false;
  bool _syncBusy = false;
  bool _syncObscurePass = true;
  String _syncUsername = '';
  String? _syncStatusText;
  int _syncLastAt = 0;

  bool _waitingForClipboardKey = false;
  bool _wizardActive = false;
  int _wizardStepIndex = 0;

  static const String _groqEndpoint =
      'https://api.groq.com/openai/v1/chat/completions';
  static const String _geminiEndpoint =
      'https://generativelanguage.googleapis.com/v1beta/openai/chat/completions';
  static const String _openRouterEndpoint =
      'https://openrouter.ai/api/v1/chat/completions';

  static const List<String> _defaultGroqModels = [
    'llama-3.3-70b-versatile',
    'openai/gpt-oss-120b',
    'llama-3.1-8b-instant',
    'openai/gpt-oss-20b',
    'meta-llama/llama-4-scout-17b-16e-instruct',
    'meta-llama/llama-4-maverick-17b-128e-instruct',
    'qwen/qwen3-32b',
    'moonshotai/kimi-k2-instruct',
  ];

  static const List<String> _defaultGeminiModels =
      SettingsService.defaultGeminiModels;

  static const List<String> _defaultOpenRouterModels = [
    'meta-llama/llama-3.3-70b-instruct:free',
    'deepseek/deepseek-chat-v3-0324:free',
    'qwen/qwen3-235b-a22b:free',
    'google/gemma-3-27b-it:free',
    'mistralai/mistral-small-3.1-24b-instruct:free',
    'meta-llama/llama-4-scout:free',
  ];

  static const List<_ProviderWizardStep> _wizardSteps = [
    _ProviderWizardStep(
      fixedId: 'groq_fixed',
      title: 'Groq Free (самый быстрый)',
      url: 'https://console.groq.com/keys',
      keyPrefixHint: 'gsk_...',
    ),
    _ProviderWizardStep(
      fixedId: 'gemini_fixed',
      title: 'Google Gemini Free (через ваш Google)',
      url: 'https://aistudio.google.com/app/apikey',
      keyPrefixHint: 'AIza...',
    ),
    _ProviderWizardStep(
      fixedId: 'openrouter_fixed',
      title: 'OpenRouter Free (резервный пул)',
      url: 'https://openrouter.ai/settings/keys',
      keyPrefixHint: 'sk-or-...',
    ),
  ];

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _engineMode = widget.initialSettings.engineMode;
    _styleMode = widget.initialSettings.styleMode;
    _translationDepth = widget.initialSettings.translationDepth;
    _fallbackToOfflineOnError =
        widget.initialSettings.fallbackToOfflineOnError;
    _langController =
        TextEditingController(text: widget.initialSettings.targetLanguage);

    final existing = widget.initialSettings.effectiveProviders;

    final groqP = existing
        .where((p) => p.endpointUrl.contains('groq.com'))
        .firstOrNull;
    _groqKeyCtrl = TextEditingController(text: groqP?.apiKey ?? '');
    _groqModelsCtrl = TextEditingController(
      text: (groqP != null && groqP.models.isNotEmpty
              ? groqP.models
              : _defaultGroqModels)
          .join(', '),
    );
    _groqEnabled = groqP?.enabled ?? true;

    final geminiP = existing
        .where((p) => p.endpointUrl.contains('generativelanguage.googleapis.com'))
        .firstOrNull;
    _geminiKeyCtrl = TextEditingController(text: geminiP?.apiKey ?? '');
    _geminiModelsCtrl = TextEditingController(
      text: (geminiP != null && geminiP.models.isNotEmpty
              ? geminiP.models
              : _defaultGeminiModels)
          .join(', '),
    );
    _geminiEnabled = geminiP?.enabled ?? true;

    final orP = existing
        .where((p) => p.endpointUrl.contains('openrouter.ai'))
        .firstOrNull;
    _openRouterKeyCtrl = TextEditingController(text: orP?.apiKey ?? '');
    _openRouterModelsCtrl = TextEditingController(
      text: (orP != null && orP.models.isNotEmpty
              ? orP.models
              : _defaultOpenRouterModels)
          .join(', '),
    );
    _openRouterEnabled = orP?.enabled ?? true;

    _extraProviders = existing
        .where((p) =>
            !p.endpointUrl.contains('groq.com') &&
            !p.endpointUrl.contains('generativelanguage.googleapis.com') &&
            !p.endpointUrl.contains('openrouter.ai'))
        .toList();

    _checkOfflineModel();
    _refreshNeuralStatus();
    _syncUrlCtrl = TextEditingController(text: 'http://10.117.95.168:8081');
    _syncUserCtrl = TextEditingController();
    _syncPassCtrl = TextEditingController();
    _loadSyncState();
  }

  Future<void> _loadSyncState() async {
    final svc = SyncService.instance;
    await svc.load();
    if (!mounted) return;
    setState(() {
      _syncUrlCtrl.text = svc.serverUrl.isNotEmpty
          ? svc.serverUrl
          : _syncUrlCtrl.text;
      _syncUserCtrl.text = svc.username;
      _syncLoggedIn = svc.isLoggedIn;
      _syncAuto = svc.autoSync;
      _syncUsername = svc.username;
      _syncLastAt = svc.lastSyncAt;
    });
  }

  String _formatSyncTime(int ms) {
    if (ms <= 0) return '';
    final dt = DateTime.fromMillisecondsSinceEpoch(ms);
    String two(int v) => v.toString().padLeft(2, '0');
    return '${two(dt.day)}.${two(dt.month)}.${dt.year} ${two(dt.hour)}:${two(dt.minute)}';
  }

  Future<void> _syncAuth({required bool register}) async {
    final url = _syncUrlCtrl.text.trim();
    final user = _syncUserCtrl.text.trim();
    final pass = _syncPassCtrl.text;
    if (url.isEmpty || user.isEmpty || pass.isEmpty) {
      setState(
        () => _syncStatusText = 'Заполните адрес сервера, логин и пароль',
      );
      return;
    }
    setState(() {
      _syncBusy = true;
      _syncStatusText = register ? 'Регистрация...' : 'Вход...';
    });
    final svc = SyncService.instance;
    try {
      if (register) {
        await svc.register(url: url, username: user, password: pass);
      } else {
        await svc.login(url: url, username: user, password: pass);
      }
      if (!mounted) return;
      setState(() {
        _syncLoggedIn = true;
        _syncUsername = svc.username;
        _syncPassCtrl.clear();
        _syncStatusText = 'Выполняется первая синхронизация...';
      });
      final result = await svc.syncNow(
        onStatus: (status) {
          if (mounted) setState(() => _syncStatusText = status);
        },
      );
      if (!mounted) return;
      setState(() {
        _syncBusy = false;
        _syncStatusText = result.message;
        _syncLastAt = svc.lastSyncAt;
        _syncAuto = svc.autoSync;
      });
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(result.message)),
      );
    } on SyncException catch (e) {
      if (!mounted) return;
      setState(() {
        _syncBusy = false;
        _syncStatusText = e.message;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _syncBusy = false;
        _syncStatusText = 'Ошибка: $e';
      });
    }
  }

  Future<void> _runSyncNow() async {
    setState(() {
      _syncBusy = true;
      _syncStatusText = 'Синхронизация...';
    });
    final res = await SyncService.instance.syncNow(
      onStatus: (status) {
        if (mounted) setState(() => _syncStatusText = status);
      },
    );
    if (!mounted) return;
    setState(() {
      _syncBusy = false;
      _syncStatusText = res.message;
      _syncLastAt = SyncService.instance.lastSyncAt;
    });
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(res.message)),
    );
  }

  Future<void> _syncLogout() async {
    setState(() => _syncBusy = true);
    await SyncService.instance.logout();
    if (!mounted) return;
    setState(() {
      _syncBusy = false;
      _syncLoggedIn = false;
      _syncUsername = '';
      _syncStatusText = 'Вы вышли из аккаунта синхронизации';
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed && _waitingForClipboardKey) {
      _waitingForClipboardKey = false;
      _onReturnedFromBrowser();
    }
  }

  Future<void> _onReturnedFromBrowser() async {
    final addedName = await _tryAutoDetectAndAddKeyFromClipboard(
      silentIfNotFound: true,
    );

    if (!_wizardActive || !mounted) return;

    final nextStep = _wizardStepIndex + 1;
    if (nextStep >= _wizardSteps.length) {
      setState(() {
        _wizardActive = false;
        _wizardStepIndex = 0;
      });
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Мастер подключения завершён! Все ключи сохранены.'),
        ),
      );
      return;
    }

    final stepInfo = _wizardSteps[nextStep];
    final continueWizard = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => AlertDialog(
        title: Text(
          addedName != null
              ? 'Подключено: $addedName'
              : 'Шаг ${_wizardStepIndex + 1} из ${_wizardSteps.length}',
        ),
        content: Text(
          'Переходим к следующему провайдеру (${nextStep + 1}/${_wizardSteps.length}):\n'
          '${stepInfo.title}\n\n'
          'Создайте и скопируйте ключ (${stepInfo.keyPrefixHint}), затем закройте вкладку крестиком «✕».',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('Завершить'),
          ),
          FilledButton.icon(
            onPressed: () => Navigator.of(ctx).pop(true),
            icon: const Icon(Icons.arrow_forward, size: 18),
            label: Text('Открыть ${stepInfo.title.split(' ').first}'),
          ),
        ],
      ),
    );

    if (!mounted) return;
    if (continueWizard == true) {
      setState(() => _wizardStepIndex = nextStep);
      await _launchProviderTab(stepInfo.url);
    } else {
      setState(() {
        _wizardActive = false;
        _wizardStepIndex = 0;
      });
    }
  }

  Future<void> _launchProviderTab(String url) async {
    _waitingForClipboardKey = true;
    final uri = Uri.parse(url);
    final launched = await launchUrl(
      uri,
      mode: LaunchMode.inAppBrowserView,
    );
    if (!launched && mounted) {
      _waitingForClipboardKey = false;
      _wizardActive = false;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Не удалось открыть $url')),
      );
    }
  }

  Future<void> _startSingleOneClickConnect() async {
    setState(() {
      _wizardActive = false;
      _wizardStepIndex = 0;
    });
    await _launchProviderTab('https://console.groq.com/keys');
  }

  Future<void> _startMultiModelConnectWizard() async {
    setState(() {
      _wizardActive = true;
      _wizardStepIndex = 0;
    });
    await _launchProviderTab(_wizardSteps.first.url);
  }

  Future<String?> _tryAutoDetectAndAddKeyFromClipboard({
    bool silentIfNotFound = false,
  }) async {
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    final clipText = data?.text?.trim() ?? '';

    String? detectedName;

    if (clipText.startsWith('gsk_') && clipText.length > 20) {
      detectedName = 'Groq Free';
      if (mounted) {
        setState(() {
          _engineMode = TranslationEngineMode.groqCloud;
          _groqKeyCtrl.text = clipText;
          _groqEnabled = true;
        });
      }
    } else if (clipText.startsWith('AIza') && clipText.length > 25) {
      detectedName = 'Google Gemini Free';
      if (mounted) {
        setState(() {
          _engineMode = TranslationEngineMode.groqCloud;
          _geminiKeyCtrl.text = clipText;
          _geminiEnabled = true;
        });
      }
    } else if (clipText.startsWith('sk-or-') && clipText.length > 20) {
      detectedName = 'OpenRouter Free';
      if (mounted) {
        setState(() {
          _engineMode = TranslationEngineMode.groqCloud;
          _openRouterKeyCtrl.text = clipText;
          _openRouterEnabled = true;
        });
      }
    }

    if (detectedName != null) {
      await _persistSettingsSilently();
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              'Ключ $detectedName распознан и вставлен в своё поле!',
            ),
          ),
        );
      }
      return detectedName;
    } else if (!silentIfNotFound && mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text(
            'В буфере обмена не найден ключ (поддерживаются gsk_..., AIza..., sk-or-...)',
          ),
        ),
      );
    }
    return null;
  }

  void _openExtraProviderEditor({ApiProviderProfile? existing, int? index}) {
    final nameCtrl = TextEditingController(
      text: existing?.name ?? 'Дополнительный API',
    );
    final endpointCtrl = TextEditingController(
      text: existing?.endpointUrl ?? '',
    );
    final keyCtrl = TextEditingController(text: existing?.apiKey ?? '');
    final modelsCtrl = TextEditingController(
      text: existing?.models.join(', ') ?? '',
    );
    bool obscure = true;

    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (ctx) {
        return StatefulBuilder(
          builder: (ctx, setModalState) {
            return Padding(
              padding: EdgeInsets.fromLTRB(
                20,
                16,
                20,
                MediaQuery.of(ctx).viewInsets.bottom + 24,
              ),
              child: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Text(
                      existing == null
                          ? 'Добавить свой OpenAI-совместимый API'
                          : 'Настройка провайдера',
                      style: const TextStyle(
                        fontSize: 17,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                    const SizedBox(height: 12),
                    TextField(
                      controller: nameCtrl,
                      decoration: const InputDecoration(
                        labelText: 'Название провайдера',
                        border: OutlineInputBorder(),
                      ),
                    ),
                    const SizedBox(height: 12),
                    TextField(
                      controller: endpointCtrl,
                      decoration: const InputDecoration(
                        labelText:
                            'Endpoint URL (https://.../v1/chat/completions)',
                        border: OutlineInputBorder(),
                      ),
                    ),
                    const SizedBox(height: 12),
                    TextField(
                      controller: keyCtrl,
                      obscureText: obscure,
                      decoration: InputDecoration(
                        labelText: 'API Key',
                        border: const OutlineInputBorder(),
                        suffixIcon: IconButton(
                          icon: Icon(
                            obscure ? Icons.visibility : Icons.visibility_off,
                          ),
                          onPressed: () =>
                              setModalState(() => obscure = !obscure),
                        ),
                      ),
                    ),
                    const SizedBox(height: 12),
                    TextField(
                      controller: modelsCtrl,
                      maxLines: 2,
                      decoration: const InputDecoration(
                        labelText: 'Модели через запятую',
                        border: OutlineInputBorder(),
                      ),
                    ),
                    const SizedBox(height: 16),
                    FilledButton.icon(
                      onPressed: () {
                        final modelsList = modelsCtrl.text
                            .split(',')
                            .map((e) => e.trim())
                            .where((e) => e.isNotEmpty)
                            .toList();
                        if (keyCtrl.text.trim().isEmpty ||
                            endpointCtrl.text.trim().isEmpty ||
                            modelsList.isEmpty) {
                          return;
                        }
                        final profile = ApiProviderProfile(
                          id: existing?.id ??
                              'extra_${DateTime.now().microsecondsSinceEpoch}',
                          name: nameCtrl.text.trim().isEmpty
                              ? 'Свой API'
                              : nameCtrl.text.trim(),
                          endpointUrl: endpointCtrl.text.trim(),
                          apiKey: keyCtrl.text.trim(),
                          models: modelsList,
                          enabled: existing?.enabled ?? true,
                        );
                        setState(() {
                          _engineMode = TranslationEngineMode.groqCloud;
                          if (index != null) {
                            _extraProviders[index] = profile;
                          } else {
                            _extraProviders.add(profile);
                          }
                        });
                        Navigator.of(ctx).pop();
                      },
                      icon: const Icon(Icons.check),
                      label: const Text('Применить'),
                    ),
                  ],
                ),
              ),
            );
          },
        );
      },
    );
  }

  List<String> _parseModels(String raw, List<String> fallback) {
    final parsed = raw
        .split(',')
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty)
        .toList();
    return parsed.isNotEmpty ? parsed : fallback;
  }

  List<ApiProviderProfile> _collectAllProviders() {
    final list = <ApiProviderProfile>[];

    if (_groqKeyCtrl.text.trim().isNotEmpty) {
      list.add(
        ApiProviderProfile(
          id: 'groq_fixed',
          name: 'Groq Free',
          endpointUrl: _groqEndpoint,
          apiKey: _groqKeyCtrl.text.trim(),
          models: _parseModels(_groqModelsCtrl.text, _defaultGroqModels),
          enabled: _groqEnabled,
        ),
      );
    }

    if (_geminiKeyCtrl.text.trim().isNotEmpty) {
      list.add(
        ApiProviderProfile(
          id: 'gemini_fixed',
          name: 'Google Gemini Free',
          endpointUrl: _geminiEndpoint,
          apiKey: _geminiKeyCtrl.text.trim(),
          models: _parseModels(_geminiModelsCtrl.text, _defaultGeminiModels),
          enabled: _geminiEnabled,
        ),
      );
    }

    if (_openRouterKeyCtrl.text.trim().isNotEmpty) {
      list.add(
        ApiProviderProfile(
          id: 'openrouter_fixed',
          name: 'OpenRouter Free',
          endpointUrl: _openRouterEndpoint,
          apiKey: _openRouterKeyCtrl.text.trim(),
          models:
              _parseModels(_openRouterModelsCtrl.text, _defaultOpenRouterModels),
          enabled: _openRouterEnabled,
        ),
      );
    }

    list.addAll(_extraProviders);
    return list;
  }

  Future<void> _checkOfflineModel() async {
    final ready = await OfflineTranslatorService.instance.isPairDownloaded(
      targetLanguage: _langController.text.trim().isEmpty
          ? 'Russian'
          : _langController.text.trim(),
    );
    if (mounted) {
      setState(() => _offlineModelReady = ready);
    }
  }

  Future<void> _downloadOfflineModel() async {
    setState(() {
      _downloadingOfflineModel = true;
      _offlineStatusStep = 'Подготовка загрузки...';
    });
    try {
      await OfflineTranslatorService.instance.downloadLanguagePair(
        targetLanguage: _langController.text.trim().isEmpty
            ? 'Russian'
            : _langController.text.trim(),
        onProgress: (step) {
          if (mounted) setState(() => _offlineStatusStep = step);
        },
      );
      if (!mounted) return;
      setState(() {
        _offlineModelReady = true;
        _offlineStatusStep = null;
      });
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Офлайн-модель скачана и готова к работе!'),
        ),
      );
    } catch (e) {
      if (!mounted) return;
      setState(() => _offlineStatusStep = null);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          duration: const Duration(seconds: 6),
          content: Text(e.toString().replaceFirst('Exception: ', '')),
        ),
      );
    } finally {
      if (mounted) {
        setState(() => _downloadingOfflineModel = false);
      }
    }
  }

  Future<void> _refreshNeuralStatus() async {
    for (final model in NeuralTranslatorService.models) {
      final ok = await NeuralTranslatorService.instance.isInstalled(model.id);
      if (!mounted) return;
      setState(() => _neuralInstalled[model.id] = ok);
    }
  }

  Future<void> _downloadNeuralModel(NeuralModelInfo model) async {
    if (_neuralDownloading.contains(model.id)) return;
    setState(() {
      _neuralDownloading.add(model.id);
      _neuralFraction[model.id] = 0;
      _neuralProgress[model.id] = 'Подготовка загрузки...';
    });
    try {
      await NeuralTranslatorService.instance.downloadModel(
        model.id,
        onProgress: (fraction, label) {
          if (!mounted) return;
          setState(() {
            _neuralFraction[model.id] = fraction;
            _neuralProgress[model.id] =
                '${(fraction * 100).round()}% • $label';
          });
        },
      );
      if (!mounted) return;
      setState(() {
        _neuralInstalled[model.id] = true;
        _neuralProgress.remove(model.id);
        _neuralFraction.remove(model.id);
      });
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Нейромодель «${model.title}» готова к работе')),
      );
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _neuralProgress.remove(model.id);
        _neuralFraction.remove(model.id);
      });
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          duration: const Duration(seconds: 7),
          content: Text(e.toString().replaceFirst('Exception: ', '')),
        ),
      );
    } finally {
      if (mounted) {
        setState(() => _neuralDownloading.remove(model.id));
      }
    }
  }

  Future<void> _deleteNeuralModel(NeuralModelInfo model) async {
    try {
      await NeuralTranslatorService.instance.deleteModel(model.id);
    } catch (_) {}
    if (!mounted) return;
    setState(() => _neuralInstalled[model.id] = false);
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text('Нейромодель «${model.title}» удалена')),
    );
  }

  Future<void> _handleExportBackup() async {
    setState(() => _backupBusy = true);
    try {
      final path = await BookDatabase.instance.exportBackup();
      if (!mounted) return;
      if (path != null) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content:
                Text('Резервная копия книг, прогресса и словаря сохранена!'),
          ),
        );
      }
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Ошибка экспорта: $e')),
      );
    } finally {
      if (mounted) setState(() => _backupBusy = false);
    }
  }

  Future<void> _handleImportBackup() async {
    setState(() => _backupBusy = true);
    try {
      final restored = await BookDatabase.instance.importBackup();
      if (!mounted) return;
      if (restored) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Библиотека, прогресс и словарь восстановлены!'),
          ),
        );
      }
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Ошибка восстановления: $e')),
      );
    } finally {
      if (mounted) setState(() => _backupBusy = false);
    }
  }

  static String _depthLabel(TranslationDepth depth) {
    switch (depth) {
      case TranslationDepth.fast:
        return 'Быстро';
      case TranslationDepth.balanced:
        return 'Сбалансированно';
      case TranslationDepth.deep:
        return 'Глубоко';
    }
  }

  static String _depthDescription(
    TranslationDepth depth,
    TranslationStyleMode style,
  ) {
    switch (depth) {
      case TranslationDepth.fast:
        return 'Один запрос на 8 абзацев, короткий контекст — минимум токенов и самая высокая скорость.';
      case TranslationDepth.balanced:
        return 'Один запрос на 5 абзацев с полным литературным промптом — разумный баланс качества и расхода токенов.';
      case TranslationDepth.deep:
        return style == TranslationStyleMode.literary
            ? 'Два прохода на 3 абзаца: черновой перевод, затем литературная редактура с большим контекстом. Больше запросов и токенов — самый художественный результат.'
            : 'Запросы по 3 абзаца с расширенным контекстом терминов — точнее и единообразнее, но дороже по токенам.';
    }
  }

  TranslatorSettings _buildUpdatedSettings() {
    final collected = _collectAllProviders();
    final activeFirst = collected.where((p) => p.enabled).firstOrNull ??
        (collected.isNotEmpty ? collected.first : null);

    return TranslatorSettings(
      engineMode: _engineMode,
      styleMode: _styleMode,
      translationDepth: _translationDepth,
      endpointUrl: activeFirst?.endpointUrl ?? _groqEndpoint,
      apiKey: activeFirst?.apiKey ?? '',
      model: activeFirst?.models.firstOrNull ?? 'llama-3.3-70b-versatile',
      fallbackModels: activeFirst != null && activeFirst.models.length > 1
          ? activeFirst.models.sublist(1)
          : _defaultGroqModels.sublist(1),
      providers: collected,
      fallbackToOfflineOnError: _fallbackToOfflineOnError,
      targetLanguage: _langController.text.trim().isEmpty
          ? 'Russian'
          : _langController.text.trim(),
    );
  }

  Future<void> _persistSettingsSilently() async {
    final updated = _buildUpdatedSettings();
    await _settingsService.saveSettings(updated);
  }

  Future<void> _save() async {
    final updated = _buildUpdatedSettings();
    await _settingsService.saveSettings(updated);
    if (!mounted) return;
    Navigator.of(context).pop(updated);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _langController.dispose();
    _groqKeyCtrl.dispose();
    _groqModelsCtrl.dispose();
    _geminiKeyCtrl.dispose();
    _geminiModelsCtrl.dispose();
    _openRouterKeyCtrl.dispose();
    _openRouterModelsCtrl.dispose();
    _syncUrlCtrl.dispose();
    _syncUserCtrl.dispose();
    _syncPassCtrl.dispose();
    super.dispose();
  }

  Widget _buildSyncCard(Color accent) {
    final lastText = _syncLastAt > 0
        ? 'Последняя синхронизация: ${_formatSyncTime(_syncLastAt)}'
        : 'Синхронизация ещё не выполнялась';
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(Icons.cloud_sync_outlined, color: accent),
                const SizedBox(width: 8),
                const Expanded(
                  child: Text(
                    'Синхронизация с сервером',
                    style: TextStyle(
                      fontSize: 16,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 6),
            const Text(
              'Прогресс чтения, заметки, словарь и переводы сохраняются на вашем сервере и подтягиваются на другом устройстве или после переустановки.',
              style: TextStyle(fontSize: 13, color: Color(0xFFA89E93)),
            ),
            const SizedBox(height: 12),
            if (!_syncLoggedIn) ...[
              TextField(
                controller: _syncUrlCtrl,
                keyboardType: TextInputType.url,
                decoration: const InputDecoration(
                  labelText: 'Адрес сервера',
                  hintText: 'http://10.117.95.168:8081',
                  border: OutlineInputBorder(),
                ),
              ),
              const SizedBox(height: 10),
              TextField(
                controller: _syncUserCtrl,
                decoration: const InputDecoration(
                  labelText: 'Логин',
                  border: OutlineInputBorder(),
                ),
              ),
              const SizedBox(height: 10),
              TextField(
                controller: _syncPassCtrl,
                obscureText: _syncObscurePass,
                decoration: InputDecoration(
                  labelText: 'Пароль',
                  border: const OutlineInputBorder(),
                  suffixIcon: IconButton(
                    icon: Icon(
                      _syncObscurePass
                          ? Icons.visibility_outlined
                          : Icons.visibility_off_outlined,
                    ),
                    onPressed: () => setState(
                      () => _syncObscurePass = !_syncObscurePass,
                    ),
                  ),
                ),
              ),
              const SizedBox(height: 12),
              Row(
                children: [
                  Expanded(
                    child: FilledButton.icon(
                      onPressed: _syncBusy
                          ? null
                          : () => _syncAuth(register: false),
                      icon: const Icon(Icons.login, size: 18),
                      label: const Text('Войти'),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: OutlinedButton.icon(
                      onPressed: _syncBusy
                          ? null
                          : () => _syncAuth(register: true),
                      icon: const Icon(Icons.person_add_alt, size: 18),
                      label: const Text('Регистрация'),
                    ),
                  ),
                ],
              ),
            ] else ...[
              Row(
                children: [
                  Icon(Icons.check_circle, color: accent, size: 18),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      'Вошли как $_syncUsername',
                      style: const TextStyle(
                        fontWeight: FontWeight.w600,
                        fontSize: 13.5,
                      ),
                    ),
                  ),
                  TextButton(
                    onPressed: _syncBusy ? null : _syncLogout,
                    child: const Text('Выйти'),
                  ),
                ],
              ),
              Text(
                'Сервер: ${SyncService.normalizeUrl(SyncService.instance.serverUrl)}',
                style: const TextStyle(
                  fontSize: 12,
                  color: Color(0xFFA89E93),
                ),
              ),
              const SizedBox(height: 2),
              Text(
                lastText,
                style: const TextStyle(
                  fontSize: 12,
                  color: Color(0xFFA89E93),
                ),
              ),
              SwitchListTile(
                dense: true,
                contentPadding: EdgeInsets.zero,
                activeColor: accent,
                title: const Text(
                  'Автосинхронизация при запуске',
                  style: TextStyle(fontSize: 13.5),
                ),
                value: _syncAuto,
                onChanged: (v) async {
                  setState(() => _syncAuto = v);
                  SyncService.instance.autoSync = v;
                  await SyncService.instance.save();
                },
              ),
              SizedBox(
                width: double.infinity,
                child: FilledButton.icon(
                  onPressed: _syncBusy ? null : _runSyncNow,
                  icon: _syncBusy
                      ? const SizedBox(
                          width: 16,
                          height: 16,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.sync, size: 18),
                  label: Text(
                    _syncBusy ? 'Синхронизация...' : 'Синхронизировать сейчас',
                  ),
                ),
              ),
            ],
            if (_syncStatusText != null)
              Padding(
                padding: const EdgeInsets.only(top: 10),
                child: Text(
                  _syncStatusText!,
                  style: TextStyle(
                    fontSize: 12.5,
                    color: accent,
                    fontWeight: FontWeight.w500,
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _buildDedicatedProviderBox({
    required Color accent,
    required int orderNumber,
    required String title,
    required String keyHint,
    required String portalUrl,
    required TextEditingController keyController,
    required TextEditingController modelsController,
    required bool enabled,
    required ValueChanged<bool> onToggleEnabled,
    required bool obscureKey,
    required VoidCallback onToggleObscure,
  }) {
    final hasKey = keyController.text.trim().isNotEmpty;

    return Container(
      margin: const EdgeInsets.only(bottom: 12),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: const Color(0xFF191613),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(
          color: (hasKey && enabled)
              ? accent.withOpacity(0.45)
              : Colors.white12,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              CircleAvatar(
                radius: 11,
                backgroundColor: accent.withOpacity(0.2),
                child: Text(
                  '$orderNumber',
                  style: TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.bold,
                    color: accent,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  title,
                  style: const TextStyle(
                    fontWeight: FontWeight.bold,
                    fontSize: 14,
                  ),
                ),
              ),
              IconButton(
                tooltip: 'Открыть сайт для получения ключа',
                icon: Icon(Icons.open_in_new, size: 18, color: accent),
                onPressed: () {
                  _wizardActive = false;
                  _launchProviderTab(portalUrl);
                },
              ),
              Switch(
                activeColor: accent,
                value: enabled,
                onChanged: onToggleEnabled,
              ),
            ],
          ),
          const SizedBox(height: 6),
          TextField(
            controller: keyController,
            obscureText: obscureKey,
            onChanged: (_) {
              if (keyController.text.trim().isNotEmpty) {
                _engineMode = TranslationEngineMode.groqCloud;
              }
              setState(() {});
            },
            decoration: InputDecoration(
              labelText: 'API Key ($keyHint)',
              hintText: keyHint,
              isDense: true,
              border: const OutlineInputBorder(),
              suffixIcon: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  IconButton(
                    tooltip: 'Вставить из буфера',
                    icon: const Icon(Icons.content_paste, size: 18),
                    onPressed: () async {
                      final data =
                          await Clipboard.getData(Clipboard.kTextPlain);
                      final txt = data?.text?.trim() ?? '';
                      if (txt.isNotEmpty) {
                        setState(() {
                          keyController.text = txt;
                          _engineMode = TranslationEngineMode.groqCloud;
                        });
                      }
                    },
                  ),
                  IconButton(
                    icon: Icon(
                      obscureKey ? Icons.visibility : Icons.visibility_off,
                      size: 18,
                    ),
                    onPressed: onToggleObscure,
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 8),
          TextField(
            controller: modelsController,
            maxLines: 2,
            style: const TextStyle(fontSize: 12),
            decoration: const InputDecoration(
              labelText: 'Модели (через запятую)',
              isDense: true,
              border: OutlineInputBorder(),
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final accent = Theme.of(context).colorScheme.primary;

    return Scaffold(
      appBar: AppBar(
        title: const Text('Настройки переводчика'),
        actions: [
          TextButton(
            onPressed: _save,
            child: const Text(
              'Сохранить',
              style: TextStyle(fontWeight: FontWeight.bold),
            ),
          ),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          // Стиль перевода: Художественный / Технический (PDF, стандарты, документы)
          Card(
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Icon(Icons.style_outlined, color: accent),
                      const SizedBox(width: 8),
                      const Text(
                        'Стиль перевода текста',
                        style: TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 10),
                  SegmentedButton<TranslationStyleMode>(
                    segments: const [
                      ButtonSegment(
                        value: TranslationStyleMode.literary,
                        icon: Icon(Icons.auto_stories, size: 18),
                        label: Text('Художественный'),
                      ),
                      ButtonSegment(
                        value: TranslationStyleMode.technical,
                        icon: Icon(Icons.engineering_outlined, size: 18),
                        label: Text('Технический (PDF)'),
                      ),
                    ],
                    selected: {_styleMode},
                    onSelectionChanged: (set) {
                      setState(() => _styleMode = set.first);
                    },
                  ),
                  const SizedBox(height: 14),
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          'Глубина перевода',
                          style: TextStyle(
                            fontSize: 13.5,
                            fontWeight: FontWeight.w600,
                            color: Colors.white.withOpacity(0.88),
                          ),
                        ),
                      ),
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 9,
                          vertical: 3,
                        ),
                        decoration: BoxDecoration(
                          color: accent.withOpacity(0.18),
                          borderRadius: BorderRadius.circular(99),
                        ),
                        child: Text(
                          _depthLabel(_translationDepth),
                          style: TextStyle(
                            fontSize: 11.5,
                            fontWeight: FontWeight.w700,
                            color: accent,
                          ),
                        ),
                      ),
                    ],
                  ),
                  Slider(
                    value: _translationDepth.index.toDouble(),
                    min: 0,
                    max: (TranslationDepth.values.length - 1).toDouble(),
                    divisions: TranslationDepth.values.length - 1,
                    label: _depthLabel(_translationDepth),
                    onChanged: (v) {
                      setState(() {
                        _translationDepth =
                            TranslationDepth.values[v.round()];
                      });
                    },
                  ),
                  Text(
                    _depthDescription(_translationDepth, _styleMode),
                    style: const TextStyle(
                      fontSize: 11.5,
                      height: 1.3,
                      color: Color(0xFFA89E93),
                    ),
                  ),
                ],
              ),
            ),
          ),

          const SizedBox(height: 12),

          Card(
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Icon(Icons.bolt, color: accent),
                      const SizedBox(width: 8),
                      const Expanded(
                        child: Text(
                          'Подключение бесплатных ИИ-моделей',
                          style: TextStyle(
                            fontSize: 16,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 6),
                  const Text(
                    'Каждый провайдер имеет своё отдельное поле для ключа. При ошибке или лимите одного провайдера переводчик сам переключится на следующий.',
                    style: TextStyle(fontSize: 13, color: Color(0xFFA89E93)),
                  ),
                  const SizedBox(height: 14),

                  Row(
                    children: [
                      Expanded(
                        child: FilledButton.icon(
                          onPressed: _startSingleOneClickConnect,
                          icon: const Icon(Icons.flash_on, size: 18),
                          label: const Text(
                            'В 1 клик\n(Groq)',
                            textAlign: TextAlign.center,
                            style: TextStyle(fontSize: 12, height: 1.2),
                          ),
                          style: FilledButton.styleFrom(
                            padding: const EdgeInsets.symmetric(
                              vertical: 12,
                              horizontal: 8,
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: FilledButton.tonalIcon(
                          onPressed: _startMultiModelConnectWizard,
                          icon: const Icon(Icons.layers, size: 18),
                          label: const Text(
                            'Несколько\nмоделей сразу',
                            textAlign: TextAlign.center,
                            style: TextStyle(fontSize: 12, height: 1.2),
                          ),
                          style: FilledButton.styleFrom(
                            padding: const EdgeInsets.symmetric(
                              vertical: 12,
                              horizontal: 8,
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),

                  const SizedBox(height: 16),

                  _buildDedicatedProviderBox(
                    accent: accent,
                    orderNumber: 1,
                    title: 'Groq Free (Основной)',
                    keyHint: 'gsk_...',
                    portalUrl: 'https://console.groq.com/keys',
                    keyController: _groqKeyCtrl,
                    modelsController: _groqModelsCtrl,
                    enabled: _groqEnabled,
                    onToggleEnabled: (v) => setState(() => _groqEnabled = v),
                    obscureKey: _obscureGroq,
                    onToggleObscure: () =>
                        setState(() => _obscureGroq = !_obscureGroq),
                  ),

                  _buildDedicatedProviderBox(
                    accent: accent,
                    orderNumber: 2,
                    title: 'Google Gemini Free',
                    keyHint: 'AIza...',
                    portalUrl: 'https://aistudio.google.com/app/apikey',
                    keyController: _geminiKeyCtrl,
                    modelsController: _geminiModelsCtrl,
                    enabled: _geminiEnabled,
                    onToggleEnabled: (v) => setState(() => _geminiEnabled = v),
                    obscureKey: _obscureGemini,
                    onToggleObscure: () =>
                        setState(() => _obscureGemini = !_obscureGemini),
                  ),

                  _buildDedicatedProviderBox(
                    accent: accent,
                    orderNumber: 3,
                    title: 'OpenRouter Free',
                    keyHint: 'sk-or-...',
                    portalUrl: 'https://openrouter.ai/settings/keys',
                    keyController: _openRouterKeyCtrl,
                    modelsController: _openRouterModelsCtrl,
                    enabled: _openRouterEnabled,
                    onToggleEnabled: (v) =>
                        setState(() => _openRouterEnabled = v),
                    obscureKey: _obscureOpenRouter,
                    onToggleObscure: () =>
                        setState(() => _obscureOpenRouter = !_obscureOpenRouter),
                  ),

                  for (int i = 0; i < _extraProviders.length; i++)
                    Container(
                      margin: const EdgeInsets.only(bottom: 8),
                      padding: const EdgeInsets.all(10),
                      decoration: BoxDecoration(
                        color: const Color(0xFF191613),
                        borderRadius: BorderRadius.circular(10),
                        border: Border.all(color: Colors.white12),
                      ),
                      child: Row(
                        children: [
                          Expanded(
                            child: Text(
                              '${i + 4}. ${_extraProviders[i].name}',
                              style:
                                  const TextStyle(fontWeight: FontWeight.bold),
                            ),
                          ),
                          IconButton(
                            icon: const Icon(Icons.edit_outlined, size: 18),
                            onPressed: () => _openExtraProviderEditor(
                              existing: _extraProviders[i],
                              index: i,
                            ),
                          ),
                          IconButton(
                            icon: const Icon(
                              Icons.delete_outline,
                              size: 18,
                              color: Colors.redAccent,
                            ),
                            onPressed: () =>
                                setState(() => _extraProviders.removeAt(i)),
                          ),
                        ],
                      ),
                    ),

                  Align(
                    alignment: Alignment.centerRight,
                    child: TextButton.icon(
                      onPressed: () => _openExtraProviderEditor(),
                      icon: const Icon(Icons.add, size: 18),
                      label: const Text('Добавить свой API'),
                    ),
                  ),

                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    activeColor: accent,
                    title: const Text(
                      'Страховка: переходить на офлайн-словарь при сбое всех ИИ',
                      style: TextStyle(fontSize: 13),
                    ),
                    value: _fallbackToOfflineOnError,
                    onChanged: (v) =>
                        setState(() => _fallbackToOfflineOnError = v),
                  ),
                ],
              ),
            ),
          ),

          const SizedBox(height: 12),

          Card(
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Icon(Icons.offline_pin_outlined, color: accent),
                      const SizedBox(width: 8),
                      const Expanded(
                        child: Text(
                          'Встроенный офлайн-переводчик',
                          style: TextStyle(
                            fontSize: 16,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                      ),
                      Switch(
                        activeColor: accent,
                        value:
                            _engineMode == TranslationEngineMode.offlineLocal,
                        onChanged: (val) async {
                          if (val) {
                            setState(() {
                              _engineMode = TranslationEngineMode.offlineLocal;
                            });
                            if (!_offlineModelReady) {
                              await _downloadOfflineModel();
                            }
                          } else {
                            setState(() {
                              _engineMode = TranslationEngineMode.groqCloud;
                            });
                          }
                        },
                      ),
                    ],
                  ),
                  const SizedBox(height: 6),
                  const Text(
                    'Работает без интернета и ключей. Переключать режим (ИИ / Офлайн) можно также прямо в верхней панели читалки.',
                    style: TextStyle(fontSize: 13, color: Color(0xFFA89E93)),
                  ),
                  const SizedBox(height: 12),
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          _offlineStatusStep ??
                              (_offlineModelReady
                                  ? 'Статус: языковая модель загружена'
                                  : 'Статус: модель ещё не загружена'),
                          style: TextStyle(
                            fontSize: 12,
                            color: _offlineStatusStep != null
                                ? accent
                                : _offlineModelReady
                                    ? Colors.greenAccent
                                    : const Color(0xFFA89E93),
                          ),
                        ),
                      ),
                      OutlinedButton.icon(
                        onPressed: _downloadingOfflineModel
                            ? null
                            : _downloadOfflineModel,
                        icon: _downloadingOfflineModel
                            ? const SizedBox(
                                width: 14,
                                height: 14,
                                child:
                                    CircularProgressIndicator(strokeWidth: 2),
                              )
                            : const Icon(Icons.download, size: 18),
                        label: Text(
                          _offlineModelReady ? 'Проверить' : 'Скачать модель',
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),

          const SizedBox(height: 12),

          Card(
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Icon(Icons.psychology_outlined, color: accent),
                      const SizedBox(width: 8),
                      const Expanded(
                        child: Text(
                          'Офлайн-нейроперевод (OPUS-MT)',
                          style: TextStyle(
                            fontSize: 16,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                      ),
                      Switch(
                        activeColor: accent,
                        value: _engineMode ==
                            TranslationEngineMode.offlineNeural,
                        onChanged: (val) {
                          setState(() {
                            _engineMode = val
                                ? TranslationEngineMode.offlineNeural
                                : TranslationEngineMode.groqCloud;
                          });
                        },
                      ),
                    ],
                  ),
                  const SizedBox(height: 6),
                  const Text(
                    'Локальная нейросеть MarianMT работает прямо на устройстве через ONNX Runtime — без интернета и API-ключей. Поддерживаются направления EN↔RU; для остальных языков автоматически используется ML Kit. Нейросеть медленнее ML Kit, лучше всего подходит для коротких фрагментов и реплик в комиксах.',
                    style: TextStyle(fontSize: 13, color: Color(0xFFA89E93)),
                  ),
                  const SizedBox(height: 12),
                  for (final model in NeuralTranslatorService.models)
                    Container(
                      margin: const EdgeInsets.only(bottom: 8),
                      padding: const EdgeInsets.all(10),
                      decoration: BoxDecoration(
                        color: const Color(0xFF191613),
                        borderRadius: BorderRadius.circular(10),
                        border: Border.all(color: Colors.white12),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      model.title,
                                      style: const TextStyle(
                                        fontWeight: FontWeight.bold,
                                        fontSize: 13.5,
                                      ),
                                    ),
                                    const SizedBox(height: 2),
                                    Text(
                                      _neuralDownloading.contains(model.id)
                                          ? (_neuralProgress[model.id] ??
                                              'Загрузка...')
                                          : (_neuralInstalled[model.id] ==
                                                  true
                                              ? 'Скачана • ~${model.approxSizeLabel}'
                                              : 'Не скачана • ~${model.approxSizeLabel}'),
                                      style: TextStyle(
                                        fontSize: 11.5,
                                        color: _neuralDownloading
                                                .contains(model.id)
                                            ? accent
                                            : (_neuralInstalled[model.id] ==
                                                    true
                                                ? Colors.greenAccent
                                                : const Color(0xFFA89E93)),
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                              if (_neuralInstalled[model.id] == true &&
                                  !_neuralDownloading.contains(model.id))
                                IconButton(
                                  icon: const Icon(
                                    Icons.delete_outline,
                                    size: 18,
                                    color: Colors.redAccent,
                                  ),
                                  tooltip: 'Удалить модель',
                                  onPressed: () => _deleteNeuralModel(model),
                                ),
                              OutlinedButton.icon(
                                onPressed:
                                    _neuralDownloading.contains(model.id)
                                        ? null
                                        : () => _downloadNeuralModel(model),
                                icon: _neuralDownloading.contains(model.id)
                                    ? const SizedBox(
                                        width: 14,
                                        height: 14,
                                        child: CircularProgressIndicator(
                                          strokeWidth: 2,
                                        ),
                                      )
                                    : const Icon(Icons.download, size: 16),
                                label: Text(
                                  _neuralDownloading.contains(model.id)
                                      ? 'Загрузка'
                                      : (_neuralInstalled[model.id] == true
                                          ? 'Проверить'
                                          : 'Скачать'),
                                ),
                              ),
                            ],
                          ),
                          if (_neuralDownloading.contains(model.id)) ...[
                            const SizedBox(height: 8),
                            ClipRRect(
                              borderRadius: BorderRadius.circular(3),
                              child: LinearProgressIndicator(
                                value: _neuralFraction[model.id] ?? 0,
                                minHeight: 4,
                                backgroundColor: Colors.white12,
                                color: accent,
                              ),
                            ),
                          ],
                        ],
                      ),
                    ),
                  const Text(
                    'Файлы моделей загружаются с HuggingFace (~112 МБ на направление). Если HuggingFace недоступен без VPN — включите VPN на время загрузки.',
                    style: TextStyle(fontSize: 11.5, color: Color(0xFFA89E93)),
                  ),
                ],
              ),
            ),
          ),

          const SizedBox(height: 12),

          Card(
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Icon(Icons.backup_outlined, color: accent),
                      const SizedBox(width: 8),
                      const Expanded(
                        child: Text(
                          'Резервная копия книг, прогресса и словаря',
                          style: TextStyle(
                            fontSize: 16,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 6),
                  const Text(
                    'Сохраняет все книги, места остановки чтения, переводы и личный словарь в один файл .db.',
                    style: TextStyle(fontSize: 13, color: Color(0xFFA89E93)),
                  ),
                  const SizedBox(height: 12),
                  Row(
                    children: [
                      Expanded(
                        child: OutlinedButton.icon(
                          onPressed: _backupBusy ? null : _handleExportBackup,
                          icon: const Icon(Icons.upload_file, size: 18),
                          label: const Text('Сохранить копию'),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: OutlinedButton.icon(
                          onPressed: _backupBusy ? null : _handleImportBackup,
                          icon: const Icon(Icons.restore_page, size: 18),
                          label: const Text('Восстановить'),
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),

          const SizedBox(height: 12),

          _buildSyncCard(accent),

          const SizedBox(height: 12),

          Card(
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: TextField(
                controller: _langController,
                onChanged: (_) => _checkOfflineModel(),
                decoration: const InputDecoration(
                  labelText: 'Язык перевода',
                  hintText: 'Russian',
                  helperText:
                      'Офлайн-словарь ML Kit: Russian, English, Ukrainian, German, French, Spanish, Italian, Portuguese, Polish, Czech, Dutch, Turkish, Arabic, Hindi, Chinese, Japanese, Korean и др.',
                  helperMaxLines: 3,
                  border: OutlineInputBorder(),
                ),
              ),
            ),
          ),

          const SizedBox(height: 20),
          FilledButton.icon(
            onPressed: _save,
            icon: const Icon(Icons.save),
            label: const Text('Сохранить настройки'),
          ),
        ],
      ),
    );
  }
}
