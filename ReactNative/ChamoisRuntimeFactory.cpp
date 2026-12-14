#include "ChamoisRuntimeFactory.h"

#include "ChamoisJSIRuntime.h"

#include <react/runtime/JSRuntimeFactory.h>

namespace {

class ChamoisRuntimeFactory final : public facebook::react::JSRuntimeFactory {
 public:
  std::unique_ptr<facebook::react::JSRuntime> createJSRuntime(
      std::shared_ptr<facebook::react::MessageQueueThread> /*msgQueueThread*/) noexcept override {
    ChJsiRuntimeConfig config{};
    // 6 MB demand-paged nursery avoids a minor GC before first paint while keeping steady-state footprint low.
    config.nurseryBytes = 6 * 1024 * 1024;
#ifndef DEBUG
    // Match Hermes's Release behavior: trust code-signed app bundles to skip full-file
    // checksum verification, per-function bytecode/const rescans, and eager atom interning.
    config.skipBytecodeChecksum = 1;
#endif
    return std::make_unique<facebook::react::JSIRuntimeHolder>(
        chamois::jsi::makeChamoisJSIRuntime(config));
  }
};

} // namespace

extern "C" void *jsrt_create_chamois_factory(void) {
  // React Native casts the pointer back to `JSRuntimeFactory *`.
  return static_cast<facebook::react::JSRuntimeFactory *>(new ChamoisRuntimeFactory());
}
