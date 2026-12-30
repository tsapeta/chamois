#ifndef CHAMOIS_JSI_RUNTIME_H
#define CHAMOIS_JSI_RUNTIME_H

#if __has_include(<CChamoisABI/ChamoisJSIBridge.h>)
#include <CChamoisABI/ChamoisJSIBridge.h>
#else
#include "ChamoisJSIBridge.h"
#endif

#ifdef __cplusplus

#include <jsi/jsi.h>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <memory>
#include <optional>
#include <string>
#include <string_view>
#include <utility>
#include <vector>

namespace chamois::jsi {

struct LazyPropertySpec {
  const char* name = nullptr;
  size_t nameLen = 0;
  uint8_t attrs = CH_LAZY_ATTR_DEFAULT;
};

using LazyPropertyResolver = std::function<facebook::jsi::Value(
    facebook::jsi::Runtime&,
    const facebook::jsi::Object&,
    const facebook::jsi::PropNameID&)>;

struct ClassOptions {
  /// Optional superclass constructor (JS class, function, or another native class).
  /// Leave nullptr for no superclass (`Object.prototype` / `Function.prototype`).
  const facebook::jsi::Object* superClass = nullptr;
  /// When true and `superClass == nullptr`, creates a `class extends null` hierarchy
  /// (`Cls.prototype`'s `[[Prototype]]` is `null`).
  bool nullPrototype = false;
  /// Formal parameter count reported by `Cls.length` (default 0).
  unsigned int paramCount = 0;
  /// When false (default, ES6 `class` semantics), invoking `Cls()` without `new` throws TypeError.
  /// When true, invoking `Cls()` without `new` calls `constructor` directly.
  bool allowCallWithoutNew = false;
};

struct PropertyDescriptor {
  enum class Kind : uint8_t {
    Value = 0,        ///< Eager data property (`value`).
    HostFunction = 1, ///< Native method (`hostFunction`, `paramCount`).
    Accessor = 2,     ///< Native getter and/or setter (`getter`, `setter`).
    Lazy = 3          ///< Deferred property resolved by the batch's `lazyResolver`.
  };

  const char* name = nullptr;
  size_t nameLen = 0;
  Kind kind = Kind::Value;
  uint8_t attrs = CH_PROP_ATTR_DEFAULT;
  unsigned int paramCount = 0;
  facebook::jsi::Value value;
  facebook::jsi::HostFunctionType hostFunction;
  facebook::jsi::HostFunctionType getter;
  facebook::jsi::HostFunctionType setter;

  static PropertyDescriptor data(
      std::string_view name,
      facebook::jsi::Value val,
      uint8_t attrs = CH_PROP_ATTR_DEFAULT) {
    PropertyDescriptor d;
    d.name = name.data();
    d.nameLen = name.size();
    d.kind = Kind::Value;
    d.attrs = attrs;
    d.value = std::move(val);
    return d;
  }

  static PropertyDescriptor method(
      std::string_view name,
      unsigned int paramCount,
      facebook::jsi::HostFunctionType fn,
      uint8_t attrs = CH_PROP_ATTR_DEFAULT) {
    PropertyDescriptor d;
    d.name = name.data();
    d.nameLen = name.size();
    d.kind = Kind::HostFunction;
    d.attrs = attrs;
    d.paramCount = paramCount;
    d.hostFunction = std::move(fn);
    return d;
  }

  static PropertyDescriptor accessor(
      std::string_view name,
      facebook::jsi::HostFunctionType get,
      facebook::jsi::HostFunctionType set = nullptr,
      uint8_t attrs = CH_PROP_ATTR_ACCESSOR_DEFAULT) {
    PropertyDescriptor d;
    d.name = name.data();
    d.nameLen = name.size();
    d.kind = Kind::Accessor;
    d.attrs = attrs;
    d.getter = std::move(get);
    d.setter = std::move(set);
    return d;
  }

