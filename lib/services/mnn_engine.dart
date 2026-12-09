import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';

import '../core/models.dart';
import 'engine.dart';

/// Dart side of the Kotlin/JNI bridge to MNN's libllm.
class MnnEngine implements ChatEngine {
  static const MethodChannel _methods = MethodChannel('mnn_pocket/engine');
  static const EventChannel _events = EventChannel('mnn_pocket/events');

  final StreamController<EngineEvent> _controller =
      StreamController<EngineEvent>.broadcast();
  StreamSubscription<dynamic>? _subscription;
  final Completer<void> _ready = Completer<void>();

  @override
  Stream<EngineEvent> get events => _controller.stream;

  @override
  Future<void> initialize() async {
    if (_subscription != null) return;
    _subscription = _events.receiveBroadcastStream().listen(
      (event) {
        if (event is Map) {
          _controller.add(EngineEvent.fromMap(event));
        }
      },
      onError: (Object error) {
        _controller.add(EngineEvent('error', message: error.toString()));
      },
    );
    if (!_ready.isCompleted) _ready.complete();
  }

  @override
  Future<bool> load(EngineLoadSpec spec) async {
    await _ready.future;
    final ok = await _methods.invokeMethod<bool>('load', {
      'configPath': spec.configPath,
      'overrides': spec.overridesJson,
    });
    return ok ?? false;
  }

  /// 便捷方法：保留旧的具名参数调用方式（供测试/兼容）。
  Future<bool> loadMnn({
    required String configPath,
    required String overridesJson,
  }) =>
      load(EngineLoadSpec(
        modelPath: configPath,
        configPath: configPath,
        overridesJson: overridesJson,
      ));

  @override
  Future<void> generate(EngineGenerateRequest request) async {
    final messages = <ChatMessage>[
      if (request.systemPrompt.trim().isNotEmpty)
        ChatMessage(role: ChatRole.system, content: request.systemPrompt.trim()),
      ...request.history,
    ];
    await _methods.invokeMethod<void>('generate', {
      'roles': messages.map((m) => m.role.name).toList(),
      'contents': messages.map((m) => m.content).toList(),
      'maxTokens': request.maxTokens,
    });
  }

  /// 运行时下发配置片段（例如 jinja.context.enable_thinking 思考开关）。
  /// MNN 通过 set_config 增量 merge 并重建 chat template，无需重新加载模型。
  @override
  Future<bool> setConfig(Map<String, dynamic> config) async {
    await _ready.future;
    final ok = await _methods.invokeMethod<bool>('setConfig', {
      'config': jsonEncode(config),
    });
    return ok ?? false;
  }

  @override
  Future<void> stop() async {
    await _methods.invokeMethod<void>('stop');
  }

  @override
  Future<void> reset() async {
    await _methods.invokeMethod<void>('reset');
  }

  @override
  Future<void> release() async {
    await _methods.invokeMethod<void>('release');
  }

  @override
  Future<void> dispose() async {
    await _subscription?.cancel();
    await _controller.close();
  }

  String encodeOverrides(Map<String, dynamic> overrides) => jsonEncode(overrides);
}
