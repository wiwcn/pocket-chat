import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show rootBundle;
import 'package:path/path.dart' as p;

import '../core/models.dart';
import '../core/thinking.dart';
import '../services/background_downloads.dart';
import '../services/chat_store.dart';
import '../services/debug_log.dart';
import '../services/engine.dart';
import '../services/llamacpp_engine.dart';
import '../services/mnn_engine.dart';
import '../services/model_downloader.dart';
import '../services/system_links.dart';

class AppStore extends ChangeNotifier {
  AppStore();

  final ChatStore _store = ChatStore();
  final ModelDownloader _downloader = ModelDownloader();
  final MnnEngine mnnEngine = MnnEngine();
  final LlamaCppEngine llamaEngine = LlamaCppEngine();
  StreamSubscription<EngineEvent>? _engineSub;
  StreamSubscription<EngineEvent>? _llamaSub;

  /// 当前活跃引擎：按模型的 engine 字段路由。默认 MNN。
  ChatEngine get engine =>
      activeModel != null && activeModel!.isGguf ? llamaEngine : mnnEngine;

  /// 释放所有引擎，避免引擎路由 getter 在模型切换时序中释放错实例。
  Future<void> releaseAllEngines() async {
    await mnnEngine.release();
    await llamaEngine.release();
  }

  List<ModelSpec> catalog = const [];
  final Set<String> installed = {};
  final Map<String, DownloadProgress> downloads = {};
  final Set<String> _cancelled = {};
  List<ChatSession> sessions = [];
  ChatSession? activeSession;
  ModelSpec? activeModel;
  EngineSettings settings = EngineSettings();

  bool booting = true;
  bool modelLoading = false;
  bool modelReady = false;
  bool generating = false;
  bool stopping = false;
  String? engineError;
  /// 模型加载过程的可见提示（"正在加载…" / "已就绪"）。
  String? loadHint;
  Timer? _loadHintTimer;
  int tabIndex = 0;
  ThemeMode themeMode = ThemeMode.system;
  bool dynamicColor = false;
  int themeSeed = 0xFF1A6B51;
  bool oled = false;
  GenerationStats? lastStats;
  final ValueNotifier<ThemeMode> themeModeNotifier =
      ValueNotifier<ThemeMode>(ThemeMode.system);
  final ValueNotifier<bool> dynamicColorNotifier = ValueNotifier<bool>(false);
  final ValueNotifier<int> themeSeedNotifier =
      ValueNotifier<int>(0xFF1A6B51);
  final ValueNotifier<bool> oledNotifier = ValueNotifier<bool>(false);

  String? _streamingSessionId;
  Map<String, dynamic> _prefs = {};
  final Map<String, DateTime> _downloadTicks = {};

  // 反退化兜底：小模型长生成时可能陷入重复循环，反复吐同一 token（如「H」）。
  // 采样层惩罚之外，这里检测尾部短模式的连续重复，命中即自动停止。
  bool _repetitionStopped = false;

  ModelSpec? specFor(String id) {
    for (final m in catalog) {
      if (m.id == id) return m;
    }
    return null;
  }

  bool isInstalled(String id) => installed.contains(id);
  bool isDownloading(String id) => downloads.containsKey(id);

