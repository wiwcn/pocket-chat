import '../core/models.dart';

/// 引擎种类。字符串常量直接对应 `ModelSpec.engine` 与 diskinfer 的 `apiFlavor`。
class EngineKind {
  const EngineKind._();

  static const String mnn = 'mnn';
  static const String diskinfer = 'diskinfer';
  static const String llamacpp = 'llamacpp';

  /// 是否为 GGUF 系引擎（相对 MNN 的 .mnn 格式）。
  static bool isGguf(String? kind) =>
      kind == diskinfer || kind == llamacpp;

  static String label(String? kind) {
    switch (kind) {
      case mnn:
        return 'MNN';
      case diskinfer:
        return 'diskinfer';
      case llamacpp:
        return 'llama.cpp';
      default:
        return 'MNN';
    }
  }
}

/// 引擎加载参数。同时承载 MNN（configPath/overridesJson）与
/// llama.cpp（modelPath/args/env/port）两套所需的字段。
class EngineLoadSpec {
  const EngineLoadSpec({
    required this.modelPath,
    this.engineId = EngineKind.mnn,
    this.configPath,
    this.overridesJson,
    this.args = const <String>[],
    this.env = const <String, String>{},
    this.contextLength = 4096,
    this.port = 8711,
  });

  /// 模型文件路径：MNN 指向 config.json；llama.cpp 指向 .gguf。
  final String modelPath;
  final String engineId;

  /// MNN 专用：config.json 路径与 overrides JSON。
  final String? configPath;
  final String? overridesJson;

  /// llama.cpp 专用：命令行参数与环境变量（arena 等）。
  final List<String> args;
  final Map<String, String> env;
  final int contextLength;
  final int port;
}

/// 统一生成请求。
class EngineGenerateRequest {
  const EngineGenerateRequest({
    required this.history,
    required this.systemPrompt,
    required this.maxTokens,
    this.temperature = 0.8,
    this.topP = 0.9,
    this.topK = 40,
    this.repeatPenalty = 1.05,
    this.enableThinking = true,
  });

  final List<ChatMessage> history;
  final String systemPrompt;
  final int maxTokens;
  final double temperature;
  final double topP;
  final int topK;
  final double repeatPenalty;
  final bool enableThinking;
}

/// 统一推理引擎接口。MnnEngine 与 LlamaCppEngine 均实现此接口，
/// AppStore 只依赖它，按 ModelSpec.engine 路由到具体实例。
abstract interface class ChatEngine {
  Stream<EngineEvent> get events;

  Future<void> initialize();

  Future<bool> load(EngineLoadSpec spec);

  Future<void> generate(EngineGenerateRequest request);

  /// 运行时配置。MNN 支持（set_config）；llama.cpp 无运行时配置，返回 false。
  Future<bool> setConfig(Map<String, dynamic> config);

  Future<void> stop();

  Future<void> reset();

  Future<void> release();

  Future<void> dispose();
}
