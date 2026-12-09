import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;

import '../core/models.dart';
import 'engine.dart';
import 'engine_bundle.dart';

/// 基于 diskinfer/llama.cpp 预编译静态 ELF 的推理引擎。
///
/// 与 MnnEngine 的 JNI 直连不同，本引擎把静态二进制作为独立进程启动，
/// 通过本地 HTTP（127.0.0.1）的 OpenAI 兼容 SSE 协议通信。这样：
/// - 磁盘 arena 流式由引擎内的 LLAMA_DISK_STREAM_MB 控制（真·权重流式）；
/// - 思考内容走 reasoning_content 独立字段，与正文分离；
/// - 不依赖 JNI，MNN 与 llama.cpp 两套引擎可并存。
class LlamaCppEngine implements ChatEngine {
  LlamaCppEngine({EngineBundle? bundle})
      : _bundle = bundle ?? EngineBundle(nativeLibraryDir: '');

  final EngineBundle _bundle;
  final StreamController<EngineEvent> _controller =
      StreamController<EngineEvent>.broadcast();

  Process? _process;
  String? _engineId;
  int _port = 8711;
  http.Client? _client;
  bool _cancelled = false;

  @override
  Stream<EngineEvent> get events => _controller.stream;

  /// 由 AppStore 在 init 时注入 nativeLibraryDir（APK 安装时解压引擎 ELF 的目录）。
  void configure({required String nativeLibraryDir}) {
    _bundleRef = EngineBundle(nativeLibraryDir: nativeLibraryDir);
  }

  EngineBundle? _bundleRef;

  EngineBundle get bundle => _bundleRef ?? _bundle;

  @override
  Future<void> initialize() async {
    // 进程模型无需常驻事件订阅，EventChannel 由 MnnEngine 持有。
    // 这里只确保客户端可用。
    _client ??= http.Client();
  }

  @override
  Future<bool> load(EngineLoadSpec spec) async {
    final engineId = EngineKind.isGguf(spec.engineId) ? spec.engineId : 'llamacpp';
    _engineId = engineId;
    _port = spec.port;

    final bin = bundle.pathFor(engineId);
    if (bin == null) {
      _controller.add(EngineEvent('error',
          message: '未打包 $engineId 引擎（nativeLibraryDir=${bundle.nativeLibraryDir}）'));
      return false;
    }

    await _killProcess();
    _cancelled = false;

    // 组装启动参数：两种引擎的 CLI 不同，按 apiFlavor 分别构造
    // （对齐 diskinfer 源码 buildEngineArgs）。
    final args = <String>[];
    if (engineId == EngineKind.diskinfer) {
      // diskinfer fork：--api-only / --n-ctx / --arena / --moe。
      args.addAll([
        '--api-only',
        '-m', spec.modelPath,
        '--port', '$_port',
        '--n-ctx', '${spec.contextLength}',
      ]);
    } else {
      // 标准 llama-server：-c / -ub / --no-webui / --host。
      args.addAll([
        '-m', spec.modelPath,
        '-c', '${spec.contextLength}',
        '-ub', '512',
        '--host', '127.0.0.1',
        '--port', '$_port',
        '--no-webui',
      ]);
    }
    // 透传调用方注入的额外参数（--moe / --arena 等）。
    args.addAll(spec.args);
    final env = <String, String>{...spec.env};

    try {
      _process = await Process.start(bin, args, environment: env);
      // 消费 stderr，避免管道填满阻塞子进程；关键行转成 stage 事件。
      _process!.stderr
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .listen((line) {
        if (line.trim().isNotEmpty) {
          _controller.add(EngineEvent('stage', message: line.trim()));
        }
      });
      _process!.exitCode.then<void>((code) {
        // 非主动停止的退出视为错误，让上层能复位 generating 状态。
        if (!_cancelled && code != 0) {
          _controller.add(
              EngineEvent('error', message: '引擎进程退出（code=$code）'));
        }
      });

      final ready = await _waitReady();
      if (!ready) {
        await _killProcess();
        _controller.add(EngineEvent('error', message: '引擎启动超时或退出'));
        return false;
      }
      _client ??= http.Client();
      return true;
    } catch (e) {
      _controller.add(EngineEvent('error', message: '引擎启动失败：$e'));
      return false;
    }
  }

  /// 轮询 /health 直到就绪或超时（磁盘引擎首次加载可能很慢）。
  Future<bool> _waitReady({Duration timeout = const Duration(seconds: 180)}) async {
    final deadline = DateTime.now().add(timeout);
    final probe = http.Client();
    try {
      while (DateTime.now().isBefore(deadline)) {
        if (_cancelled) return false;
        final exit = _process?.exitCode;
        if (exit != null) {
          // 进程已退出，无需继续等待。
          return false;
        }
        try {
          final resp = await probe
              .get(Uri.parse('http://127.0.0.1:$_port/health'))
              .timeout(const Duration(seconds: 2));
          if (resp.statusCode == 200) return true;
        } catch (_) {
          // 服务尚未起来，继续轮询。
        }
        await Future<void>.delayed(const Duration(milliseconds: 400));
      }
      return false;
    } finally {
      probe.close();
    }
  }