  Future<void> init() async {
    if (!booting) return;
    debugLog.info('app', 'init start');
    try {
      await mnnEngine.initialize();
      _engineSub = mnnEngine.events.listen(_onEngineEvent);
      // GGUF 引擎：注入 nativeLibraryDir（APK 解压静态引擎 ELF 处），并订阅事件。
      final nativeDir = await SystemLinks.nativeLibraryDir();
      llamaEngine.configure(nativeLibraryDir: nativeDir);
      await llamaEngine.initialize();
      _llamaSub = llamaEngine.events.listen(_onEngineEvent);
      _prefs = await _store.loadPreferences();
      themeMode = ThemeMode.values.firstWhere(
        (m) => m.name == (_prefs['themeMode'] as String? ?? 'system'),
        orElse: () => ThemeMode.system,
      );
      dynamicColor = _prefs['dynamicColor'] as bool? ?? false;
      themeSeed = _prefs['themeSeed'] as int? ?? 0xFF1A6B51;
      oled = _prefs['oledMode'] as bool? ?? false;
      themeModeNotifier.value = themeMode;
      dynamicColorNotifier.value = dynamicColor;
      themeSeedNotifier.value = themeSeed;
      oledNotifier.value = oled;
      settings = await _store.loadSettings();

      try {
        final raw = jsonDecode(await rootBundle.loadString('assets/models.json'));
        catalog = (raw as List)
            .map((e) => ModelSpec.fromJson((e as Map).cast<String, dynamic>()))
            .toList();
      } catch (e) {
        engineError = '模型目录加载失败：$e';
      }

      sessions = await _store.loadSessions();
      installed.addAll(
        await _store.scanInstalled(catalog.map((e) => e.id).toSet()),
      );
      debugLog.info('app',
          'init done: catalog=${catalog.length}, installed=${installed.length}, sessions=${sessions.length}, useMmap=${settings.useMmap}');
    } catch (e) {
      // 任一步失败都不能让 App 永远卡在启动闪屏。
      engineError = '初始化失败：$e';
      debugLog.error('app', 'init failed: $e');
    } finally {
      booting = false;
      notifyListeners();
    }
  }

  Future<void> setTab(int index) async {
    tabIndex = index;
    notifyListeners();
  }

  Future<void> setThemeMode(ThemeMode mode) async {
    themeMode = mode;
    themeModeNotifier.value = mode;
    _prefs['themeMode'] = mode.name;
    await _store.savePreferences(_prefs);
    notifyListeners();
  }

  Future<void> setDynamicColor(bool value) async {
    dynamicColor = value;
    dynamicColorNotifier.value = value;
    _prefs['dynamicColor'] = value;
    await _store.savePreferences(_prefs);
    notifyListeners();
  }

  Future<void> setThemeSeed(int value) async {
    themeSeed = value;
    themeSeedNotifier.value = value;
    _prefs['themeSeed'] = value;
    await _store.savePreferences(_prefs);
    notifyListeners();
  }

  Future<void> setOled(bool value) async {
    oled = value;
    oledNotifier.value = value;
    _prefs['oledMode'] = value;
    await _store.savePreferences(_prefs);
    notifyListeners();
  }

  Future<void> updateSettings(EngineSettings next) async {
    settings = next;
    await _store.saveSettings(next);
    notifyListeners();
    // 思考配置若已变更，模型已就绪时必须通过 set_config 实时下发。
    // 此前只在 load 时写入 overrides，运行中改动永远不生效——这就是
    // "思考与否/强度无法控制"的根因。set_config 本身很轻量，这里无条件
    // 下发（无模型时是空操作），避免可变对象引用导致的新旧值比较失真。
    if (modelReady) {
      await applyThinking();
    }
  }

  /// 把当前思考开关通过 MNN set_config 实时下发到已加载的模型。
  /// 无模型加载时是安全的空操作（Dart 侧直接返回）。
  Future<bool> applyThinking() async {
    if (!modelReady) return false;
    // GGUF 系引擎无运行时 set_config，思考开关在每轮 generate 请求里下发。
    if (activeModel?.isGguf == true) return false;
    final ok = await mnnEngine.setConfig(settings.thinkingConfigOverrides());
    debugLog.info('model', 'applyThinking: enable=${settings.enableThinking}, ok=$ok');
    return ok;
  }

