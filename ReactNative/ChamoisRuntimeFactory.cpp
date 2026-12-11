#include "ChamoisRuntimeFactory.h"

#include "ChamoisJSIRuntime.h"

#include <react/runtime/JSRuntimeFactory.h>

namespace {

class ChamoisRuntimeFactory final : public facebook::react::JSRuntimeFactory {
 public:
  std::unique_ptr<facebook::react::JSRuntime> createJSRuntime(
      std::shared_ptr<facebook::react::MessageQueueThread> /*msgQueueThread*/) noexcept override {
    return std::make_unique<facebook::react::JSIRuntimeHolder>(chamois::jsi::makeChamoisJSIRuntime());
  }
};

} // namespace

extern "C" void *jsrt_create_chamois_factory(void) {
  // React Native casts the pointer back to `JSRuntimeFactory *`.
  return static_cast<facebook::react::JSRuntimeFactory *>(new ChamoisRuntimeFactory());
}
