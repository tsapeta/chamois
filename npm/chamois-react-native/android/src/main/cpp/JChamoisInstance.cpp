#include "JChamoisInstance.h"

#include "ChamoisRuntimeFactory.h"

namespace facebook::react {

JChamoisInstance::JChamoisInstance()
    : factory_(static_cast<JSRuntimeFactory *>(jsrt_create_chamois_factory())) {}

jni::local_ref<JChamoisInstance::jhybriddata> JChamoisInstance::initHybrid(
    jni::alias_ref<jclass> /* unused */) {
  return makeCxxInstance();
}

void JChamoisInstance::registerNatives() {
  registerHybrid({
      makeNativeMethod("initHybrid", JChamoisInstance::initHybrid),
  });
}

std::unique_ptr<JSRuntime> JChamoisInstance::createJSRuntime(
    std::shared_ptr<MessageQueueThread> msgQueueThread) noexcept {
  return factory_->createJSRuntime(std::move(msgQueueThread));
}

} // namespace facebook::react