  /// GGUF 引擎设置（arena / O_DIRECT）变更后需重新加载才能生效。
  Future<void> setGgufOptions({int? arenaMiB, bool? useODirect}) async {
    if (arenaMiB != null) settings.arenaMiB = arenaMiB;
    if (useODirect != null) settings.useODirect = useODirect;
    await _store.saveSettings(settings);
    debugLog.info('settings',
        'arenaMiB=${settings.arenaMiB}, useODirect=${settings.useODirect}');
    if (modelReady && activeModel?.isGguf == true) {
      await releaseAllEngines();
      modelReady = false;
      activeModel = null;
      loadHint = '引擎参数已更新，下次进入对话将重新加载';
    }
    notifyListeners();
  }

  /// 更新 mmap 开关。已加载模型时先释放，下次加载按新设置生效。
  Future<void> setUseMmap(bool value) async {
    if (settings.useMmap == value) return;
    settings.useMmap = value;
    await _store.saveSettings(settings);
    debugLog.info('settings', 'useMmap=$value');
    if (modelReady) {
      await debugLog.checkpoint('model', 'reload after mmap toggle');
      await releaseAllEngines();
      modelReady = false;
      activeModel = null;
      loadHint = '加载方式已更新，下次进入对话将重新加载';
    }
    notifyListeners();
  }

  DownloadProgress _withSpeed(String id, DownloadProgress next) {
    final now = DateTime.now();
    final previous = downloads[id];
    final lastTick = _downloadTicks[id];
    var speed = previous?.bytesPerSecond ?? 0;
    if (previous != null && lastTick != null) {
      final elapsed = now.difference(lastTick).inMilliseconds;
      final delta = next.received - previous.received;
      if (elapsed >= 300 && delta > 0) {
        final instant = delta * 1000 / elapsed;
        speed = speed <= 0 ? instant : speed * 0.65 + instant * 0.35;
        _downloadTicks[id] = now;
      }
    } else {
      _downloadTicks[id] = now;
    }
    return DownloadProgress(
      received: next.received,
      total: next.total,
      file: next.file,
      bytesPerSecond: speed,
    );
  }

  Future<String?> downloadModel(ModelSpec spec) async {
    if (downloads.containsKey(spec.id)) return null;
    _cancelled.remove(spec.id);
    debugLog.info('download', 'start: ${spec.id} (${spec.sizeBytes} bytes)');
    try {
      unawaited(BackgroundDownloads.ensurePermission());
      unawaited(BackgroundDownloads.start(
        title: '正在下载 ${spec.name}',
        text: '准备中…',
        progress: -1,
      ));
      final files = await _downloader.listFiles(spec);
      final dir = await _store.modelDir(spec.id);
      final root = Directory(dir);
      if (await root.exists()) {
        await root.create(recursive: true);
      }
      downloads[spec.id] = const DownloadProgress(received: 0, total: 0);
      _downloadTicks.remove(spec.id);
      notifyListeners();
      await _downloader.download(
        model: spec,
        files: files,
        destDir: dir,
        onProgress: (progress) {
          downloads[spec.id] = _withSpeed(spec.id, progress);
          _updateDownloadNotification();
          notifyListeners();
        },
        isCancelled: () => _cancelled.contains(spec.id),
      );
      installed.add(spec.id);
      downloads.remove(spec.id);
      _downloadTicks.remove(spec.id);
      _stopDownloadNotificationIfIdle();
      notifyListeners();
      debugLog.info('download', 'done: ${spec.id}');
      return null;
    } on DownloadCancelled {
      downloads.remove(spec.id);
      _downloadTicks.remove(spec.id);
      _stopDownloadNotificationIfIdle();
      notifyListeners();
      debugLog.info('download', 'cancelled: ${spec.id}');
      return '已取消下载';
    } catch (e) {
      downloads.remove(spec.id);
      _downloadTicks.remove(spec.id);
      _stopDownloadNotificationIfIdle();
      notifyListeners();
      debugLog.error('download', 'failed: ${spec.id}, $e');
      return '下载失败：$e';
    }
  }

