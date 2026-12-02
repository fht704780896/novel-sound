import '../src/rust/frb_generated.dart';

/// 初始化 flutter_rust_bridge 运行时（原生平台）。
///
/// Android 走 FRB 默认加载路径：Rust 核心以 `libfqapi_core.so` 从包内 dlopen。
Future<void> initRustRuntime() => RustLib.init();
