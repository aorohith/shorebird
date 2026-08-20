// Track A embedder harness sketch — Spike #3 iOS interpreter feasibility.
//
// STATUS: SKETCH ONLY. Does NOT compile against stock Flutter / stock dartaotruntime.
// Requires a custom Dart SDK built with BOTH:
//   - DART_PRECOMPILED_RUNTIME (AOT host)
//   - DART_DYNAMIC_MODULES     (KBC interpreter + Dart_Load*FromBytecode)
//
// DO NOT claim AOT↔interp works until this links, deploys to a physical device,
// and the success criteria in RUNBOOK.md pass.
//
// API names verified against Dart 3.9.2 headers at:
//   $FLUTTER_ROOT/bin/cache/dart-sdk/include/dart_api.h
// Exact link/init sequence still TBD after SDK source checkout.

#include <cstdio>
#include <cstdint>
#include <cstdlib>
#include <vector>

#include "include/dart_api.h"

// TODO(spike-03): load from files produced by gen_snapshot / dart2bytecode.
extern "C" const uint8_t kAotVmSnapshotData[];
extern "C" const uint8_t kAotVmSnapshotInstructions[];
extern "C" const uint8_t kAotIsolateSnapshotData[];
extern "C" const uint8_t kAotIsolateSnapshotInstructions[];

static bool ReadFile(const char* path, std::vector<uint8_t>* out) {
  FILE* f = std::fopen(path, "rb");
  if (f == nullptr) {
    std::fprintf(stderr, "failed to open %s\n", path);
    return false;
  }
  std::fseek(f, 0, SEEK_END);
  const long size = std::ftell(f);
  std::fseek(f, 0, SEEK_SET);
  if (size <= 0) {
    std::fclose(f);
    return false;
  }
  out->resize(static_cast<size_t>(size));
  const size_t n = std::fread(out->data(), 1, out->size(), f);
  std::fclose(f);
  return n == out->size();
}

static Dart_Handle CheckError(Dart_Handle handle) {
  if (Dart_IsError(handle)) {
    std::fprintf(stderr, "Dart error: %s\n", Dart_GetError(handle));
    std::abort();
  }
  return handle;
}

// TODO(spike-03): real CreateIsolate callbacks (message handler, library tag
// handler, etc.) once we have a linkable libdart_precompiled_runtime.
static Dart_Isolate CreateAotIsolate(char** error) {
  Dart_IsolateFlags flags;
  Dart_IsolateFlagsInitialize(&flags);
  // Snapshot buffers + instructions come from gen_snapshot app-aot output.
  return Dart_CreateIsolateGroup(
      /*script_uri=*/"aot_main.dart",
      /*name=*/"main",
      /*snapshot_data=*/kAotIsolateSnapshotData,
      /*snapshot_instructions=*/kAotIsolateSnapshotInstructions,
      &flags,
      /*isolate_group_data=*/nullptr,
      /*isolate_data=*/nullptr,
      error);
}

int main(int argc, char** argv) {
  if (argc < 2) {
    std::fprintf(stderr, "usage: %s <interp_lib.bytecode>\n", argv[0]);
    return 2;
  }

  // TODO(spike-03): Dart_Initialize with AOT VM snapshot pieces.
  // Stock Flutter release VM is DART_PRECOMPILED_RUNTIME WITHOUT dynamic
  // modules — Dart_LoadScriptFromBytecode will not work there.

  char* error = nullptr;
  Dart_Isolate isolate = CreateAotIsolate(&error);
  if (isolate == nullptr) {
    std::fprintf(stderr, "CreateAotIsolate failed: %s\n",
                 error != nullptr ? error : "(null)");
    std::free(error);
    return 1;
  }

  Dart_EnterIsolate(isolate);
  Dart_EnterScope();

  std::vector<uint8_t> bytecode;
  if (!ReadFile(argv[1], &bytecode)) {
    return 1;
  }
  if (!Dart_IsBytecode(bytecode.data(),
                       static_cast<intptr_t>(bytecode.size()))) {
    std::fprintf(stderr, "buffer is not Dart bytecode\n");
    return 1;
  }

  // Public embedding API (Dart 3.9.2): load bytecode into current isolate.
  CheckError(Dart_LoadScriptFromBytecode(
      bytecode.data(), static_cast<intptr_t>(bytecode.size())));

  // Cross-mode call sketch — exact library/field names depend on how
  // dart2bytecode packages the module and how AOT host imports it.
  Dart_Handle lib = CheckError(Dart_RootLibrary());
  Dart_Handle name = CheckError(Dart_NewStringFromCString("interpretedAdd"));
  Dart_Handle args[2] = {
      CheckError(Dart_NewInteger(2)),
      CheckError(Dart_NewInteger(3)),
  };
  Dart_Handle result =
      CheckError(Dart_Invoke(lib, name, /*number_of_arguments=*/2, args));
  int64_t value = 0;
  CheckError(Dart_IntegerToInt64(result, &value));
  std::printf("aot->interp interpretedAdd(2,3) => %lld\n",
              static_cast<long long>(value));

  // Force GC between boundary crossings (success criterion #3).
  Dart_ExecuteGarbageCollection(isolate);

  Dart_ExitScope();
  Dart_ShutdownIsolate();
  // TODO(spike-03): Dart_Cleanup
  return 0;
}