  static PropertyDescriptor lazy(
      std::string_view name,
      uint8_t attrs = CH_PROP_ATTR_DEFAULT) {
    PropertyDescriptor d;
    d.name = name.data();
    d.nameLen = name.size();
    d.kind = Kind::Lazy;
    d.attrs = attrs;
    return d;
  }
};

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
  /// The NaN-boxed bits of a value of this runtime.
  virtual uint64_t chamoisValueBits(const facebook::jsi::Value& value) noexcept = 0;
  /// Define lazy properties on a normal JS object (`CH_CELL_OBJECT`).
  virtual bool defineLazyProperties(
      const facebook::jsi::Object& object,
      const LazyPropertySpec* specs,
      size_t specCount,
      LazyPropertyResolver resolver) = 0;
  /// Create a native ES6-compatible class constructor without evaluating JS source.
  virtual facebook::jsi::Function createClass(
      const facebook::jsi::PropNameID& name,
      facebook::jsi::HostFunctionType constructor,
      const ClassOptions& options) = 0;
  /// Install data properties, methods, accessors, and lazy entries onto an existing extensible
  /// plain JS object in a single batched pass.
  virtual bool defineProperties(
      const facebook::jsi::Object& object,
      PropertyDescriptor* descriptors,
      size_t count,
      LazyPropertyResolver lazyResolver = nullptr) = 0;
  /// Create a right-sized plain JS object with `prototype` and all `descriptors` installed in a
  /// single batched pass (zero intermediate JSI handles or overflow reallocations).
  virtual facebook::jsi::Object createObjectWithProperties(
      const facebook::jsi::Value& prototype,
      PropertyDescriptor* descriptors,
      size_t count,
      LazyPropertyResolver lazyResolver = nullptr) = 0;
};

/// Cast `runtime` to `IChamoisRuntime` when it is a Chamois runtime, or return `nullptr` for
/// any other JSI runtime (such as Hermes). Header-only with zero extra linker symbols.
inline IChamoisRuntime* asChamoisRuntime(facebook::jsi::IRuntime& runtime) noexcept {
  return static_cast<IChamoisRuntime*>(
      runtime.castInterface(IChamoisRuntime::uuid));
}

/// Define lazy properties on any normal `jsi::Object` (including prototypes and subclass instances).
/// Unlike a `HostObject`, the target remains a normal JS object that supports prototype
/// inheritance, `NativeState`, and full PIC / JIT / AOT speed once each property materializes.
/// Returns `false` when `runtime` is not a Chamois runtime or `object` is not an extensible plain
/// JS object.
inline bool defineLazyProperties(
    facebook::jsi::IRuntime& runtime,
    const facebook::jsi::Object& object,
    const LazyPropertySpec* specs,
    size_t specCount,
    LazyPropertyResolver resolver) {
  auto* chamois = asChamoisRuntime(runtime);
  if (chamois == nullptr) {
    return false;
  }
  return chamois->defineLazyProperties(
      object, specs, specCount, std::move(resolver));
}

/// Create a native ES6-compatible class constructor on a Chamois runtime without `eval()`.
/// Instances constructed with `new` (including `class Sub extends Cls` and `Reflect.construct`)
/// are normal JS objects (`CH_CELL_OBJECT`) with `newTarget.prototype` (or `Cls.prototype`),
/// supporting `NativeState`, lazy properties, and inline PICs.
/// Returns `std::nullopt` when `runtime` is not a Chamois runtime so callers can fall back to a
/// JS factory on other engines.
inline std::optional<facebook::jsi::Function> createClass(
    facebook::jsi::IRuntime& runtime,
    const facebook::jsi::PropNameID& name,
    facebook::jsi::HostFunctionType constructor,
    const ClassOptions& options = {}) {
  auto* chamois = asChamoisRuntime(runtime);
  if (chamois == nullptr) {
    return std::nullopt;
  }
  return chamois->createClass(name, std::move(constructor), options);
}