  void cancelDownload(String id) {
    _cancelled.add(id);
    downloads.remove(id);
    _downloadTicks.remove(id);
    _stopDownloadNotificationIfIdle();
    notifyListeners();
  }

  /// 将所有进行中下载的已接收/总字节聚合成一条通知进度。
  void _updateDownloadNotification() {
    if (downloads.isEmpty) return;
    var received = 0;
    var total = 0;
    for (final progress in downloads.values) {
      received += progress.received;
      total += progress.total;
    }
    final percent = total <= 0
        ? 0
        : ((received * 100) / total).round().clamp(0, 100).toInt();
    final text = downloads.length == 1
        ? '${specFor(downloads.keys.first)?.name ?? '模型'} · $percent%'
        : '${downloads.length} 个模型 · $percent%';
    unawaited(BackgroundDownloads.update(progress: percent, text: text));
  }

  void _stopDownloadNotificationIfIdle() {
    if (downloads.isEmpty) {
      unawaited(BackgroundDownloads.stop());
    }
  }

  Future<void> deleteModel(ModelSpec spec) async {
    if (activeModel?.id == spec.id) {
      // 删除当前模型前先结束生成，避免模型文件被删除时引擎仍在使用。
      if (generating) {
        await stopGeneration();
        _finishStreaming();
      }
      await releaseAllEngines();
      activeModel = null;
      modelReady = false;
    }
    final dir = await _store.modelDir(spec.id);
    final directory = Directory(dir);
    if (await directory.exists()) await directory.delete(recursive: true);
    installed.remove(spec.id);
    notifyListeners();
  }

  Future<String> _configPath(ModelSpec spec) async {
    final dir = await _store.modelDir(spec.id);
    return p.join(dir, 'config.json');
  }

  /// 找到模型目录下第一个 .gguf 权重文件（GGUF 系引擎用）。
  Future<String?> _ggufPath(ModelSpec spec) async {
    final dir = Directory(await _store.modelDir(spec.id));
    if (!await dir.exists()) return null;
    final files = await dir
        .list(recursive: true)
        .where((e) => e is File && e.path.toLowerCase().endsWith('.gguf'))
        .cast<File>()
        .toList();
    if (files.isEmpty) return null;
    // 优先选体积最大的（通常是主权重，而非 mmproj）。
    files.sort((a, b) => b.lengthSync().compareTo(a.lengthSync()));
    return files.first.path;
  }

  /// 把 model id 转成安全的目录名（mmap 临时目录用）。
  String _safeDirName(String id) =>
      id.replaceAll(RegExp(r'[^A-Za-z0-9._-]'), '_');

