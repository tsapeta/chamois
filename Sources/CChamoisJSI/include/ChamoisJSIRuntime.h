#ifndef CHAMOIS_JSI_RUNTIME_H
#define CHAMOIS_JSI_RUNTIME_H

#include "ChamoisJSIBridge.h"

#ifdef __cplusplus

#include <jsi/jsi.h>
#include <memory>

namespace chamois::jsi {

class IChamoisRuntime : public facebook::jsi::ICast {
 public:
  static constexpr facebook::jsi::UUID uuid{
      0x6368616d,
      0x6f69,
      0x7331,
      0x9c4a,
      0x4368616d6f69ULL};

  virtual ChVmState* chamoisVmState() noexcept = 0;
  virtual void* chamoisSwiftVm() noexcept = 0;
};

/// Create a Chamois runtime implementing React Native 0.86+ `facebook::jsi::Runtime`.
std::unique_ptr<facebook::jsi::Runtime> makeChamoisJSIRuntime(
    const ChJsiRuntimeConfig& config = ChJsiRuntimeConfig{});

} // namespace chamois::jsi

extern "C" {
#endif

/// C-compatible factory returning a heap-allocated `facebook::jsi::Runtime*` (opaque `void*`).
void* chamois_jsi_runtime_create(const ChJsiRuntimeConfig* config);

/// Destroy a runtime previously created with `chamois_jsi_runtime_create`.
void chamois_jsi_runtime_destroy(void* runtime);

#ifdef __cplusplus
} // extern "C"
#endif

#endif // CHAMOIS_JSI_RUNTIME_H