/// Install a batch of data properties, methods, accessors, and lazy entries onto an existing
/// extensible plain `jsi::Object` in one call. Returns `false` when `runtime` is not a Chamois
/// runtime or `object` is not an extensible plain JS object.
inline bool defineProperties(
    facebook::jsi::IRuntime& runtime,
    const facebook::jsi::Object& object,
    PropertyDescriptor* descriptors,
    size_t count,
    LazyPropertyResolver lazyResolver = nullptr) {
  auto* chamois = asChamoisRuntime(runtime);
  if (chamois == nullptr) {
    return false;
  }
  return chamois->defineProperties(
      object, descriptors, count, std::move(lazyResolver));
}

/// Create a right-sized plain `jsi::Object` with `prototype` (`undefined` -> `Object.prototype`,
/// `null` -> null prototype, or any object/function) and all `descriptors` installed in one call.
/// Returns `std::nullopt` when `runtime` is not a Chamois runtime so callers can fall back cleanly.
inline std::optional<facebook::jsi::Object> createObjectWithProperties(
    facebook::jsi::IRuntime& runtime,
    const facebook::jsi::Value& prototype,
    PropertyDescriptor* descriptors,
    size_t count,
    LazyPropertyResolver lazyResolver = nullptr) {
  auto* chamois = asChamoisRuntime(runtime);
  if (chamois == nullptr) {
    return std::nullopt;
  }
  return chamois->createObjectWithProperties(
      prototype, descriptors, count, std::move(lazyResolver));
}

/// Reusable C++ staging builder for batched Chamois property installation.
///
/// Property names passed as `std::string_view` are copied into a contiguous internal UTF-8 buffer
/// and resolved immediately before invoking `IChamoisRuntime`, so caller strings do not need to
/// outlive the `add*` call. Applying a batch on a Chamois runtime consumes its staged callbacks
/// (single-use once applied).
///
/// Implemented inline via `IChamoisRuntime` virtual calls (zero extra linker symbols).
class PropertyBatch final {
 public:
  explicit PropertyBatch(size_t capacity = 0) {
    if (capacity > 0) {
      descriptors_.reserve(capacity);
      nameOffsets_.reserve(capacity);
      nameBuffer_.reserve(capacity * 16);
    }
  }

  ~PropertyBatch() = default;

  PropertyBatch(const PropertyBatch&) = delete;
  PropertyBatch& operator=(const PropertyBatch&) = delete;

  PropertyBatch(PropertyBatch&& other) noexcept
      : descriptors_(std::move(other.descriptors_)),
        nameOffsets_(std::move(other.nameOffsets_)),
        nameBuffer_(std::move(other.nameBuffer_)),
        hasEager_(std::exchange(other.hasEager_, false)),
        hasLazy_(std::exchange(other.hasLazy_, false)) {}

  PropertyBatch& operator=(PropertyBatch&& other) noexcept {
    if (this != &other) {
      descriptors_ = std::move(other.descriptors_);
      nameOffsets_ = std::move(other.nameOffsets_);
      nameBuffer_ = std::move(other.nameBuffer_);
      hasEager_ = std::exchange(other.hasEager_, false);
      hasLazy_ = std::exchange(other.hasLazy_, false);
    }
    return *this;
  }

  PropertyBatch& addValue(
      std::string_view name,
      facebook::jsi::Value value,
      uint8_t attrs = CH_PROP_ATTR_DEFAULT) {
    hasEager_ = true;
    auto& d = appendEntry(name, PropertyDescriptor::Kind::Value, attrs);
    d.value = std::move(value);
    return *this;
  }

  PropertyBatch& addHostFunction(
      std::string_view name,
      unsigned int paramCount,
      facebook::jsi::HostFunctionType fn,
      uint8_t attrs = CH_PROP_ATTR_DEFAULT) {
    hasEager_ = true;
    auto& d = appendEntry(name, PropertyDescriptor::Kind::HostFunction, attrs);
    d.paramCount = paramCount;
    d.hostFunction = std::move(fn);
    return *this;
  }

