// Track A AOT unit — NOT proven to cross into interpreter yet.
// Linking mechanism TBD after custom SDK build with DART_DYNAMIC_MODULES.

import 'interp_bridge.dart';

void main() {
  print('aot: start');
  final result = callInterpretedAdd(2, 3); // must cross mode boundary
  print('aot: interp returned $result');
  final back = aotMultiply(result, 4);
  print('aot: final $back');
  triggerGc();
  print('aot: done');
}

int aotMultiply(int a, int b) => a * b;

void triggerGc() {
  List.generate(50000, (_) => List.filled(100, 42));
}