  @override
  Future<void> generate(EngineGenerateRequest request) async {
    final client = _client;
    if (client == null) {
      _controller.add(EngineEvent('error', message: '引擎未初始化'));
      return;
    }
    _cancelled = false;

    final messages = <Map<String, dynamic>>[];
    if (request.systemPrompt.trim().isNotEmpty) {
      messages.add({
        'role': 'system',
        'content': request.systemPrompt.trim(),
      });
    }
    for (final m in request.history) {
      messages.add({'role': m.role.name, 'content': m.content});
    }

    final body = <String, dynamic>{
      'messages': messages,
      'stream': true,
      'max_tokens': request.maxTokens,
      'temperature': request.temperature,
      'top_p': request.topP,
      'top_k': request.topK,
      'repeat_penalty': request.repeatPenalty,
      'stream_options': {'include_usage': true},
    };
    if (_engineId == EngineKind.diskinfer) {
      body['enable_thinking'] = request.enableThinking;
    } else if (!request.enableThinking) {
      body['chat_template_kwargs'] = {'enable_thinking': false};
    }

    final req = http.Request(
      'POST',
      Uri.parse('http://127.0.0.1:$_port/v1/chat/completions'),
    )
      ..headers.addAll({
        'Content-Type': 'application/json',
        'Accept': 'text/event-stream',
      })
      ..body = jsonEncode(body);

    var outputTokens = 0;
    var thinkingOpened = false;
    var thinkingClosed = false;
    try {
      final resp = await client.send(req);
      if (resp.statusCode < 200 || resp.statusCode >= 300) {
        final err = await resp.stream.bytesToString();
        _controller.add(
            EngineEvent('error', message: 'HTTP ${resp.statusCode}: $err'));
        return;
      }
      await for (final line in resp.stream
          .transform(utf8.decoder)
          .transform(const LineSplitter())) {
        if (_cancelled) break;
        if (!line.startsWith('data:')) continue;
        final payload = line.substring(5).trim();
        if (payload.isEmpty || payload == '[DONE]') continue;
        Map<String, dynamic> obj;
        try {
          obj = jsonDecode(payload) as Map<String, dynamic>;
        } catch (_) {
          continue;
        }
        if (obj['error'] != null) {
          final msg = obj['error'] is Map
              ? obj['error']['message'] ?? '引擎错误'
              : obj['error'].toString();
          _controller.add(EngineEvent('error', message: msg.toString()));
          return;
        }
        final usage = obj['usage'];
        if (usage is Map && usage['completion_tokens'] is num) {
          outputTokens = (usage['completion_tokens'] as num).toInt();
        }
        final choices = obj['choices'];
        if (choices is List && choices.isNotEmpty) {
          final delta = (choices.first as Map)['delta'];
          if (delta is Map) {
            // 思考走独立字段（diskinfer 的 reasoning_content），但为复用
            // 现有的 <think> 折叠 UI，注入时用标签包裹成统一 token 流。
            final reasoning = delta['reasoning_content'] ?? delta['reasoning'];
            if (reasoning is String && reasoning.isNotEmpty) {
              outputTokens++;
              if (!thinkingOpened) {
                _controller.add(EngineEvent('token', text: '<think>'));
                thinkingOpened = true;
              }
              _controller.add(EngineEvent('token', text: reasoning));
            }
            final content = delta['content'];
            if (content is String && content.isNotEmpty) {
              outputTokens++;
              if (thinkingOpened && !thinkingClosed) {
                _controller.add(EngineEvent('token', text: '</think>'));
                thinkingClosed = true;
              }
              _controller.add(EngineEvent('token', text: content));
            }
          }
        }
      }
      _controller.add(EngineEvent('done', stats: GenerationStats(
        outputTokens: outputTokens,
      )));
    } catch (e) {
      if (_cancelled) {
        _controller.add(EngineEvent('done', stats: GenerationStats(
          outputTokens: outputTokens,
        )));
      } else {
        _controller.add(EngineEvent('error', message: '生成失败：$e'));
      }
    }
  }

  @override
  Future<bool> setConfig(Map<String, dynamic> config) async {
    // 进程引擎不支持运行时 set_config；思考开关在 generate 请求里下发。
    return false;
  }

  @override
  Future<void> stop() async {
    _cancelled = true;
    // 关闭专用客户端会中断正在进行的 SSE 流。
    _client?.close();
    _client = http.Client();
  }

  @override
  Future<void> reset() async {
    // 无状态协议：每轮请求都带完整 history，无需重置 KV。
    return;
  }

  @override
  Future<void> release() async {
    _cancelled = true;
    await _killProcess();
  }

  Future<void> _killProcess() async {
    final proc = _process;
    _process = null;
    if (proc == null) return;
    try {
      proc.kill();
    } catch (_) {}
    try {
      await proc.exitCode.timeout(const Duration(seconds: 2));
    } catch (_) {}
  }

  @override
  Future<void> dispose() async {
    await release();
    _client?.close();
    await _controller.close();
  }
}