  PropertyBatch& addAccessor(
      std::string_view name,
      facebook::jsi::HostFunctionType getter,
      facebook::jsi::HostFunctionType setter = nullptr,
      uint8_t attrs = CH_PROP_ATTR_ACCESSOR_DEFAULT) {
    hasEager_ = true;
    auto& d = appendEntry(name, PropertyDescriptor::Kind::Accessor, attrs);
    d.getter = std::move(getter);
    d.setter = std::move(setter);
    return *this;
  }

  PropertyBatch& addLazy(
      std::string_view name,
      uint8_t attrs = CH_PROP_ATTR_DEFAULT) {
    hasLazy_ = true;
    (void)appendEntry(name, PropertyDescriptor::Kind::Lazy, attrs);
    return *this;
  }

  bool empty() const noexcept {
    return descriptors_.empty();
  }

  size_t size() const noexcept {
    return descriptors_.size();
  }

  bool hasLazy() const noexcept {
    return hasLazy_;
  }

  /// Install all staged properties onto an existing extensible plain `jsi::Object`.
  ///
  /// Returns `false` when `runtime` is not a Chamois runtime or `object` is not an extensible
  /// plain JS object. Returns `true` without mutating `object` when the batch is empty on a
  /// Chamois runtime. When every staged entry is lazy, routes directly to `defineLazyProperties`
  /// (using a stack buffer for up to 32 entries); otherwise calls `defineProperties`.
  bool defineOn(
      facebook::jsi::IRuntime& runtime,
      const facebook::jsi::Object& object,
      LazyPropertyResolver lazyResolver = nullptr) {
    auto* chamois = asChamoisRuntime(runtime);
    if (chamois == nullptr) {
      return false;
    }
    if (descriptors_.empty()) {
      return true;
    }
    resolveNamePointers();
    if (!hasEager_) {
      if (!lazyResolver) {
        throw facebook::jsi::JSINativeException(
            "Lazy property descriptors require a LazyPropertyResolver");
      }
      constexpr size_t kInlineSpecs = 32;
      LazyPropertySpec stackSpecs[kInlineSpecs];
      std::vector<LazyPropertySpec> heapSpecs;
      const size_t n = descriptors_.size();
      LazyPropertySpec* specs = stackSpecs;
      if (n > kInlineSpecs) {
        heapSpecs.resize(n);
        specs = heapSpecs.data();
      }
      for (size_t i = 0; i < n; ++i) {
        specs[i].name = descriptors_[i].name;
        specs[i].nameLen = descriptors_[i].nameLen;
        specs[i].attrs = descriptors_[i].attrs;
      }
      return chamois->defineLazyProperties(
          object, specs, n, std::move(lazyResolver));
    }
    return chamois->defineProperties(
        object,
        descriptors_.data(),
        descriptors_.size(),
        std::move(lazyResolver));
  }

  /// Create a right-sized plain `jsi::Object` with `prototype` (`undefined` -> `Object.prototype`,
  /// `null` -> null prototype, or any object/function) and all staged properties installed in one
  /// pass. Returns `std::nullopt` when `runtime` is not a Chamois runtime.
  std::optional<facebook::jsi::Object> createObject(
      facebook::jsi::IRuntime& runtime,
      const facebook::jsi::Value& prototype = facebook::jsi::Value::undefined(),
      LazyPropertyResolver lazyResolver = nullptr) {
    auto* chamois = asChamoisRuntime(runtime);
    if (chamois == nullptr) {
      return std::nullopt;
    }
    resolveNamePointers();
    return chamois->createObjectWithProperties(
        prototype,
        descriptors_.empty() ? nullptr : descriptors_.data(),
        descriptors_.size(),
        std::move(lazyResolver));
  }

 private:
  PropertyDescriptor& appendEntry(
      std::string_view name,
      PropertyDescriptor::Kind kind,
      uint8_t attrs) {
    const size_t offset = nameBuffer_.size();
    if (!name.empty()) {
      nameBuffer_.append(name.data(), name.size());
    }
    nameOffsets_.push_back(offset);
    auto& d = descriptors_.emplace_back();
    d.nameLen = name.size();
    d.kind = kind;
    d.attrs = attrs;
    return d;
  }

