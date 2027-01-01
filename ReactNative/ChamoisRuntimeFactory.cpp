#include "ChamoisRuntimeFactory.h"

#include "ChamoisJSIRuntime.h"

#include <jsi/instrumentation.h>
#include <jsinspector-modern/FallbackRuntimeTargetDelegate.h>
#include <jsinspector-modern/InspectorFlags.h>
#include <jsinspector-modern/ReactCdp.h>
#include <react/runtime/JSRuntimeFactory.h>

#include <memory>
#include <optional>
#include <string>
#include <utility>

// The debugger of the engine is in the app only when React Native has its debugger too: in debug builds, as with Hermes.
// Without a reference from this file, the linker removes the debugger session of the engine from the app. A release build
// with the debugger needs CHAMOIS_ENABLE_DEBUGGER=1.
// @ref LLP 0008#size-of-the-library -- what the debugger adds to an app
#if !defined(CHAMOIS_ENABLE_DEBUGGER)
#if defined(DEBUG) || defined(REACT_NATIVE_DEBUGGER_ENABLED)
#define CHAMOIS_ENABLE_DEBUGGER 1
#else
#define CHAMOIS_ENABLE_DEBUGGER 0
#endif
#endif

namespace {

using namespace facebook;
using namespace facebook::react;
using namespace facebook::react::jsinspector_modern;

#if CHAMOIS_ENABLE_DEBUGGER

/// The breakpoints of a debugger frontend, kept across a reload of the React Native instance.
class ChamoisExportedState final : public RuntimeAgentDelegate::ExportedState {
 public:
  explicit ChamoisExportedState(std::string state) : state(std::move(state)) {}
  std::string state;
};

/// Connects one debugger frontend to the debugger session of the Chamois runtime.
class ChamoisRuntimeAgentDelegate final : public RuntimeAgentDelegate {
 public:
  ChamoisRuntimeAgentDelegate(
      jsi::Runtime &runtime,
      FrontendChannel frontendChannel,
      const SessionState &sessionState,
      std::unique_ptr<RuntimeAgentDelegate::ExportedState> previouslyExportedState,
      const ExecutionContextDescription &executionContextDescription,
      RuntimeExecutor runtimeExecutor)
      : runtimeExecutor_(std::move(runtimeExecutor)) {
    chamois::jsi::InspectorClient::Options options;
    options.executionContextId = executionContextDescription.id;
    options.executionContextName = executionContextDescription.name;
    options.executionContextOrigin = executionContextDescription.origin;
    // After a reload, the frontend does not enable its domains again.
    options.enableRuntimeDomain = sessionState.isRuntimeDomainEnabled;
    options.enableDebuggerDomain = sessionState.isDebuggerDomainEnabled;
    if (auto *previous = dynamic_cast<ChamoisExportedState *>(previouslyExportedState.get())) {
      options.importedState = previous->state;
    }
    // The frontend channel is safe on all threads. The session calls it on the JS thread.
    client_ = chamois::jsi::InspectorClient::connect(runtime, options, std::move(frontendChannel));
    scheduleDrain();
  }

  bool handleRequest(const cdp::PreparsedRequest &req) override {
    if (!client_ || !chamois::jsi::InspectorClient::handles(req.method)) {
      // A different agent answers, or the host reports that the method is not known.
      return false;
    }
    if (!client_->dispatch(req.toJson())) {
      return false;
    }
    // A runtime that is paused at a breakpoint runs the request without this task.
    scheduleDrain();
    return true;
  }

  std::unique_ptr<RuntimeAgentDelegate::ExportedState> getExportedState() override {
    return std::make_unique<ChamoisExportedState>(client_ ? client_->exportState() : std::string());
  }

 private:
  void scheduleDrain() {
    runtimeExecutor_([](jsi::Runtime &runtime) { chamois::jsi::drainInspector(runtime); });
  }

  RuntimeExecutor runtimeExecutor_;
  std::unique_ptr<chamois::jsi::InspectorClient> client_;
};

const char *consoleTypeName(ConsoleAPIType type) {
  switch (type) {
    case ConsoleAPIType::kLog:
      return "log";
    case ConsoleAPIType::kDebug:
      return "debug";
    case ConsoleAPIType::kInfo:
      return "info";
    case ConsoleAPIType::kError:
      return "error";
    case ConsoleAPIType::kWarning:
      return "warning";
    case ConsoleAPIType::kDir:
      return "dir";
    case ConsoleAPIType::kDirXML:
      return "dirxml";
    case ConsoleAPIType::kTable:
      return "table";
    case ConsoleAPIType::kTrace:
      return "trace";
    case ConsoleAPIType::kStartGroup:
      return "startGroup";
    case ConsoleAPIType::kStartGroupCollapsed:
      return "startGroupCollapsed";
    case ConsoleAPIType::kEndGroup:
      return "endGroup";
    case ConsoleAPIType::kClear:
      return "clear";
    case ConsoleAPIType::kAssert:
      return "assert";
    case ConsoleAPIType::kTimeEnd:
      return "timeEnd";
    case ConsoleAPIType::kCount:
      return "count";
  }
  return "log";
}

/// Gives React Native's debugger (Chrome DevTools Protocol) access to a Chamois runtime.
class ChamoisRuntimeTargetDelegate final : public RuntimeTargetDelegate {
 public:
  explicit ChamoisRuntimeTargetDelegate(jsi::Runtime &runtime) : runtime_(runtime) {}

  std::unique_ptr<RuntimeAgentDelegate> createAgentDelegate(
      FrontendChannel channel,
      SessionState &sessionState,
      std::unique_ptr<RuntimeAgentDelegate::ExportedState> previouslyExportedState,
      const ExecutionContextDescription &executionContextDescription,
      RuntimeExecutor runtimeExecutor) override {
    return std::make_unique<ChamoisRuntimeAgentDelegate>(
        runtime_,
        std::move(channel),
        sessionState,
        std::move(previouslyExportedState),
        executionContextDescription,
        std::move(runtimeExecutor));
  }

