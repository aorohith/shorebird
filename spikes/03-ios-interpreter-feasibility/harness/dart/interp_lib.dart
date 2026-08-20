// Track A interpreted unit — compile with dart2bytecode once SDK supports it.
// aotCallback must be resolved at load time against the AOT host (mechanism TBD).

int interpretedAdd(int a, int b) {
  return aotCallback(a + b); // calls back into AOT
}

/// Linked at load time to AOT `aotMultiply` or equivalent — placeholder stub.
int aotCallback(int x) {
  // TODO(spike-03): replace with native/AOT-resolved callback once embedder loads.
  return x;
}