  void resolveNamePointers() noexcept {
    const char* base = nameBuffer_.data();
    const size_t n = descriptors_.size();
    for (size_t i = 0; i < n; ++i) {
      descriptors_[i].name = base + nameOffsets_[i];
    }
  }

  std::vector<PropertyDescriptor> descriptors_;
  std::vector<size_t> nameOffsets_;
  std::string nameBuffer_;
  bool hasEager_ = false;
  bool hasLazy_ = false;
};

/// Create a Chamois runtime implementing React Native 0.86+ `facebook::jsi::Runtime`.
std::unique_ptr<facebook::jsi::Runtime> makeChamoisJSIRuntime(
    const ChJsiRuntimeConfig& config = ChJsiRuntimeConfig{});

/// JS thread. Makes a JS function `enablePromiseRejectionTracker(options)`, which reports promises that are
/// rejected without a handler. The options are those of the same function in Hermes: `onReject` and
/// `onHandle` (at once), or `onUnhandled`, `onHandled`, `allRejections`, and `whitelist` (with timers of the
/// global `setTimeout`). A new call of the function replaces the options. Returns nullopt when `runtime` is
/// not a Chamois runtime.
std::optional<facebook::jsi::Function> makePromiseRejectionTracker(facebook::jsi::Runtime& runtime);

/// One client (one debugger frontend) of the debugger session of a Chamois runtime. The session
/// speaks the Chrome DevTools Protocol (domains Runtime, Debugger, Profiler, HeapProfiler).
///
/// Line breakpoints and statement steps need a runtime that was made with
/// `ChJsiRuntimeConfig::debugStatements = 1`, and JavaScript source (not a `.chbc` file).
///
/// Threads: `connect`, `dispatch`, `exportState`, and `disconnect` are safe on all threads while
/// the runtime is alive. After `dispatch`, make the JS thread call `drainInspector`. The session
/// calls `send` on the JS thread. A call of `send` that started before `disconnect` can end after
/// it; no call starts after `disconnect` returns.
class InspectorClient {
 public:
  using SendFn = std::function<void(std::string_view messageJson)>;

  struct Options {
    /// The description of the execution context that the client sees.
    int32_t executionContextId = 0;
    std::string executionContextName;
    std::string executionContextOrigin;
    /// The client had these domains enabled on an earlier runtime (a reload): the session
    /// enables them again and sends their events, with no response message.
    bool enableRuntimeDomain = false;
    bool enableDebuggerDomain = false;
    /// The result of `exportState` of a client of an earlier runtime (breakpoints), or empty.
    std::string importedState;
  };

  /// Returns nullptr when `runtime` is not a Chamois runtime.
  static std::unique_ptr<InspectorClient> connect(
      facebook::jsi::Runtime& runtime, const Options& options, SendFn send);

  /// True when the session answers the CDP method (a host with more agents gives the other
  /// methods to them).
  static bool handles(std::string_view method) noexcept;

  /// Queues one CDP request. Returns false when the text is not a CDP request.
  bool dispatch(std::string_view requestJson);

  /// The state of the session (the breakpoints) for `Options::importedState`.
  std::string exportState();

  void disconnect() noexcept;

  ~InspectorClient();
  InspectorClient(const InspectorClient&) = delete;
  InspectorClient& operator=(const InspectorClient&) = delete;

 private:
  explicit InspectorClient(void* client) : client_(client) {}
  void* client_;
};

/// JS thread. Runs the queued requests of all debugger clients of the runtime. Does not block.
/// Does nothing when `runtime` is not a Chamois runtime or has no debugger client.
void drainInspector(facebook::jsi::Runtime& runtime);

/// JS thread. Reports one console call to the debugger clients of the runtime. `type` is a CDP
/// console type ("log", "warning", "error", "info", "debug", ...). `timestampMs` 0 means now.
void addInspectorConsoleMessage(
    facebook::jsi::Runtime& runtime,
    const char* type,
    const facebook::jsi::Value* args,
    size_t count,
    double timestampMs = 0);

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