  Future<bool> loadModel(ModelSpec spec) async {
    if (!installed.contains(spec.id)) return false;
    if (activeModel?.id == spec.id && modelReady) return true;
    modelLoading = true;
    engineError = null;
    loadHint = '正在加载 ${spec.name}…';
    notifyListeners();
    await debugLog.checkpoint('model',
        'load start: id=${spec.id}, params=${spec.paramsLabel}, useMmap=${settings.useMmap}, threads=${settings.threads}, backend=${settings.backend}');
    try {
      await releaseAllEngines();

      // ---- GGUF 系引擎（diskinfer / llama.cpp）----
      if (spec.isGguf) {
        final gguf = await _ggufPath(spec);
        if (gguf == null) {
          engineError = '未找到 .gguf 权重文件，请重新下载';
          loadHint = null;
          debugLog.error('model', 'gguf not found: ${spec.id}');
          return false;
        }
        final env = <String, String>{};
        final args = <String>[];
        // 磁盘流式引擎：下发 arena 大小与 O_DIRECT 开关。
        if (spec.engine == 'diskinfer') {
          if (settings.arenaMiB > 0) {
            args.add('--arena');
            args.add('${settings.arenaMiB}');
          }
          if (settings.useODirect) {
            env['LLAMA_DISK_ODIRECT'] = '1';
          } else {
            env['LLAMA_DISK_ODIRECT'] = '0';
          }
        }
        final ok = await llamaEngine.load(EngineLoadSpec(
          modelPath: gguf,
          engineId: spec.engine,
          contextLength: spec.contextLength > 0 ? spec.contextLength : 4096,
          args: args,
          env: env,
        ));
        if (!ok) {
          activeModel = null;
          modelReady = false;
          engineError = 'GGUF 引擎启动失败：请查看调试日志';
          loadHint = null;
          return false;
        }
        activeModel = spec;
        modelReady = true;
        loadHint = '${spec.name} 已就绪';
        _loadHintTimer?.cancel();
        _loadHintTimer = Timer(const Duration(seconds: 3), () {
          if (loadHint == '${spec.name} 已就绪') {
            loadHint = null;
            notifyListeners();
          }
        });
        return true;
      }

      // ---- MNN 引擎（.mnn 格式）----
      final path = await _configPath(spec);
      // 用应用私有目录作为 mmap 临时路径，降低大模型推理时的内存峰值。
      // 只有设置里开启 mmap 时才创建并使用该目录。
      String? mmapDir;
      if (settings.useMmap) {
        try {
          final root = await _store.modelsDir();
          // 每个模型必须用独立的 mmap 临时目录，并在加载前清空。
          // MNN 在 use_mmap 模式下会把权重分片/转换缓存写进 tmp_path，
          // 若多个模型共用同一个 .mmap，缓存文件名可能重名或残留旧版本
          // 文件，导致加载时权重错位 —— 表现就是部分模型（qwen3.5-0.8b、
          // minicpm4 等）重复吐出同一个字符，且只在开启 mmap 后出现。
          mmapDir = p.join(root.path, '.mmap', _safeDirName(spec.id));
          final dir = Directory(mmapDir);
          if (await dir.exists()) {
            await dir.delete(recursive: true);
          }
          await dir.create(recursive: true);
          debugLog.info('model', 'mmap dir reset: $mmapDir');
        } catch (_) {
          mmapDir = null;
        }
      }

      final overrides =
          settings.encodeOverrides(spec, mmapDir: mmapDir);
      await debugLog.checkpoint('model', 'native load begin: $overrides');
      var ok = await engine.load(EngineLoadSpec(
        modelPath: path,
        configPath: path,
        overridesJson: overrides,
      ));
      // 部分模型/设备不支持 mmap，回退到整块加载再试一次。
      if (!ok && mmapDir != null && settings.useMmap) {
        await debugLog.checkpoint('model', 'mmap load failed, retry without mmap');
        ok = await engine.load(EngineLoadSpec(
          modelPath: path,
          configPath: path,
          overridesJson:
              settings.encodeOverrides(spec, useMmapOverride: false),
        ));
      }
      await debugLog.checkpoint('model', 'native load result: $ok');
      if (!ok) {
        activeModel = null;
        modelReady = false;
        engineError = '模型加载失败：请确认文件完整，或尝试降低线程数';
        loadHint = null;
        debugLog.error('model', 'load failed: ${spec.id}');
        return false;
      }
      activeModel = spec;
      modelReady = true;
      // load 完成后再显式下发一次思考开关，确保运行中改动与模型状态一致
      // （overrides 已包含 jinja.context，这一步兜底 set_config 路径）。
      await applyThinking();
      loadHint = '${spec.name} 已就绪';
      _loadHintTimer?.cancel();
      _loadHintTimer = Timer(const Duration(seconds: 3), () {
        if (loadHint == '${spec.name} 已就绪') {
          loadHint = null;
          notifyListeners();
        }
      });
      return true;
    } catch (e) {
      activeModel = null;
      modelReady = false;
      engineError = '模型加载失败：$e';
      loadHint = null;
      debugLog.error('model', 'load exception: $e');
      return false;
    } finally {
      modelLoading = false;
      notifyListeners();
    }
  }

