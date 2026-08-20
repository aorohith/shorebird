// Placeholder bridge used by aot_main until embedder wiring exists.
// In the real harness this becomes FFI / Dart_Invoke into loaded bytecode.

int callInterpretedAdd(int a, int b) {
  // TODO(spike-03): invoke interpretedAdd from loaded bytecode module.
  // Host-only stub so `dart analyze` / compile smoke tests can run:
  return a + b;
}
