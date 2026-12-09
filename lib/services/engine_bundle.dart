import 'dart:io';

/// 定位随 APK 安装的静态推理引擎 ELF。
///
/// Android 只允许执行 nativeLibraryDir（applicationInfo.nativeLibraryDir）
/// 下的二进制，不允许执行 app 私有 files 目录里的文件（noexec）。
/// 因此引擎 ELF 以 `lib{name}_engine.so` 命名放进 jniLibs/{abi}/，
/// 系统安装时解压到 nativeLibraryDir 并保留执行权限。Dart 侧直接取路径启动。
class EngineBundle {
  EngineBundle({required this.nativeLibraryDir});

  final String nativeLibraryDir;

  /// engineId → nativeLibraryDir 中的文件名（对应 jniLibs/{abi}/lib*.so）。
  static const Map<String, String> _libNames = {
    'diskinfer': 'libdiskinfer_engine.so',
    'llamacpp': 'libllamacpp_engine.so',
  };

  /// 返回可执行文件的绝对路径；未打包该引擎或文件不存在时返回 null。
  String? pathFor(String engineId) {
    final name = _libNames[engineId];
    if (name == null || nativeLibraryDir.isEmpty) return null;
    final path = '$nativeLibraryDir/$name';
    return File(path).existsSync() ? path : null;
  }

  /// 异步别名，保持与早期调用点兼容。
  Future<String?> ensure(String engineId) async => pathFor(engineId);

  /// 引擎是否随包提供。
  bool supports(String engineId) => _libNames.containsKey(engineId);
}