  Future<void> startChat(ModelSpec spec) async {
    if (generating) return;
    final ok = await loadModel(spec);
    if (!ok) return;
    final session = ChatSession(
      id: DateTime.now().microsecondsSinceEpoch.toString(),
      title: '新对话',
      modelId: spec.id,
      modelName: spec.name,
      messages: [],
      updatedAt: DateTime.now(),
    );
    sessions.insert(0, session);
    activeSession = session;
    tabIndex = 0;
    notifyListeners();
  }

  Future<void> openSession(ChatSession session) async {
    if (generating) return;
    final spec = specFor(session.modelId);
    if (spec != null && activeModel?.id != session.modelId) {
      await loadModel(spec);
    }
    activeSession = session;
    tabIndex = 0;
    notifyListeners();
  }

  Future<void> newChat() async {
    if (generating) return;
    final spec = activeModel ??
        (sessions.isNotEmpty ? specFor(sessions.first.modelId) : null);
    if (spec == null) return;
    await startChat(spec);
  }

  Future<void> deleteSession(ChatSession session) async {
    // 删除正在流式输出的会话时，先请求停止，避免引擎回调丢失导致
    // generating 永久为 true、App 卡死在"生成中"。
    if (generating && _streamingSessionId == session.id) {
      await stopGeneration();
      _finishStreaming();
    }
    sessions.removeWhere((s) => s.id == session.id);
    if (activeSession?.id == session.id) activeSession = null;
    await _store.saveSessions(sessions);
    notifyListeners();
  }

  /// 统一收尾流式状态，确保任何路径都不会把 generating 卡在 true。
  void _finishStreaming({GenerationStats? stats}) {
    generating = false;
    stopping = false;
    _streamingSessionId = null;
    if (stats != null) lastStats = stats;
  }

  bool get canAttachImage =>
      modelReady && !generating && activeModel?.vision == true;

  Future<void> send(String text, {String? imagePath}) async {
    final session = activeSession;
    if (session == null || generating || !modelReady) return;
    var trimmed = text.trim();
    if (trimmed.isEmpty && imagePath == null) return;
    if (trimmed.isEmpty) trimmed = '描述这张图片。';

    session.messages.add(ChatMessage(
      role: ChatRole.user,
      content: trimmed,
      imagePath: imagePath,
    ));
    if (session.messages.length == 1) {
      session.title = trimmed.length > 24 ? '${trimmed.substring(0, 24)}…' : trimmed;
    }
    session.messages.add(ChatMessage(role: ChatRole.assistant, content: ''));
    session.updatedAt = DateTime.now();
    _streamingSessionId = session.id;
    generating = true;
    stopping = false;
    engineError = null;
    _repetitionStopped = false;
    notifyListeners();
    await debugLog.checkpoint('chat',
        'generate begin: session=${session.id}, history=${session.messages.length - 1}, maxTokens=${settings.maxNewTokens}, image=${imagePath != null}');

    final history = session.messages
        .where((m) => m != session.messages.last)
        .map((m) => ChatMessage(
              role: m.role,
              content: m.engineContent,
              stats: m.stats,
              createdAt: m.createdAt,
            ))
        .toList();
    final limit = settings.contextMessages.clamp(1, 200);
    final byCount = history.length > limit
        ? history.sublist(history.length - limit)
        : history;
    // 再按模型的原生上下文窗口裁剪：MNN 不会替我们做溢出保护，
    // 超出 max_position_embeddings 时行为不可预期。这里按 token 估算
    // 留出余量，从最新消息往旧消息累加。
    final recent = _fitHistoryToContext(byCount, activeModel?.contextLength ?? 0);
    try {
      await engine.generate(EngineGenerateRequest(
        history: recent,
        systemPrompt: settings.systemPromptWithThinking(),
        maxTokens: settings.maxNewTokens,
        temperature: settings.temperature,
        topP: settings.topP,
        topK: settings.topK,
        repeatPenalty: settings.repetitionPenalty,
        enableThinking: settings.enableThinking,
      ));
    } catch (e) {
      _finishStreaming();
      if (session.messages.isNotEmpty) {
        session.messages.last.content = '生成失败：$e';
      }
      debugLog.error('chat', 'generate exception: $e');
      notifyListeners();
    }
  }

