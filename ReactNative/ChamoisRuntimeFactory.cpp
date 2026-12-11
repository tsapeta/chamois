#include "ChamoisRuntimeFactory.h"

#include "ChamoisJSIRuntime.h"

#include <react/runtime/JSRuntimeFactory.h>

namespace {

class ChamoisRuntimeFactory final : public facebook::react::JSRuntimeFactory {
 public:
  std::unique_ptr<facebook::react::JSRuntime> createJSRuntime(
      std::shared_ptr<facebook::react::MessageQueueThread> /*msgQueueThread*/) noexcept override {
    ChJsiRuntimeConfig config{};
#ifndef DEBUG
    // Match Hermes's Release behavior: skip full-file bytecode checksum verification
    // so untouched mmap pages are not faulted at launch. The 128-byte header checksum,
    // section bounds, and per-function lazy bytecode verification still run.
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
