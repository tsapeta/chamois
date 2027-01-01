#pragma once

#include <memory>

#include <cxxreact/MessageQueueThread.h>
#include <fbjni/fbjni.h>
#include <jni.h>
#include <react/runtime/JSRuntimeFactory.h>
#include <JJSRuntimeFactory.h>

namespace facebook::react {

class JChamoisInstance : public jni::HybridClass<JChamoisInstance, JJSRuntimeFactory> {
 public:
  static constexpr auto kJavaDescriptor = "Lcom/chamois/reactnative/ChamoisInstance;";

  static jni::local_ref<jhybriddata> initHybrid(jni::alias_ref<jclass> /* unused */);

  static void registerNatives();

  JChamoisInstance();

  std::unique_ptr<JSRuntime> createJSRuntime(
      std::shared_ptr<MessageQueueThread> msgQueueThread) noexcept override;

 private:
  friend HybridBase;

  std::unique_ptr<JSRuntimeFactory> factory_;
};

} // namespace facebook::react