  Future<void> clearContext() async {
    if (generating) return;
    await engine.reset();
    activeSession?.messages.clear();
    notifyListeners();
  }

  Future<void> stopGeneration() async {
    if (!generating) return;
    stopping = true;
    notifyListeners();
    await engine.stop();
  }

  void _onEngineEvent(EngineEvent event) {
    final streamId = _streamingSessionId;
    // 事件必须归属到发起生成的会话，而不是"当前打开的会话"——后者在
    // 生成期间可能已被删除/切换，导致 token/done 被吞、generating 卡死。
    if (streamId == null) return;
    ChatSession? session;
    for (final candidate in sessions) {
      if (candidate.id == streamId) {
        session = candidate;
        break;
      }
    }

    switch (event.type) {
      case 'stage':
        // native 阶段打点：直接落盘， assistance 崩溃时也能看到执行到哪一步。
        debugLog.info('native', event.message ?? '');
        break;
      case 'token':
        if (session == null || session.messages.isEmpty) return;
        if (session.messages.last.content.isEmpty) {
          final t = event.text ?? '';
          debugLog.info('chat', 'first token received: ${_preview(t)}');
        }
        if (_repetitionStopped) return; // 已因退化停止，忽略后续残留 token
        session.messages.last.content += event.text ?? '';
        // 反退化兜底：检测尾部短模式连续重复，命中则自动停止生成本轮。
        if (_isDegenerateRepeat(session.messages.last.content)) {
          _repetitionStopped = true;
          stopping = true;
          debugLog.error('chat',
              'degenerate repetition detected, auto-stopping generation');
          unawaited(engine.stop());
        }
        notifyListeners();
        break;
      case 'done':
        debugLog.info('chat',
            'generate done: output=${event.stats?.outputTokens ?? 0}, elapsed=${event.stats?.elapsedMs ?? 0}ms');
        // 实测思考折叠：记录解析结果（而非只看标签是否存在）。
        // 注意 MNN 的 chat template 通常把 <think> 注入 prompt，
        // 模型只输出 </think>，所以 open=false 是正常现象。
        if (session != null && session.messages.isNotEmpty) {
          final raw = session.messages.last.content;
          final parts = splitThinking(raw);
          debugLog.info(
              'chat',
              'think-audit: state=${parts.state.name} '
              'think=${parts.thinking.length} answer=${parts.answer.length} '
              'open=${raw.contains("\u003cthink\u003e")} '
              'close=${raw.contains("\u003c/think\u003e")} '
              'head=${_preview(raw, 50)}');
        }
        _finishStreaming(stats: event.stats);
        if (session != null && session.messages.isNotEmpty) {
          session.messages.last.stats = event.stats;
          session.updatedAt = DateTime.now();
          sessions.sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
          unawaited(_store.saveSessions(sessions));
        }
        notifyListeners();
        break;
      case 'error':
        _finishStreaming();
        final message = event.message ?? '未知错误';
        debugLog.error('engine', 'generate error: $message');
        engineError = message;
        if (session != null &&
            session.messages.isNotEmpty &&
            session.messages.last.content.isEmpty) {
          session.messages.last.content = '生成失败：$message';
        }
        notifyListeners();
        break;
    }
  }

  /// 日志预览：把换行转成可见转义，避免污染单行日志；限制长度。
  String _preview(String text, [int max = 40]) {
    final flat = text.replaceAll('\n', '\\n').replaceAll('\r', '\\r');
    return flat.length <= max ? flat : '${flat.substring(0, max)}…';
  }