  void addConsoleMessage(jsi::Runtime &runtime, ConsoleMessage message) override {
    // The session reads the JS call stack now, so `message.stackTrace` is not necessary.
    chamois::jsi::addInspectorConsoleMessage(
        runtime, consoleTypeName(message.type), message.args.data(), message.args.size(), message.timestamp);
  }

  bool supportsConsole() const override {
    return true;
  }

  std::unique_ptr<StackTrace> captureStackTrace(jsi::Runtime & /*runtime*/, size_t /*framesToSkip*/) override {
    return std::make_unique<StackTrace>();
  }

  // The CPU profile of the session comes from the CDP `Profiler` domain. React Native's
  // performance trace gets no samples from Chamois.
  void enableSamplingProfiler() override {}

  void disableSamplingProfiler() override {}

  tracing::RuntimeSamplingProfile collectSamplingProfile() override {
    return tracing::RuntimeSamplingProfile("Chamois", 0, {}, nullptr);
  }

  std::optional<folly::dynamic> serializeStackTrace(const StackTrace & /*stackTrace*/) override {
    return std::nullopt;
  }

 private:
  jsi::Runtime &runtime_;
};

#else

/// Without the debugger of the engine: the delegate of React Native for engines that have no debugger.
class ChamoisRuntimeTargetDelegate final : public FallbackRuntimeTargetDelegate {
 public:
  explicit ChamoisRuntimeTargetDelegate(jsi::Runtime & /*runtime*/) : FallbackRuntimeTargetDelegate("Chamois") {}
};

#endif // CHAMOIS_ENABLE_DEBUGGER

class ChamoisJSRuntime final : public JSRuntime {
 public:
  explicit ChamoisJSRuntime(std::unique_ptr<jsi::Runtime> runtime) : runtime_(std::move(runtime)) {}

  jsi::Runtime &getRuntime() noexcept override {
    return *runtime_;
  }

  RuntimeTargetDelegate &getRuntimeTargetDelegate() override {
    if (!targetDelegate_) {
      targetDelegate_.emplace(*runtime_);
    }
    return *targetDelegate_;
  }

 private:
  // The delegate has a reference to the runtime, so the runtime is destroyed last.
  std::unique_ptr<jsi::Runtime> runtime_;
  std::optional<ChamoisRuntimeTargetDelegate> targetDelegate_;
};

class ChamoisRuntimeFactory final : public JSRuntimeFactory {
 public:
  std::unique_ptr<JSRuntime> createJSRuntime(
      std::shared_ptr<MessageQueueThread> /*msgQueueThread*/) noexcept override {
    ChJsiRuntimeConfig config{};
    // The first GC runs after 16 MB of new cells, so that most apps show their first screen before it.
    // Then the nursery drops to 2 MB (and stays capped at 2 MB for sub-millisecond 120 Hz frame pauses
    // and frequent incremental GC slices), while the other pages go back to the OS.
    config.nurseryBytes = 2 * 1024 * 1024;
    config.maxNurseryBytes = 2 * 1024 * 1024;
    config.launchNurseryBytes = 16 * 1024 * 1024;
    config.oldSemiSpaceBytes = 16 * 1024 * 1024;
#ifndef DEBUG
    // Match Hermes's Release behavior: trust code-signed app bundles to skip full-file
    // checksum verification, per-function bytecode/const rescans, and eager atom interning.
    config.skipBytecodeChecksum = 1;
#endif
#if CHAMOIS_ENABLE_DEBUGGER
    // With the React Native debugger enabled, JavaScript source gets a debugger marker at each
    // statement, for line breakpoints and statement steps. The markers make interpreted code
    // slower, so builds without the debugger do not have them.
    if (InspectorFlags::getInstance().getFuseboxEnabled()) {
      config.debugStatements = 1;
    }
#endif
    auto runtime = chamois::jsi::makeChamoisJSIRuntime(config);
    // React Native adds this name to its error reports, as with Hermes.
    runtime->global()
        .getPropertyAsObject(*runtime, "Error")
        .getPropertyAsObject(*runtime, "prototype")
        .setProperty(*runtime, "jsEngine", "chamois");
    // Hermes has this function in React Native apps too, and libraries call it in their tests.
    runtime->global().setProperty(
        *runtime,
        "gc",
        jsi::Function::createFromHostFunction(
            *runtime,
            jsi::PropNameID::forAscii(*runtime, "gc"),
            0,
            [](jsi::Runtime &rt, const jsi::Value & /*thisVal*/, const jsi::Value * /*args*/, size_t /*count*/) {
              rt.instrumentation().collectGarbage("gc()");
              return jsi::Value::undefined();
            }));
    // React Native then uses the native Promise (polyfillPromise.js), and not its polyfill.
    // @ref LLP 0008#promises-in-react-native -- the drain of the microtasks makes this correct
    jsi::Object nativePromise(*runtime);
    if (auto tracker = chamois::jsi::makePromiseRejectionTracker(*runtime)) {
      nativePromise.setProperty(*runtime, "enablePromiseRejectionTracker", std::move(*tracker));
    }
    runtime->global().setProperty(*runtime, "RN$NativePromise", nativePromise);
    return std::make_unique<ChamoisJSRuntime>(std::move(runtime));
  }
};

} // namespace

extern "C" void *jsrt_create_chamois_factory(void) {
  // React Native casts the pointer back to `JSRuntimeFactory *`.
  return static_cast<JSRuntimeFactory *>(new ChamoisRuntimeFactory());
}