  /// 按模型原生上下文窗口裁剪历史。
  ///
  /// 只保留能塞进窗口的最新若干条，并给输出预留 25% 余量。token 数用
  /// 「CJK 每字 1 token + 拉丁每 4 字符 1 token」粗略估算——不需要精确，
  /// 目的是避免明显超出 `max_position_embeddings` 后引擎行为不可预期。
  List<ChatMessage> _fitHistoryToContext(
    List<ChatMessage> history,
    int contextLength,
  ) {
    if (contextLength <= 0 || history.length < 2) return history;
    final budget = (contextLength * 0.75).round();
    var used = 0;
    final kept = <ChatMessage>[];
    for (var i = history.length - 1; i >= 0; i--) {
      final message = history[i];
      final cost = _estimateTokens(message.content) + 8;
      // 至少保留最新一条，避免窗口极小时把用户当前问题也丢掉。
      if (kept.isNotEmpty && used + cost > budget) break;
      used += cost;
      kept.add(message);
    }
    if (kept.length == history.length) return history;
    debugLog.info('chat',
        'context trim: ${history.length} -> ${kept.length} msgs, ~$used/$contextLength tokens');
    return kept.reversed.toList();
  }

  /// 粗略的 token 估算：CJK 字符基本 1 字 1 token，拉丁文本约 4 字符 1 token。
  static int _estimateTokens(String text) {
    var cjk = 0;
    var total = 0;
    for (final rune in text.runes) {
      total++;
      if (rune >= 0x2E80) cjk++;
    }
    return cjk + ((total - cjk) / 4).ceil();
  }

  /// 检测文本尾部是否出现退化式重复：某个长度 1~12 的模式连续重复多次。
  /// 典型症状是「H」或「哈哈哈哈」或整句循环。仅检查尾部窗口，避免误判
  /// 正文里合法的少量重复；需连续重复达到阈值才判定，防止正常文本被截断。
  bool _isDegenerateRepeat(String text) {
    // 只在积累到一定长度后检测，且只看尾部 400 字，控制开销。
    if (text.length < 8) return false;
    final window = text.length > 400 ? text.substring(text.length - 400) : text;
    // 单个字符连续重复：如 HHHHHHHH…（用户报告的「一长串 H」）。
    if (_trailingCharRepeat(window) >= 12) return true;
    // 短模式（2~12 字）连续重复 >= 4 次。
    for (var len = 2; len <= 12; len++) {
      if (window.length < len * 4) break;
      final tail = window.substring(window.length - len * 4);
      final block = tail.substring(0, len);
      var allSame = true;
      for (var i = 1; i < 4; i++) {
        if (tail.substring(i * len, (i + 1) * len) != block) {
          allSame = false;
          break;
        }
      }
      if (allSame) return true;
    }
    return false;
  }

  /// 末尾同一字符连续出现的次数。
  int _trailingCharRepeat(String text) {
    if (text.isEmpty) return 0;
    final last = text.codeUnitAt(text.length - 1);
    var count = 0;
    for (var i = text.length - 1; i >= 0; i--) {
      if (text.codeUnitAt(i) != last) break;
      count++;
    }
    return count;
  }

  Future<void> releaseModel() async {
    if (generating) {
      await stopGeneration();
      _finishStreaming();
    }
    await debugLog.checkpoint('model', 'release begin');
    await releaseAllEngines();
    modelReady = false;
    activeModel = null;
    debugLog.info('model', 'released');
    notifyListeners();
  }

  @override
  void dispose() {
    _loadHintTimer?.cancel();
    _engineSub?.cancel();
    _llamaSub?.cancel();
    mnnEngine.dispose();
    llamaEngine.dispose();
    _downloader.dispose();
    super.dispose();
  }
}
