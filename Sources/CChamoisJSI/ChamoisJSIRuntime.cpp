#include "ChamoisJSIRuntime.h"

#include <jsi/instrumentation.h>
#include <jsi/jsi.h>

#include <algorithm>
#include <array>
#include <atomic>
#include <cassert>
#include <cmath>
#include <cstring>
#include <limits>
#include <memory>
#include <mutex>
#include <os/lock.h>
#include <stdexcept>
#include <string>
#include <unordered_map>
#include <utility>
#include <vector>

namespace chamois::jsi {

namespace fjsi = facebook::jsi;

namespace {

constexpr uint32_t kHandleChunkSize = 1024;
constexpr uint32_t kMaxJsErrorDepth = 4;

// FNV-1a 32-bit hash matching ChamoisCore/JSValue.swift and DispatchABI.h.
inline uint32_t chamoisFnv1a32(const uint8_t* data, size_t len) noexcept {
  uint32_t h = 2166136261u;
  for (size_t i = 0; i < len; ++i) {
    h ^= static_cast<uint32_t>(data[i]);
    h *= 16777619u;
  }
  return h;
}

// Decode WTF-8 bytes into UTF-16 code units (preserving lone surrogates).
inline std::u16string decodeWtf8ToUtf16(const uint8_t* data, size_t len) {
  std::u16string out;
  out.reserve(len);
  size_t i = 0;
  while (i < len) {
    uint8_t b0 = data[i];
    if (b0 < 0x80) {
      out.push_back(static_cast<char16_t>(b0));
      i += 1;
    } else if ((b0 & 0xE0) == 0xC0 && i + 1 < len) {
      uint32_t cp = (static_cast<uint32_t>(b0 & 0x1F) << 6) |
          static_cast<uint32_t>(data[i + 1] & 0x3F);
      out.push_back(static_cast<char16_t>(cp));
      i += 2;
    } else if ((b0 & 0xF0) == 0xE0 && i + 2 < len) {
      uint32_t cp = (static_cast<uint32_t>(b0 & 0x0F) << 12) |
          (static_cast<uint32_t>(data[i + 1] & 0x3F) << 6) |
          static_cast<uint32_t>(data[i + 2] & 0x3F);
      out.push_back(static_cast<char16_t>(cp));
      i += 3;
    } else if ((b0 & 0xF8) == 0xF0 && i + 3 < len) {
      uint32_t cp = (static_cast<uint32_t>(b0 & 0x07) << 18) |
          (static_cast<uint32_t>(data[i + 1] & 0x3F) << 12) |
          (static_cast<uint32_t>(data[i + 2] & 0x3F) << 6) |
          static_cast<uint32_t>(data[i + 3] & 0x3F);
      if (cp >= 0x10000 && cp <= 0x10FFFF) {
        uint32_t v = cp - 0x10000;
        out.push_back(static_cast<char16_t>(0xD800 + (v >> 10)));
        out.push_back(static_cast<char16_t>(0xDC00 + (v & 0x3FF)));
      } else {
        out.push_back(static_cast<char16_t>(0xFFFD));
      }
      i += 4;
    } else {
      out.push_back(static_cast<char16_t>(0xFFFD));
      i += 1;
    }
  }
  return out;
}

// Compute UTF-16 code unit count directly from WTF-8 bytes.
inline size_t wtf8Utf16Length(const uint8_t* data, size_t len) noexcept {
  size_t units = 0;
  size_t i = 0;
  while (i < len) {
    uint8_t b0 = data[i];
    if (b0 < 0x80) {
      units += 1;
      i += 1;
    } else if ((b0 & 0xE0) == 0xC0 && i + 1 < len) {
      units += 1;
      i += 2;
    } else if ((b0 & 0xF0) == 0xE0 && i + 2 < len) {
      units += 1;
      i += 3;
    } else if ((b0 & 0xF8) == 0xF0 && i + 3 < len) {
      uint32_t cp = (static_cast<uint32_t>(b0 & 0x07) << 18) |
          (static_cast<uint32_t>(data[i + 1] & 0x3F) << 12) |
          (static_cast<uint32_t>(data[i + 2] & 0x3F) << 6) |
          static_cast<uint32_t>(data[i + 3] & 0x3F);
      units += (cp >= 0x10000 && cp <= 0x10FFFF) ? 2 : 1;
      i += 4;
    } else {
      units += 1;
      i += 1;
    }
  }
  return units;
}

inline bool readStringSpan(
    const uint8_t* cage,
    uint64_t strRaw,
    const uint8_t*& outPtr,
    size_t& outLen,
    bool& outAscii) noexcept {
  if (!ch_is_string(strRaw)) {
    return false;
  }
  uint32_t off = ch_as_ptr(strRaw);
  if (off == 0) {
    return false;
  }
  ChCellHeader hdr;
  std::memcpy(&hdr, cage + off, sizeof(hdr));
  outLen = hdr.extra;
  outAscii = (hdr.flags & CH_FLAG_ASCII) != 0;
  if (hdr.kind == CH_CELL_STRING_INLINE) {
    outPtr = cage + off + sizeof(ChStringInlineCell);
    return true;
  }
  if (hdr.kind == CH_CELL_STRING_EXT) {
    ChStringExternalCell ext;
    std::memcpy(&ext, cage + off, sizeof(ext));
    outPtr = ext.ptr;
    return true;
  }
  return false;
}

enum class HandleKind : uint8_t {
  Free = 0,
  Value = 1,
  PropNameID = 2,
  WeakObject = 3,
};

class ChJsiHandlePool;

struct ChJsiHandle final : fjsi::Runtime::PointerValue {
  ChJsiHandlePool* pool = nullptr;
  uint64_t raw = CH_ETAG_UNDEFINED;
  std::atomic<uint32_t> refCount{0};
  uint32_t slotIndex = 0;
  HandleKind kind = HandleKind::Free;

  void invalidate() noexcept override;
};

class ChJsiHandlePool {
 public:
  ChJsiHandlePool(const ChJsiBridgeOps* ops, void* swiftVm) noexcept
      : ops_(ops), swiftVm_(swiftVm) {
    lock_ = OS_UNFAIR_LOCK_INIT;
  }

  void setShuttingDown(bool v) noexcept {
    shuttingDown_.store(v, std::memory_order_release);
  }

  ChJsiHandle* allocValue(uint64_t rawVal) {
    return allocSlot(HandleKind::Value, rawVal);
  }

  ChJsiHandle* allocPropNameID(uint32_t atomId) {
    return allocSlot(HandleKind::PropNameID, static_cast<uint64_t>(atomId));
  }

  ChJsiHandle* allocWeakObject(uint64_t packedHandle) {
    return allocSlot(HandleKind::WeakObject, packedHandle);
  }

  static fjsi::Runtime::PointerValue* clone(
      const fjsi::Runtime::PointerValue* pv) noexcept {
    auto* h = const_cast<ChJsiHandle*>(static_cast<const ChJsiHandle*>(pv));
    h->refCount.fetch_add(1, std::memory_order_relaxed);
    return h;
  }

  void releaseSlot(ChJsiHandle* h) noexcept {
    uint64_t weakToRelease = 0;
    bool isWeak = false;
    {
      os_unfair_lock_lock(&lock_);
      if (h->kind == HandleKind::WeakObject &&
          !shuttingDown_.load(std::memory_order_acquire)) {
        weakToRelease = h->raw;
        isWeak = true;
      }
      h->kind = HandleKind::Free;
      h->raw = CH_ETAG_UNDEFINED;
      freeList_.push_back(h->slotIndex);
      os_unfair_lock_unlock(&lock_);
    }
    if (isWeak && ops_ && ops_->releaseWeakObject && swiftVm_) {
      ops_->releaseWeakObject(swiftVm_, weakToRelease);
    }
  }

  static void visitCallback(
      void* poolPtr,
      void* ctx,
      ChJsiRootSlotVisitFn visitSlot) noexcept {
    auto* self = static_cast<ChJsiHandlePool*>(poolPtr);
    os_unfair_lock_lock(&self->lock_);
    for (auto& chunk : self->chunks_) {
      for (uint32_t i = 0; i < kHandleChunkSize; ++i) {
        ChJsiHandle& h = (*chunk)[i];
        if (h.kind == HandleKind::Value &&
            h.refCount.load(std::memory_order_acquire) > 0) {
          visitSlot(ctx, &h.raw);
        }
      }
    }
    os_unfair_lock_unlock(&self->lock_);
  }

 private:
  using Chunk = std::array<ChJsiHandle, kHandleChunkSize>;

  ChJsiHandle* allocSlot(HandleKind kind, uint64_t rawVal) {
    os_unfair_lock_lock(&lock_);
    if (freeList_.empty()) {
      uint32_t base = static_cast<uint32_t>(chunks_.size()) * kHandleChunkSize;
      auto chunk = std::make_unique<Chunk>();
      freeList_.reserve(freeList_.size() + kHandleChunkSize);
      for (uint32_t i = kHandleChunkSize; i > 0; --i) {
        uint32_t localIdx = i - 1;
        ChJsiHandle& slot = (*chunk)[localIdx];
        slot.pool = this;
        slot.raw = CH_ETAG_UNDEFINED;
        slot.refCount.store(0, std::memory_order_relaxed);
        slot.slotIndex = base + localIdx;
        slot.kind = HandleKind::Free;
        freeList_.push_back(base + localIdx);
      }
      chunks_.push_back(std::move(chunk));
    }
    uint32_t idx = freeList_.back();
    freeList_.pop_back();
    ChJsiHandle* slot =
        &(*chunks_[idx / kHandleChunkSize])[idx % kHandleChunkSize];
    slot->raw = rawVal;
    slot->kind = kind;
    slot->refCount.store(1, std::memory_order_release);
    os_unfair_lock_unlock(&lock_);
    return slot;
  }

  const ChJsiBridgeOps* ops_;
  void* swiftVm_;
  std::atomic<bool> shuttingDown_{false};
  os_unfair_lock lock_;
  std::vector<std::unique_ptr<Chunk>> chunks_;
  std::vector<uint32_t> freeList_;
};

void ChJsiHandle::invalidate() noexcept {
  if (refCount.fetch_sub(1, std::memory_order_acq_rel) == 1) {
    pool->releaseSlot(this);
  }
}

class ChamoisPreparedJavaScript final : public fjsi::PreparedJavaScript {
 public:
  ChamoisPreparedJavaScript(
      void* prepared,
      void (*freeFn)(void*)) noexcept
      : prepared_(prepared), freeFn_(freeFn) {}

  ~ChamoisPreparedJavaScript() override {
    if (prepared_ && freeFn_) {
      freeFn_(prepared_);
      prepared_ = nullptr;
    }
  }

  void* prepared() const noexcept {
    return prepared_;
  }

 private:
  void* prepared_;
  void (*freeFn_)(void*);
};

class ChamoisJSIRuntime;

struct HostObjectBox {
  ChamoisJSIRuntime* rt;
  std::shared_ptr<fjsi::HostObject> ho;
};

struct HostFunctionBox {
  ChamoisJSIRuntime* rt;
  fjsi::HostFunctionType fn;
};

struct NativeStateBox {
  std::shared_ptr<fjsi::NativeState> state;
};

struct MutableBufferBox {
  std::shared_ptr<fjsi::MutableBuffer> buffer;
};

class ChamoisInstrumentation final : public fjsi::Instrumentation {
 public:
  ChamoisInstrumentation(const ChJsiBridgeOps* ops, void* swiftVm) noexcept
      : ops_(ops), swiftVm_(swiftVm) {}

  std::string getRecordedGCStats() override {
    return "";
  }

  std::unordered_map<std::string, int64_t> getHeapInfo(
      bool /*includeExpensive*/) override {
    ChJsiHeapInfo info{};
    if (ops_ && ops_->getHeapInfo && swiftVm_) {
      ops_->getHeapInfo(swiftVm_, &info);
    }
    return {
        {"chamois_nurseryUsedBytes", info.nurseryUsedBytes},
        {"chamois_nurseryCapacityBytes", info.nurseryCapacityBytes},
        {"chamois_oldUsedBytes", info.oldUsedBytes},
        {"chamois_oldCapacityBytes", info.oldCapacityBytes},
        {"chamois_externalBytes", info.externalBytes},
        {"chamois_minorGcCount", info.minorGcCount},
        {"chamois_majorGcCount", info.majorGcCount},
        {"chamois_allocatedBytes", info.nurseryUsedBytes + info.oldUsedBytes},
    };
  }

  void collectGarbage(std::string /*cause*/) override {
    if (ops_ && ops_->collectMajor && swiftVm_) {
      ops_->collectMajor(swiftVm_);
    }
  }

  void startTrackingHeapObjectStackTraces(
      std::function<void(
          uint64_t,
          std::chrono::microseconds,
          std::vector<HeapStatsUpdate>)>) override {}
  void stopTrackingHeapObjectStackTraces() override {}

  void startHeapSampling(size_t) override {}
  void stopHeapSampling(std::ostream&) override {}

  void createSnapshotToFile(
      const std::string& /*path*/,
      const HeapSnapshotOptions& /*options*/) override {
    throw fjsi::JSINativeException(
        "Chamois instrumentation does not support heap snapshots");
  }

  void createSnapshotToStream(
      std::ostream& /*os*/,
      const HeapSnapshotOptions& /*options*/) override {
    throw fjsi::JSINativeException(
        "Chamois instrumentation does not support heap snapshots");
  }

  std::string flushAndDisableBridgeTrafficTrace() override {
    return "";
  }

  void writeBasicBlockProfileTraceToFile(const std::string&) const override {}
  void dumpOpcodeStats(std::ostream&) const override {}
  void dumpProfilerSymbolsToFile(const std::string&) const override {}

 private:
  const ChJsiBridgeOps* ops_;
  void* swiftVm_;
};

class ChamoisJSIRuntime final : public fjsi::Runtime, public IChamoisRuntime {
 public:
  explicit ChamoisJSIRuntime(const ChJsiRuntimeConfig& config)
      : gcStress_(config.gcStress != 0),
        threadSafetyMode_(config.threadSafetyMode) {
    chamois_jsi_get_bridge_ops(&ops_);
    swiftVm_ = ops_.vmCreate(&config);
    vmState_ = ops_.vmGetState(swiftVm_);
    pool_ = std::make_unique<ChJsiHandlePool>(&ops_, swiftVm_);
    instrumentation_ = std::make_unique<ChamoisInstrumentation>(&ops_, swiftVm_);

    vmState_->jsiHandlePool = pool_.get();
    vmState_->visitJsiHandles = &ChJsiHandlePool::visitCallback;
  }

  ~ChamoisJSIRuntime() override {
    // 1. Detach GC handle root callback before teardown.
    if (vmState_) {
      vmState_->visitJsiHandles = nullptr;
      vmState_->jsiHandlePool = nullptr;
    }

    // 2. Release custom runtime data while handlePool_ and swiftVm_ are alive.
    {
      std::unordered_map<
          fjsi::UUID,
          std::pair<const void*, void (*)(const void*)>,
          fjsi::UUID::Hash>
          toDelete;
      {
        std::lock_guard<std::mutex> lock(runtimeDataMutex_);
        toDelete.swap(runtimeData_);
      }
      for (auto& [_, entry] : toDelete) {
        if (entry.second) {
          entry.second(entry.first);
        }
      }
    }

    // 3. Mark pool shutting down so WeakObject destructors inside HostObject
    //    destructors do not re-enter a dying swiftVm_.
    if (pool_) {
      pool_->setShuttingDown(true);
    }

    // 4. Destroy Swift JSVM while handlePool_ is STILL alive, so HostObjects,
    //    HostFunctions, and NativeStates holding jsi::Value/Object members can
    //    safely invalidate their handles inside their C++ destructors.
    if (swiftVm_) {
      ops_.vmDestroy(swiftVm_);
      swiftVm_ = nullptr;
      vmState_ = nullptr;
    }

    // 5. Destroy instrumentation and handle pool last.
    instrumentation_.reset();
    pool_.reset();
  }

  // MARK: IChamoisRuntime

  ChVmState* chamoisVmState() noexcept override {
    return vmState_;
  }

  void* chamoisSwiftVm() noexcept override {
    return swiftVm_;
  }

  fjsi::ICast* castInterface(const fjsi::UUID& interfaceUUID) override {
    if (interfaceUUID == IChamoisRuntime::uuid) {
      return static_cast<IChamoisRuntime*>(this);
    }
    if (interfaceUUID == fjsi::IRuntime::uuid) {
      return static_cast<fjsi::IRuntime*>(this);
    }
    return fjsi::Runtime::castInterface(interfaceUUID);
  }

  // MARK: Evaluation & Microtasks

  fjsi::Value evaluateJavaScript(
      const std::shared_ptr<const fjsi::Buffer>& buffer,
      const std::string& sourceURL) override {
    if (!buffer) {
      return fjsi::Value::undefined();
    }
    uint64_t outRaw = CH_ETAG_UNDEFINED;
    int32_t st = ops_.evalScript(
        swiftVm_,
        buffer->data(),
        buffer->size(),
        sourceURL.data(),
        sourceURL.size(),
        &outRaw);
    checkStatus(st);
    return valueFromRaw(outRaw);
  }

  std::shared_ptr<const fjsi::PreparedJavaScript> prepareJavaScript(
      const std::shared_ptr<const fjsi::Buffer>& buffer,
      std::string sourceURL) override {
    if (!buffer) {
      throw fjsi::JSINativeException("prepareJavaScript received null buffer");
    }
    void* prepared = nullptr;
    int32_t st = ops_.compileScript(
        swiftVm_,
        buffer->data(),
        buffer->size(),
        sourceURL.data(),
        sourceURL.size(),
        &prepared);
    checkStatus(st);
    return std::make_shared<ChamoisPreparedJavaScript>(
        prepared, ops_.freePreparedScript);
  }

  fjsi::Value evaluatePreparedJavaScript(
      const std::shared_ptr<const fjsi::PreparedJavaScript>& js) override {
    auto chPrepared =
        std::dynamic_pointer_cast<const ChamoisPreparedJavaScript>(js);
    if (!chPrepared) {
      throw fjsi::JSINativeException(
          "PreparedJavaScript was not created by ChamoisJSIRuntime");
    }
    uint64_t outRaw = CH_ETAG_UNDEFINED;
    int32_t st = ops_.evalPrepared(swiftVm_, chPrepared->prepared(), &outRaw);
    checkStatus(st);
    return valueFromRaw(outRaw);
  }

  void queueMicrotask(const fjsi::Function& callback) override {
    ops_.queueMicrotask(swiftVm_, rawOf(callback));
  }

  bool drainMicrotasks(int maxMicrotasksHint) override {
    uint8_t done = 0;
    int32_t st = ops_.drainMicrotasks(
        swiftVm_, static_cast<int32_t>(maxMicrotasksHint), &done);
    checkStatus(st);
    return done != 0;
  }

  fjsi::Object global() override {
    uint64_t gRaw =
        vmState_->globalObj != 0 ? (CH_PTAG_OBJECT | vmState_->globalObj)
                                 : ops_.getGlobal(swiftVm_);
    return make<fjsi::Object>(pool_->allocValue(gRaw));
  }

  std::string description() override {
    return "ChamoisJSIRuntime";
  }

  bool isInspectable() override {
    return false;
  }

  fjsi::Instrumentation& instrumentation() override {
    return *instrumentation_;
  }

  // MARK: Runtime Data

  void setRuntimeDataImpl(
      const fjsi::UUID& uuid,
      const void* data,
      void (*deleter)(const void* data)) override {
    const void* oldData = nullptr;
    void (*oldDeleter)(const void*) = nullptr;
    {
      std::lock_guard<std::mutex> lock(runtimeDataMutex_);
      auto it = runtimeData_.find(uuid);
      if (it != runtimeData_.end()) {
        oldData = it->second.first;
        oldDeleter = it->second.second;
        it->second = {data, deleter};
      } else {
        runtimeData_.emplace(uuid, std::make_pair(data, deleter));
      }
    }
    if (oldDeleter) {
      oldDeleter(oldData);
    }
  }

  const void* getRuntimeDataImpl(const fjsi::UUID& uuid) override {
    std::lock_guard<std::mutex> lock(runtimeDataMutex_);
    auto it = runtimeData_.find(uuid);
    return it != runtimeData_.end() ? it->second.first : nullptr;
  }

  // MARK: Clone PointerValues (Lock-Free Atomic Refcount)

  PointerValue* cloneSymbol(const PointerValue* pv) override {
    return ChJsiHandlePool::clone(pv);
  }
  PointerValue* cloneBigInt(const PointerValue* pv) override {
    return ChJsiHandlePool::clone(pv);
  }
  PointerValue* cloneString(const PointerValue* pv) override {
    return ChJsiHandlePool::clone(pv);
  }
  PointerValue* cloneObject(const PointerValue* pv) override {
    return ChJsiHandlePool::clone(pv);
  }
  PointerValue* clonePropNameID(const PointerValue* pv) override {
    return ChJsiHandlePool::clone(pv);
  }

  // MARK: PropNameID

  fjsi::PropNameID createPropNameIDFromAscii(
      const char* str,
      size_t length) override {
    uint32_t atom = ops_.internAtomUtf8(
        swiftVm_, reinterpret_cast<const uint8_t*>(str), length);
    return make<fjsi::PropNameID>(pool_->allocPropNameID(atom));
  }

  fjsi::PropNameID createPropNameIDFromUtf8(
      const uint8_t* utf8,
      size_t length) override {
    uint32_t atom = ops_.internAtomUtf8(swiftVm_, utf8, length);
    return make<fjsi::PropNameID>(pool_->allocPropNameID(atom));
  }

  fjsi::PropNameID createPropNameIDFromUtf16(
      const char16_t* utf16,
      size_t length) override {
    uint32_t atom = ops_.internAtomUtf16(
        swiftVm_, reinterpret_cast<const uint16_t*>(utf16), length);
    return make<fjsi::PropNameID>(pool_->allocPropNameID(atom));
  }

  fjsi::PropNameID createPropNameIDFromString(const fjsi::String& str) override {
    uint32_t atom = ops_.internAtomFromString(swiftVm_, rawOf(str));
    return make<fjsi::PropNameID>(pool_->allocPropNameID(atom));
  }

  fjsi::PropNameID createPropNameIDFromSymbol(const fjsi::Symbol& sym) override {
    uint32_t atom = ops_.internAtomFromSymbol(swiftVm_, rawOf(sym));
    return make<fjsi::PropNameID>(pool_->allocPropNameID(atom));
  }

  std::string utf8(const fjsi::PropNameID& sym) override {
    std::string out;
    ops_.readAtomUtf8(
        swiftVm_,
        atomOf(sym),
        &out,
        [](void* ctx, const uint8_t* bytes, size_t len) {
          if (bytes && len > 0) {
            static_cast<std::string*>(ctx)->assign(
                reinterpret_cast<const char*>(bytes), len);
          }
        });
    return out;
  }

  std::u16string utf16(const fjsi::PropNameID& sym) override {
    std::u16string out;
    ops_.readAtomUtf16(
        swiftVm_,
        atomOf(sym),
        &out,
        [](void* ctx, const uint16_t* units, size_t len) {
          if (units && len > 0) {
            static_cast<std::u16string*>(ctx)->assign(
                reinterpret_cast<const char16_t*>(units), len);
          }
        });
    return out;
  }

  void getPropNameIdData(
      const fjsi::PropNameID& sym,
      void* ctx,
      void (*cb)(void* ctx, bool ascii, const void* data, size_t num)) override {
    std::string u8 = utf8(sym);
    bool isAscii = true;
    for (unsigned char c : u8) {
      if (c >= 0x80) {
        isAscii = false;
        break;
      }
    }
    if (isAscii) {
      cb(ctx, true, u8.data(), u8.size());
    } else {
      std::u16string u16 = decodeWtf8ToUtf16(
          reinterpret_cast<const uint8_t*>(u8.data()), u8.size());
      cb(ctx, false, u16.data(), u16.size());
    }
  }

  bool compare(const fjsi::PropNameID& a, const fjsi::PropNameID& b) override {
    return atomOf(a) == atomOf(b);
  }

  // MARK: Symbol

  std::string symbolToString(const fjsi::Symbol& sym) override {
    std::string out;
    ops_.symbolToString(
        swiftVm_,
        rawOf(sym),
        &out,
        [](void* ctx, const uint8_t* bytes, size_t len) {
          if (bytes && len > 0) {
            static_cast<std::string*>(ctx)->assign(
                reinterpret_cast<const char*>(bytes), len);
          }
        });
    return out;
  }

  // MARK: BigInt

  fjsi::BigInt createBigIntFromInt64(int64_t val) override {
    uint64_t outRaw = CH_ETAG_UNDEFINED;
    checkStatus(ops_.allocBigIntI64(swiftVm_, val, &outRaw));
    return make<fjsi::BigInt>(pool_->allocValue(outRaw));
  }

  fjsi::BigInt createBigIntFromUint64(uint64_t val) override {
    uint64_t outRaw = CH_ETAG_UNDEFINED;
    checkStatus(ops_.allocBigIntU64(swiftVm_, val, &outRaw));
    return make<fjsi::BigInt>(pool_->allocValue(outRaw));
  }

  bool bigintIsInt64(const fjsi::BigInt& bi) override {
    uint64_t raw = rawOf(bi);
    if (canUseInlineFastPath() && ch_is_cell(raw)) {
      uint32_t off = ch_as_ptr(raw);
      ChCellHeader hdr;
      std::memcpy(&hdr, vmState_->cageBase + off, sizeof(hdr));
      if (hdr.kind == CH_CELL_BIGINT) {
        if (hdr.extra == 0) {
          return true;
        }
        if (hdr.extra > 1) {
          return false;
        }
        uint64_t mag = 0;
        std::memcpy(
            &mag, vmState_->cageBase + off + sizeof(ChBigIntCell), sizeof(mag));
        bool neg = (hdr.aux & 1) != 0;
        return neg ? (mag <= (uint64_t{1} << 63))
                   : (mag <= static_cast<uint64_t>(INT64_MAX));
      }
    }
    return ops_.bigIntIsI64(swiftVm_, raw) != 0;
  }

  bool bigintIsUint64(const fjsi::BigInt& bi) override {
    uint64_t raw = rawOf(bi);
    if (canUseInlineFastPath() && ch_is_cell(raw)) {
      uint32_t off = ch_as_ptr(raw);
      ChCellHeader hdr;
      std::memcpy(&hdr, vmState_->cageBase + off, sizeof(hdr));
      if (hdr.kind == CH_CELL_BIGINT) {
        if ((hdr.aux & 1) != 0 && hdr.extra > 0) {
          return false;
        }
        return hdr.extra <= 1;
      }
    }
    return ops_.bigIntIsU64(swiftVm_, raw) != 0;
  }

  uint64_t truncate(const fjsi::BigInt& bi) override {
    uint64_t raw = rawOf(bi);
    if (canUseInlineFastPath() && ch_is_cell(raw)) {
      uint32_t off = ch_as_ptr(raw);
      ChCellHeader hdr;
      std::memcpy(&hdr, vmState_->cageBase + off, sizeof(hdr));
      if (hdr.kind == CH_CELL_BIGINT) {
        if (hdr.extra == 0) {
          return 0;
        }
        uint64_t low = 0;
        std::memcpy(
            &low, vmState_->cageBase + off + sizeof(ChBigIntCell), sizeof(low));
        return (hdr.aux & 1) != 0 ? (0ULL - low) : low;
      }
    }
    return ops_.bigIntTruncateU64(swiftVm_, raw);
  }

  fjsi::String bigintToString(const fjsi::BigInt& bi, int radix) override {
    uint64_t outStr = CH_ETAG_UNDEFINED;
    checkStatus(ops_.bigIntToString(
        swiftVm_, rawOf(bi), static_cast<int32_t>(radix), &outStr));
    return make<fjsi::String>(pool_->allocValue(outStr));
  }

  // MARK: Strings & JSON

  fjsi::String createStringFromAscii(const char* str, size_t length) override {
    const auto* bytes = reinterpret_cast<const uint8_t*>(str);
    if (uint64_t fastRaw = tryAllocInlineStringFast(bytes, length, true)) {
      return make<fjsi::String>(pool_->allocValue(fastRaw));
    }
    uint64_t outRaw = CH_ETAG_UNDEFINED;
    checkStatus(ops_.allocStringUtf8(swiftVm_, bytes, length, &outRaw));
    return make<fjsi::String>(pool_->allocValue(outRaw));
  }

  fjsi::String createStringFromUtf8(
      const uint8_t* utf8,
      size_t length) override {
    if (canUseInlineFastPath() && length <= 4096) {
      bool isAscii = true;
      for (size_t i = 0; i < length; ++i) {
        if (utf8[i] >= 0x80) {
          isAscii = false;
          break;
        }
      }
      if (uint64_t fastRaw = tryAllocInlineStringFast(utf8, length, isAscii)) {
        return make<fjsi::String>(pool_->allocValue(fastRaw));
      }
    }
    uint64_t outRaw = CH_ETAG_UNDEFINED;
    checkStatus(ops_.allocStringUtf8(swiftVm_, utf8, length, &outRaw));
    return make<fjsi::String>(pool_->allocValue(outRaw));
  }

  fjsi::String createStringFromUtf16(
      const char16_t* utf16,
      size_t length) override {
    uint64_t outRaw = CH_ETAG_UNDEFINED;
    checkStatus(ops_.allocStringUtf16(
        swiftVm_, reinterpret_cast<const uint16_t*>(utf16), length, &outRaw));
    return make<fjsi::String>(pool_->allocValue(outRaw));
  }

  std::string utf8(const fjsi::String& str) override {
    const uint8_t* ptr = nullptr;
    size_t len = 0;
    bool isAscii = false;
    if (readStringSpan(vmState_->cageBase, rawOf(str), ptr, len, isAscii) &&
        ptr && len > 0) {
      return std::string(reinterpret_cast<const char*>(ptr), len);
    }
    return "";
  }

  std::u16string utf16(const fjsi::String& str) override {
    const uint8_t* ptr = nullptr;
    size_t len = 0;
    bool isAscii = false;
    if (readStringSpan(vmState_->cageBase, rawOf(str), ptr, len, isAscii)) {
      if (len == 0 || !ptr) {
        return u"";
      }
      if (isAscii) {
        std::u16string out;
        out.resize(len);
        for (size_t i = 0; i < len; ++i) {
          out[i] = static_cast<char16_t>(ptr[i]);
        }
        return out;
      }
      return decodeWtf8ToUtf16(ptr, len);
    }
    return u"";
  }

  size_t length(const fjsi::String& str) override {
    const uint8_t* ptr = nullptr;
    size_t len = 0;
    bool isAscii = false;
    if (readStringSpan(vmState_->cageBase, rawOf(str), ptr, len, isAscii)) {
      if (isAscii || len == 0 || !ptr) {
        return len;
      }
      return wtf8Utf16Length(ptr, len);
    }
    return 0;
  }

  void getStringData(
      const fjsi::String& str,
      void* ctx,
      void (*cb)(void* ctx, bool ascii, const void* data, size_t num)) override {
    const uint8_t* ptr = nullptr;
    size_t len = 0;
    bool isAscii = false;
    if (!readStringSpan(vmState_->cageBase, rawOf(str), ptr, len, isAscii)) {
      cb(ctx, true, "", 0);
      return;
    }
    if (isAscii) {
      cb(ctx, true, ptr, len);
    } else {
      std::u16string u16 = decodeWtf8ToUtf16(ptr, len);
      cb(ctx, false, u16.data(), u16.size());
    }
  }

  fjsi::Value createValueFromJsonUtf8(
      const uint8_t* json,
      size_t length) override {
    uint64_t outRaw = CH_ETAG_UNDEFINED;
    checkStatus(ops_.jsonParseUtf8(swiftVm_, json, length, &outRaw));
    return valueFromRaw(outRaw);
  }

  // MARK: Objects, HostObject, NativeState, Prototypes

  fjsi::Object createObject() override {
    uint64_t outRaw = CH_ETAG_UNDEFINED;
    if (canUseInlineFastPath() && ch_new_object_fast(vmState_, 4, &outRaw)) {
      return make<fjsi::Object>(pool_->allocValue(outRaw));
    }
    checkStatus(ops_.allocObject(swiftVm_, &outRaw));
    return make<fjsi::Object>(pool_->allocValue(outRaw));
  }

  fjsi::Object createObject(std::shared_ptr<fjsi::HostObject> ho) override {
    auto* box = new HostObjectBox{this, std::move(ho)};
    uint64_t outRaw = CH_ETAG_UNDEFINED;
    int32_t st = ops_.allocHostObject(
        swiftVm_,
        box,
        &hostObjectGetTrampoline,
        &hostObjectSetTrampoline,
        &hostObjectKeysTrampoline,
        &hostObjectReleaseTrampoline,
        &outRaw);
    if (st != CH_DISPATCH_OK) {
      delete box;
      checkStatus(st);
    }
    return make<fjsi::Object>(pool_->allocValue(outRaw));
  }

  std::shared_ptr<fjsi::HostObject> getHostObject(
      const fjsi::Object& obj) override {
    void* ctx = ops_.getHostObjectCtx(swiftVm_, rawOf(obj));
    if (!ctx) {
      return nullptr;
    }
    return static_cast<HostObjectBox*>(ctx)->ho;
  }

  fjsi::HostFunctionType& getHostFunction(const fjsi::Function& fn) override {
    void* ctx = ops_.getHostFunctionCtx(swiftVm_, rawOf(fn));
    if (!ctx) {
      throw fjsi::JSINativeException("Function is not a HostFunction");
    }
    return static_cast<HostFunctionBox*>(ctx)->fn;
  }

  fjsi::Object createObjectWithPrototype(const fjsi::Value& prototype) override {
    uint64_t outRaw = CH_ETAG_UNDEFINED;
    checkStatus(
        ops_.allocObjectWithProto(swiftVm_, rawFromValue(prototype), &outRaw));
    return make<fjsi::Object>(pool_->allocValue(outRaw));
  }

  bool hasNativeState(const fjsi::Object& obj) override {
    uint64_t raw = rawOf(obj);
    if (canUseInlineFastPath() && ch_is_object(raw)) {
      uint32_t off = ch_as_ptr(raw);
      ChCellHeader hdr;
      std::memcpy(&hdr, vmState_->cageBase + off, sizeof(hdr));
      if (hdr.kind == CH_CELL_OBJECT) {
        return (hdr.flags & CH_FLAG_NATIVE_STATE) != 0;
      }
    }
    return ops_.hasNativeState(swiftVm_, raw) != 0;
  }

  std::shared_ptr<fjsi::NativeState> getNativeState(
      const fjsi::Object& obj) override {
    void* ctx = ops_.getNativeStateCtx(swiftVm_, rawOf(obj));
    if (!ctx) {
      return nullptr;
    }
    return static_cast<NativeStateBox*>(ctx)->state;
  }

  void setNativeState(
      const fjsi::Object& obj,
      std::shared_ptr<fjsi::NativeState> state) override {
    if (!state) {
      checkStatus(ops_.setNativeState(swiftVm_, rawOf(obj), nullptr, nullptr));
      return;
    }
    auto* box = new NativeStateBox{std::move(state)};
    int32_t st = ops_.setNativeState(
        swiftVm_, rawOf(obj), box, &nativeStateReleaseTrampoline);
    if (st != CH_DISPATCH_OK) {
      delete box;
      checkStatus(st);
    }
  }

  void setPrototypeOf(
      const fjsi::Object& object,
      const fjsi::Value& prototype) override {
    checkStatus(
        ops_.setPrototypeOf(swiftVm_, rawOf(object), rawFromValue(prototype)));
  }

  fjsi::Value getPrototypeOf(const fjsi::Object& object) override {
    uint64_t outRaw = CH_ETAG_NULL;
    checkStatus(ops_.getPrototypeOf(swiftVm_, rawOf(object), &outRaw));
    return valueFromRaw(outRaw);
  }

  // MARK: Property Access

  fjsi::Value getProperty(
      const fjsi::Object& obj,
      const fjsi::PropNameID& name) override {
    uint64_t outRaw = CH_ETAG_UNDEFINED;
    checkStatus(ops_.getPropAtom(swiftVm_, rawOf(obj), atomOf(name), &outRaw));
    return valueFromRaw(outRaw);
  }

  fjsi::Value getProperty(
      const fjsi::Object& obj,
      const fjsi::String& name) override {
    uint64_t outRaw = CH_ETAG_UNDEFINED;
    checkStatus(ops_.getPropVal(swiftVm_, rawOf(obj), rawOf(name), &outRaw));
    return valueFromRaw(outRaw);
  }

  fjsi::Value getProperty(
      const fjsi::Object& obj,
      const fjsi::Value& name) override {
    uint64_t outRaw = CH_ETAG_UNDEFINED;
    checkStatus(
        ops_.getPropVal(swiftVm_, rawOf(obj), rawFromValue(name), &outRaw));
    return valueFromRaw(outRaw);
  }

  bool hasProperty(
      const fjsi::Object& obj,
      const fjsi::PropNameID& name) override {
    uint8_t outHas = 0;
    checkStatus(ops_.hasPropAtom(swiftVm_, rawOf(obj), atomOf(name), &outHas));
    return outHas != 0;
  }

  bool hasProperty(
      const fjsi::Object& obj,
      const fjsi::String& name) override {
    uint8_t outHas = 0;
    checkStatus(ops_.hasPropVal(swiftVm_, rawOf(obj), rawOf(name), &outHas));
    return outHas != 0;
  }

  bool hasProperty(
      const fjsi::Object& obj,
      const fjsi::Value& name) override {
    uint8_t outHas = 0;
    checkStatus(
        ops_.hasPropVal(swiftVm_, rawOf(obj), rawFromValue(name), &outHas));
    return outHas != 0;
  }

  void setPropertyValue(
      const fjsi::Object& obj,
      const fjsi::PropNameID& name,
      const fjsi::Value& value) override {
    checkStatus(ops_.setPropAtom(
        swiftVm_, rawOf(obj), atomOf(name), rawFromValue(value)));
  }

  void setPropertyValue(
      const fjsi::Object& obj,
      const fjsi::String& name,
      const fjsi::Value& value) override {
    checkStatus(ops_.setPropVal(
        swiftVm_, rawOf(obj), rawOf(name), rawFromValue(value)));
  }

  void setPropertyValue(
      const fjsi::Object& obj,
      const fjsi::Value& name,
      const fjsi::Value& value) override {
    checkStatus(ops_.setPropVal(
        swiftVm_, rawOf(obj), rawFromValue(name), rawFromValue(value)));
  }

  void deleteProperty(
      const fjsi::Object& obj,
      const fjsi::PropNameID& name) override {
    checkStatus(ops_.deletePropAtom(swiftVm_, rawOf(obj), atomOf(name)));
  }

  void deleteProperty(
      const fjsi::Object& obj,
      const fjsi::String& name) override {
    checkStatus(ops_.deletePropVal(swiftVm_, rawOf(obj), rawOf(name)));
  }

  void deleteProperty(
      const fjsi::Object& obj,
      const fjsi::Value& name) override {
    checkStatus(ops_.deletePropVal(swiftVm_, rawOf(obj), rawFromValue(name)));
  }

  // MARK: Object Type Predicates (Direct C++ Cell Header Checks)

  bool isArray(const fjsi::Object& obj) const override {
    uint64_t raw = rawOf(obj);
    if (!ch_is_object(raw)) {
      return false;
    }
    uint32_t off = ch_as_ptr(raw);
    ChCellHeader hdr;
    std::memcpy(&hdr, vmState_->cageBase + off, sizeof(hdr));
    if (hdr.kind == CH_CELL_ARRAY) {
      return true;
    }
    if (hdr.kind == CH_CELL_PROXY) {
      return ops_.isArray(swiftVm_, raw) != 0;
    }
    return false;
  }

  bool isArrayBuffer(const fjsi::Object& obj) const override {
    uint64_t raw = rawOf(obj);
    if (!ch_is_object(raw)) {
      return false;
    }
    uint32_t off = ch_as_ptr(raw);
    ChCellHeader hdr;
    std::memcpy(&hdr, vmState_->cageBase + off, sizeof(hdr));
    return hdr.kind == CH_CELL_ARRAY_BUFFER;
  }

  bool isTypedArray(const fjsi::Object& obj) const override {
    uint64_t raw = rawOf(obj);
    if (!ch_is_object(raw)) {
      return false;
    }
    uint32_t off = ch_as_ptr(raw);
    ChCellHeader hdr;
    std::memcpy(&hdr, vmState_->cageBase + off, sizeof(hdr));
    return hdr.kind == CH_CELL_TYPED_ARRAY;
  }

  bool isUint8Array(const fjsi::Object& obj) const override {
    uint64_t raw = rawOf(obj);
    if (!ch_is_object(raw)) {
      return false;
    }
    uint32_t off = ch_as_ptr(raw);
    ChCellHeader hdr;
    std::memcpy(&hdr, vmState_->cageBase + off, sizeof(hdr));
    return hdr.kind == CH_CELL_TYPED_ARRAY && hdr.aux == CH_TA_UINT8;
  }

  bool isFunction(const fjsi::Object& obj) const override {
    uint64_t raw = rawOf(obj);
    if (ch_is_closure(raw)) {
      return true;
    }
    if (!ch_is_object(raw)) {
      return false;
    }
    uint32_t off = ch_as_ptr(raw);
    ChCellHeader hdr;
    std::memcpy(&hdr, vmState_->cageBase + off, sizeof(hdr));
    if (hdr.kind == CH_CELL_NATIVE_FN) {
      return true;
    }
    if (hdr.kind == CH_CELL_PROXY) {
      return ops_.isFunction(swiftVm_, raw) != 0;
    }
    return false;
  }

  bool isHostObject(const fjsi::Object& obj) const override {
    uint64_t raw = rawOf(obj);
    if (!ch_is_object(raw)) {
      return false;
    }
    uint32_t off = ch_as_ptr(raw);
    ChCellHeader hdr;
    std::memcpy(&hdr, vmState_->cageBase + off, sizeof(hdr));
    return hdr.kind == CH_CELL_JSI_HOST_OBJ;
  }

  bool isHostFunction(const fjsi::Function& fn) const override {
    uint64_t raw = rawOf(fn);
    if (!ch_is_object(raw)) {
      return false;
    }
    uint32_t off = ch_as_ptr(raw);
    ChCellHeader hdr;
    std::memcpy(&hdr, vmState_->cageBase + off, sizeof(hdr));
    return hdr.kind == CH_CELL_NATIVE_FN &&
        (hdr.flags & CH_FLAG_JSI_HOST_FN) != 0;
  }

  fjsi::Array getPropertyNames(const fjsi::Object& obj) override {
    uint64_t outArr = CH_ETAG_UNDEFINED;
    checkStatus(ops_.getPropertyNames(swiftVm_, rawOf(obj), &outArr));
    return make<fjsi::Array>(pool_->allocValue(outArr));
  }

  // MARK: WeakObject

  fjsi::WeakObject createWeakObject(const fjsi::Object& obj) override {
    uint64_t packed = ops_.allocWeakObject(swiftVm_, rawOf(obj));
    return make<fjsi::WeakObject>(pool_->allocWeakObject(packed));
  }

  fjsi::Value lockWeakObject(const fjsi::WeakObject& wo) override {
    uint64_t raw = ops_.lockWeakObject(swiftVm_, rawOf(wo));
    return valueFromRaw(raw);
  }

  // MARK: Arrays, ArrayBuffers, TypedArrays

  fjsi::Array createArray(size_t length) override {
    uint64_t outArr = CH_ETAG_UNDEFINED;
    checkStatus(ops_.allocArray(swiftVm_, length, &outArr));
    return make<fjsi::Array>(pool_->allocValue(outArr));
  }

  fjsi::ArrayBuffer createArrayBuffer(
      std::shared_ptr<fjsi::MutableBuffer> buffer) override {
    if (!buffer) {
      throw fjsi::JSINativeException(
          "createArrayBuffer received null MutableBuffer");
    }
    uint8_t* ptr = buffer->data();
    size_t len = buffer->size();
    auto* box = new MutableBufferBox{std::move(buffer)};
    uint64_t outAb = CH_ETAG_UNDEFINED;
    int32_t st = ops_.allocExternalArrayBuffer(
        swiftVm_, ptr, len, box, &mutableBufferDeallocTrampoline, &outAb);
    if (st != CH_DISPATCH_OK) {
      delete box;
      checkStatus(st);
    }
    return make<fjsi::ArrayBuffer>(pool_->allocValue(outAb));
  }

  std::shared_ptr<fjsi::MutableBuffer> tryGetMutableBuffer(
      const fjsi::ArrayBuffer& arrayBuffer) override {
    void* owner = ops_.tryGetExternalBufferOwner(swiftVm_, rawOf(arrayBuffer));
    if (!owner) {
      return nullptr;
    }
    return static_cast<MutableBufferBox*>(owner)->buffer;
  }

  size_t size(const fjsi::Array& arr) override {
    uint64_t raw = rawOf(arr);
    if (ch_is_object(raw)) {
      uint32_t off = ch_as_ptr(raw);
      ChCellHeader hdr;
      std::memcpy(&hdr, vmState_->cageBase + off, sizeof(hdr));
      if (hdr.kind == CH_CELL_ARRAY) {
        return hdr.extra;
      }
    }
    size_t outLen = 0;
    checkStatus(ops_.arraySize(swiftVm_, raw, &outLen));
    return outLen;
  }

  size_t size(const fjsi::ArrayBuffer& ab) override {
    uint64_t raw = rawOf(ab);
    if (!ch_is_object(raw)) {
      return 0;
    }
    uint32_t off = ch_as_ptr(raw);
    ChArrayBufferCell cell;
    std::memcpy(&cell, vmState_->cageBase + off, sizeof(cell));
    if (cell.header.kind != CH_CELL_ARRAY_BUFFER ||
        (cell.header.flags & CH_FLAG_DETACHED) != 0) {
      return 0;
    }
    return cell.header.extra;
  }

  uint8_t* data(const fjsi::ArrayBuffer& ab) override {
    uint64_t raw = rawOf(ab);
    if (!ch_is_object(raw)) {
      return nullptr;
    }
    uint32_t off = ch_as_ptr(raw);
    ChArrayBufferCell cell;
    std::memcpy(&cell, vmState_->cageBase + off, sizeof(cell));
    if (cell.header.kind != CH_CELL_ARRAY_BUFFER ||
        (cell.header.flags & CH_FLAG_DETACHED) != 0) {
      return nullptr;
    }
    return cell.data;
  }

  bool detached(const fjsi::ArrayBuffer& ab) override {
    uint64_t raw = rawOf(ab);
    if (!ch_is_object(raw)) {
      return false;
    }
    uint32_t off = ch_as_ptr(raw);
    ChCellHeader hdr;
    std::memcpy(&hdr, vmState_->cageBase + off, sizeof(hdr));
    return hdr.kind == CH_CELL_ARRAY_BUFFER &&
        (hdr.flags & CH_FLAG_DETACHED) != 0;
  }

  fjsi::Value getValueAtIndex(const fjsi::Array& arr, size_t i) override {
    uint64_t arrRaw = rawOf(arr);
    uint64_t outRaw = CH_ETAG_UNDEFINED;
    if (canUseInlineFastPath() && ch_is_object(arrRaw)) {
      uint32_t off = ch_as_ptr(arrRaw);
      ChArrayCell ac;
      std::memcpy(&ac, vmState_->cageBase + off, sizeof(ac));
      if (ac.header.kind == CH_CELL_ARRAY &&
          (ac.header.flags & CH_FLAG_ARRAY_HAS_PROPS) == 0 && ac.storage != 0 &&
          ch_get_elem_fast(
              vmState_,
              vmState_->cageBase,
              arrRaw,
              ch_f64_to_u64(static_cast<double>(i)),
              &outRaw)) {
        return valueFromRaw(outRaw);
      }
    }
    checkStatus(ops_.arrayGetIndex(swiftVm_, arrRaw, i, &outRaw));
    return valueFromRaw(outRaw);
  }

  void setValueAtIndexImpl(
      const fjsi::Array& arr,
      size_t i,
      const fjsi::Value& value) override {
    uint64_t arrRaw = rawOf(arr);
    uint64_t valRaw = rawFromValue(value);
    if (canUseInlineFastPath() && ch_is_object(arrRaw)) {
      uint32_t off = ch_as_ptr(arrRaw);
      ChArrayCell ac;
      std::memcpy(&ac, vmState_->cageBase + off, sizeof(ac));
      if (ac.header.kind == CH_CELL_ARRAY &&
          (ac.header.flags & CH_FLAG_ARRAY_HAS_PROPS) == 0 && ac.storage != 0 &&
          ch_set_elem_fast(
              vmState_, arrRaw, ch_f64_to_u64(static_cast<double>(i)), valRaw)) {
        return;
      }
    }
    checkStatus(ops_.arraySetIndex(swiftVm_, arrRaw, i, valRaw));
  }

  size_t push(
      const fjsi::Array& arr,
      const fjsi::Value* elements,
      size_t count) override {
    uint64_t stackRaw[8];
    std::vector<uint64_t> heapRaw;
    const uint64_t* rawPtr = nullptr;
    if (count <= 8) {
      for (size_t i = 0; i < count; ++i) {
        stackRaw[i] = rawFromValue(elements[i]);
      }
      rawPtr = stackRaw;
    } else {
      heapRaw.resize(count);
      for (size_t i = 0; i < count; ++i) {
        heapRaw[i] = rawFromValue(elements[i]);
      }
      rawPtr = heapRaw.data();
    }
    size_t newLen = 0;
    checkStatus(
        ops_.arrayPushMany(swiftVm_, rawOf(arr), rawPtr, count, &newLen));
    return newLen;
  }

  fjsi::ArrayBuffer buffer(const fjsi::TypedArray& typedArray) override {
    uint64_t raw = rawOf(typedArray);
    if (!ch_is_object(raw)) {
      throw fjsi::JSINativeException("Object is not a TypedArray");
    }
    uint32_t off = ch_as_ptr(raw);
    ChTypedArrayCell ta;
    std::memcpy(&ta, vmState_->cageBase + off, sizeof(ta));
    if (ta.header.kind != CH_CELL_TYPED_ARRAY || ta.buffer == 0) {
      throw fjsi::JSINativeException("TypedArray has no ArrayBuffer");
    }
    return make<fjsi::ArrayBuffer>(
        pool_->allocValue(CH_PTAG_OBJECT | static_cast<uint64_t>(ta.buffer)));
  }

  size_t byteOffset(const fjsi::TypedArray& typedArray) override {
    uint64_t raw = rawOf(typedArray);
    if (!ch_is_object(raw)) {
      return 0;
    }
    uint32_t off = ch_as_ptr(raw);
    ChTypedArrayCell ta;
    std::memcpy(&ta, vmState_->cageBase + off, sizeof(ta));
    if (ta.header.kind != CH_CELL_TYPED_ARRAY) {
      return 0;
    }
    if (ta.buffer != 0) {
      ChCellHeader abHdr;
      std::memcpy(&abHdr, vmState_->cageBase + ta.buffer, sizeof(abHdr));
      if ((abHdr.flags & CH_FLAG_DETACHED) != 0) {
        return 0;
      }
    }
    return ta.byteOffset;
  }

  size_t byteLength(const fjsi::TypedArray& typedArray) override {
    uint64_t raw = rawOf(typedArray);
    if (!ch_is_object(raw)) {
      return 0;
    }
    uint32_t off = ch_as_ptr(raw);
    ChTypedArrayCell ta;
    std::memcpy(&ta, vmState_->cageBase + off, sizeof(ta));
    if (ta.header.kind != CH_CELL_TYPED_ARRAY) {
      return 0;
    }
    if (ta.buffer != 0) {
      ChCellHeader abHdr;
      std::memcpy(&abHdr, vmState_->cageBase + ta.buffer, sizeof(abHdr));
      if ((abHdr.flags & CH_FLAG_DETACHED) != 0) {
        return 0;
      }
    }
    return static_cast<size_t>(ta.header.extra) *
        static_cast<size_t>(ch_typed_array_elem_size(ta.header.aux));
  }

  size_t length(const fjsi::TypedArray& typedArray) override {
    uint64_t raw = rawOf(typedArray);
    if (!ch_is_object(raw)) {
      return 0;
    }
    uint32_t off = ch_as_ptr(raw);
    ChTypedArrayCell ta;
    std::memcpy(&ta, vmState_->cageBase + off, sizeof(ta));
    if (ta.header.kind != CH_CELL_TYPED_ARRAY) {
      return 0;
    }
    if (ta.buffer != 0) {
      ChCellHeader abHdr;
      std::memcpy(&abHdr, vmState_->cageBase + ta.buffer, sizeof(abHdr));
      if ((abHdr.flags & CH_FLAG_DETACHED) != 0) {
        return 0;
      }
    }
    return ta.header.extra;
  }

  fjsi::Uint8Array createUint8Array(size_t length) override {
    uint64_t outTa = CH_ETAG_UNDEFINED;
    checkStatus(ops_.allocUint8Array(swiftVm_, length, &outTa));
    return make<fjsi::Object>(pool_->allocValue(outTa)).getUint8Array(*this);
  }

  fjsi::Uint8Array createUint8Array(
      const fjsi::ArrayBuffer& buffer,
      size_t offset,
      size_t length) override {
    uint64_t outTa = CH_ETAG_UNDEFINED;
    checkStatus(ops_.allocUint8ArrayFromBuffer(
        swiftVm_, rawOf(buffer), offset, length, &outTa));
    return make<fjsi::Object>(pool_->allocValue(outTa)).getUint8Array(*this);
  }

  // MARK: Functions & HostFunction

  fjsi::Function createFunctionFromHostFunction(
      const fjsi::PropNameID& name,
      unsigned int paramCount,
      fjsi::HostFunctionType func) override {
    auto* box = new HostFunctionBox{this, std::move(func)};
    uint64_t outFn = CH_ETAG_UNDEFINED;
    int32_t st = ops_.allocHostFunction(
        swiftVm_,
        atomOf(name),
        paramCount,
        box,
        &hostFunctionCallTrampoline,
        &hostFunctionReleaseTrampoline,
        &outFn);
    if (st != CH_DISPATCH_OK) {
      delete box;
      checkStatus(st);
    }
    return make<fjsi::Function>(pool_->allocValue(outFn));
  }

  fjsi::Value call(
      const fjsi::Function& fn,
      const fjsi::Value& jsThis,
      const fjsi::Value* args,
      size_t count) override {
    uint64_t stackArgs[8];
    std::vector<uint64_t> heapArgs;
    const uint64_t* argPtr = nullptr;
    if (count <= 8) {
      for (size_t i = 0; i < count; ++i) {
        stackArgs[i] = rawFromValue(args[i]);
      }
      argPtr = stackArgs;
    } else {
      heapArgs.resize(count);
      for (size_t i = 0; i < count; ++i) {
        heapArgs[i] = rawFromValue(args[i]);
      }
      argPtr = heapArgs.data();
    }
    uint64_t outRaw = CH_ETAG_UNDEFINED;
    checkStatus(ops_.call(
        swiftVm_, rawOf(fn), rawFromValue(jsThis), argPtr, count, &outRaw));
    return valueFromRaw(outRaw);
  }

  fjsi::Value callAsConstructor(
      const fjsi::Function& fn,
      const fjsi::Value* args,
      size_t count) override {
    uint64_t stackArgs[8];
    std::vector<uint64_t> heapArgs;
    const uint64_t* argPtr = nullptr;
    if (count <= 8) {
      for (size_t i = 0; i < count; ++i) {
        stackArgs[i] = rawFromValue(args[i]);
      }
      argPtr = stackArgs;
    } else {
      heapArgs.resize(count);
      for (size_t i = 0; i < count; ++i) {
        heapArgs[i] = rawFromValue(args[i]);
      }
      argPtr = heapArgs.data();
    }
    uint64_t outRaw = CH_ETAG_UNDEFINED;
    checkStatus(
        ops_.callAsConstructor(swiftVm_, rawOf(fn), argPtr, count, &outRaw));
    return valueFromRaw(outRaw);
  }

  // MARK: Strict Equality & InstanceOf & Memory Pressure

  bool strictEquals(const fjsi::Symbol& a, const fjsi::Symbol& b)
      const override {
    return rawOf(a) == rawOf(b);
  }

  bool strictEquals(const fjsi::BigInt& a, const fjsi::BigInt& b)
      const override {
    uint64_t ra = rawOf(a);
    uint64_t rb = rawOf(b);
    if (ra == rb) {
      return true;
    }
    return ch_bigint_eq_fast(vmState_->cageBase, ra, rb) != 0;
  }

  bool strictEquals(const fjsi::String& a, const fjsi::String& b)
      const override {
    uint64_t ra = rawOf(a);
    uint64_t rb = rawOf(b);
    if (ra == rb) {
      return true;
    }
    return ch_str_eq_fast(vmState_->cageBase, ra, rb) != 0;
  }

  bool strictEquals(const fjsi::Object& a, const fjsi::Object& b)
      const override {
    return rawOf(a) == rawOf(b);
  }

  bool instanceOf(const fjsi::Object& o, const fjsi::Function& f) override {
    uint8_t out = 0;
    checkStatus(ops_.instanceOf(swiftVm_, rawOf(o), rawOf(f), &out));
    return out != 0;
  }

  void setExternalMemoryPressure(const fjsi::Object& /*obj*/, size_t amount)
      override {
    ops_.setExternalMemoryPressure(swiftVm_, amount);
  }

  // MARK: Native Intrinsic Error Constructors

  fjsi::Value createError(const fjsi::String& msg) override {
    return createErrorImpl(CH_JSI_ERR_ERROR, msg);
  }
  fjsi::Value createEvalError(const fjsi::String& msg) override {
    return createErrorImpl(CH_JSI_ERR_EVAL, msg);
  }
  fjsi::Value createRangeError(const fjsi::String& msg) override {
    return createErrorImpl(CH_JSI_ERR_RANGE, msg);
  }
  fjsi::Value createReferenceError(const fjsi::String& msg) override {
    return createErrorImpl(CH_JSI_ERR_REFERENCE, msg);
  }
  fjsi::Value createSyntaxError(const fjsi::String& msg) override {
    return createErrorImpl(CH_JSI_ERR_SYNTAX, msg);
  }
  fjsi::Value createTypeError(const fjsi::String& msg) override {
    return createErrorImpl(CH_JSI_ERR_TYPE, msg);
  }
  fjsi::Value createURIError(const fjsi::String& msg) override {
    return createErrorImpl(CH_JSI_ERR_URI, msg);
  }

 private:
  // MARK: Internal Helpers

  inline bool canUseInlineFastPath() const noexcept {
    return !gcStress_ && threadSafetyMode_ == 0;
  }

  static inline uint64_t rawOf(const fjsi::Pointer& p) noexcept {
    return static_cast<const ChJsiHandle*>(getPointerValue(p))->raw;
  }

  static inline uint32_t atomOf(const fjsi::PropNameID& p) noexcept {
    return static_cast<uint32_t>(
        static_cast<const ChJsiHandle*>(getPointerValue(p))->raw);
  }

  uint64_t rawFromValue(const fjsi::Value& v) const noexcept {
    if (v.isUndefined()) {
      return CH_ETAG_UNDEFINED;
    }
    if (v.isNull()) {
      return CH_ETAG_NULL;
    }
    if (v.isBool()) {
      return v.getBool() ? CH_ETAG_TRUE : CH_ETAG_FALSE;
    }
    if (v.isNumber()) {
      return ch_f64_to_u64(v.getNumber());
    }
    const auto* pv = getPointerValue(v);
    if (!pv) {
      return CH_ETAG_UNDEFINED;
    }
    return static_cast<const ChJsiHandle*>(pv)->raw;
  }

  fjsi::Value valueFromRaw(uint64_t raw) {
    if (raw == CH_ETAG_UNDEFINED || raw == CH_ETAG_EMPTY) {
      return fjsi::Value::undefined();
    }
    if (raw == CH_ETAG_NULL) {
      return fjsi::Value::null();
    }
    if (raw == CH_ETAG_TRUE) {
      return fjsi::Value(true);
    }
    if (raw == CH_ETAG_FALSE) {
      return fjsi::Value(false);
    }
    if (ch_is_number(raw)) {
      return fjsi::Value(ch_u64_to_f64(raw));
    }
    if (ch_is_string(raw)) {
      return fjsi::Value(make<fjsi::String>(pool_->allocValue(raw)));
    }
    if (ch_is_object(raw) || ch_is_closure(raw)) {
      return fjsi::Value(make<fjsi::Object>(pool_->allocValue(raw)));
    }
    if (ch_is_cell(raw)) {
      uint32_t off = ch_as_ptr(raw);
      if (off != 0) {
        ChCellHeader hdr;
        std::memcpy(&hdr, vmState_->cageBase + off, sizeof(hdr));
        if (hdr.kind == CH_CELL_SYMBOL) {
          return fjsi::Value(make<fjsi::Symbol>(pool_->allocValue(raw)));
        }
        if (hdr.kind == CH_CELL_BIGINT) {
          return fjsi::Value(make<fjsi::BigInt>(pool_->allocValue(raw)));
        }
      }
    }
    return fjsi::Value::undefined();
  }

  uint64_t tryAllocInlineStringFast(
      const uint8_t* bytes,
      size_t len,
      bool isAscii) noexcept {
    if (!canUseInlineFastPath() || len > 4096) {
      return 0;
    }
    size_t totalBytes = (sizeof(ChStringInlineCell) + len + 7u) & ~size_t{7};
    uint32_t ptr = vmState_->nurseryPtr;
    if (static_cast<uint64_t>(ptr) + totalBytes > vmState_->nurseryEnd) {
      return 0;
    }
    vmState_->nurseryPtr = ptr + static_cast<uint32_t>(totalBytes);
    ChStringInlineCell cell;
    cell.header.kind = CH_CELL_STRING_INLINE;
    cell.header.flags = isAscii ? CH_FLAG_ASCII : 0;
    cell.header.aux = 0;
    cell.header.extra = static_cast<uint32_t>(len);
    cell.hash = chamoisFnv1a32(bytes, len);
    cell.pad = 0;
    std::memcpy(vmState_->cageBase + ptr, &cell, sizeof(cell));
    if (len > 0 && bytes) {
      std::memcpy(
          vmState_->cageBase + ptr + sizeof(ChStringInlineCell), bytes, len);
    }
    return CH_PTAG_STRING | static_cast<uint64_t>(ptr);
  }

  fjsi::Value createErrorImpl(int32_t kind, const fjsi::String& msg) {
    uint64_t outRaw = CH_ETAG_UNDEFINED;
    checkStatus(ops_.createError(swiftVm_, kind, rawOf(msg), &outRaw));
    return valueFromRaw(outRaw);
  }

  void checkStatus(int32_t status) {
    if (status == CH_DISPATCH_OK) {
      return;
    }
    if (status == CH_DISPATCH_OOM) {
      throw fjsi::JSINativeException("Chamois out of memory");
    }
    if (status == CH_DISPATCH_BUDGET) {
      throw fjsi::JSINativeException("Chamois execution fuel budget exceeded");
    }
    uint64_t excRaw = vmState_->exception;
    vmState_->exception = CH_ETAG_UNDEFINED;

    if (jsErrorDepth_ >= kMaxJsErrorDepth) {
      throw fjsi::JSINativeException(
          "Recursive JS exception while constructing JSError");
    }
    struct DepthGuard {
      uint32_t& depth;
      explicit DepthGuard(uint32_t& d) noexcept : depth(d) {
        ++depth;
      }
      ~DepthGuard() noexcept {
        --depth;
      }
    } guard(jsErrorDepth_);

    fjsi::Value excVal = valueFromRaw(excRaw);
    throw fjsi::JSError(*this, std::move(excVal));
  }

  void setCppExceptionAsJsError(
      ChVmState* vm,
      int32_t kind,
      const std::string& msg) noexcept {
    uint64_t errRaw = CH_ETAG_UNDEFINED;
    int32_t st = ops_.createErrorFromUtf8(
        swiftVm_,
        kind,
        reinterpret_cast<const uint8_t*>(msg.data()),
        msg.size(),
        &errRaw);
    vm->exception = (st == CH_DISPATCH_OK) ? errRaw : CH_ETAG_UNDEFINED;
  }

  // MARK: C Trampolines for HostObject, HostFunction, NativeState, MutableBuffer

  static int32_t hostObjectGetTrampoline(
      ChVmState* vm,
      void* ctx,
      uint32_t atomId,
      uint64_t* outVal) noexcept {
    auto* box = static_cast<HostObjectBox*>(ctx);
    auto* rt = box->rt;
    try {
      fjsi::PropNameID prop =
          make<fjsi::PropNameID>(rt->pool_->allocPropNameID(atomId));
      fjsi::Value res = box->ho->get(*rt, prop);
      *outVal = rt->rawFromValue(res);
      return CH_DISPATCH_OK;
    } catch (const fjsi::JSError& err) {
      vm->exception = rt->rawFromValue(err.value());
      return CH_DISPATCH_THROW;
    } catch (const std::exception& ex) {
      rt->setCppExceptionAsJsError(
          vm,
          CH_JSI_ERR_ERROR,
          std::string("Exception in HostObject::get: ") + ex.what());
      return CH_DISPATCH_THROW;
    } catch (...) {
      rt->setCppExceptionAsJsError(
          vm, CH_JSI_ERR_ERROR, "Exception in HostObject::get: <unknown>");
      return CH_DISPATCH_THROW;
    }
  }

  static int32_t hostObjectSetTrampoline(
      ChVmState* vm,
      void* ctx,
      uint32_t atomId,
      uint64_t valRaw) noexcept {
    auto* box = static_cast<HostObjectBox*>(ctx);
    auto* rt = box->rt;
    try {
      fjsi::PropNameID prop =
          make<fjsi::PropNameID>(rt->pool_->allocPropNameID(atomId));
      fjsi::Value val = rt->valueFromRaw(valRaw);
      box->ho->set(*rt, prop, val);
      return CH_DISPATCH_OK;
    } catch (const fjsi::JSError& err) {
      vm->exception = rt->rawFromValue(err.value());
      return CH_DISPATCH_THROW;
    } catch (const std::exception& ex) {
      rt->setCppExceptionAsJsError(
          vm,
          CH_JSI_ERR_ERROR,
          std::string("Exception in HostObject::set: ") + ex.what());
      return CH_DISPATCH_THROW;
    } catch (...) {
      rt->setCppExceptionAsJsError(
          vm, CH_JSI_ERR_ERROR, "Exception in HostObject::set: <unknown>");
      return CH_DISPATCH_THROW;
    }
  }

  static int32_t hostObjectKeysTrampoline(
      ChVmState* vm,
      void* ctx,
      uint64_t* outArrayRaw) noexcept {
    auto* box = static_cast<HostObjectBox*>(ctx);
    auto* rt = box->rt;
    try {
      std::vector<fjsi::PropNameID> names = box->ho->getPropertyNames(*rt);
      fjsi::Array arr = rt->createArray(names.size());
      for (size_t i = 0; i < names.size(); ++i) {
        std::string keyUtf8 = rt->utf8(names[i]);
        fjsi::String s = rt->createStringFromUtf8(
            reinterpret_cast<const uint8_t*>(keyUtf8.data()), keyUtf8.size());
        arr.setValueAtIndex(*rt, i, s);
      }
      *outArrayRaw = rawOf(arr);
      return CH_DISPATCH_OK;
    } catch (const fjsi::JSError& err) {
      vm->exception = rt->rawFromValue(err.value());
      return CH_DISPATCH_THROW;
    } catch (const std::exception& ex) {
      rt->setCppExceptionAsJsError(
          vm,
          CH_JSI_ERR_ERROR,
          std::string("Exception in HostObject::getPropertyNames: ") +
              ex.what());
      return CH_DISPATCH_THROW;
    } catch (...) {
      rt->setCppExceptionAsJsError(
          vm,
          CH_JSI_ERR_ERROR,
          "Exception in HostObject::getPropertyNames: <unknown>");
      return CH_DISPATCH_THROW;
    }
  }

  static void hostObjectReleaseTrampoline(void* ctx) noexcept {
    delete static_cast<HostObjectBox*>(ctx);
  }

  static int32_t hostFunctionCallTrampoline(
      ChVmState* vm,
      void* ctx,
      uint64_t thisRaw,
      const uint64_t* args,
      uint32_t argc,
      uint64_t* outVal) noexcept {
    auto* box = static_cast<HostFunctionBox*>(ctx);
    auto* rt = box->rt;
    try {
      fjsi::Value thisVal = rt->valueFromRaw(thisRaw);
      constexpr uint32_t kInlineArgs = 8;
      if (argc <= kInlineArgs) {
        alignas(fjsi::Value) unsigned char storage[kInlineArgs * sizeof(fjsi::Value)];
        auto* argPtr = reinterpret_cast<fjsi::Value*>(storage);
        uint32_t constructed = 0;
        struct StackArgsGuard {
          fjsi::Value* ptr;
          uint32_t& count;
          ~StackArgsGuard() noexcept {
            for (uint32_t i = count; i > 0; --i) {
              ptr[i - 1].~Value();
            }
          }
        } guard{argPtr, constructed};
        if (args) {
          for (uint32_t i = 0; i < argc; ++i) {
            new (&argPtr[i]) fjsi::Value(rt->valueFromRaw(args[i]));
            ++constructed;
          }
        }
        fjsi::Value ret = box->fn(
            *rt,
            thisVal,
            argc == 0 ? nullptr : argPtr,
            static_cast<size_t>(argc));
        *outVal = rt->rawFromValue(ret);
        return CH_DISPATCH_OK;
      }
      std::vector<fjsi::Value> argVals;
      argVals.reserve(argc);
      if (args) {
        for (uint32_t i = 0; i < argc; ++i) {
          argVals.push_back(rt->valueFromRaw(args[i]));
        }
      }
      fjsi::Value ret = box->fn(
          *rt,
          thisVal,
          argVals.empty() ? nullptr : argVals.data(),
          static_cast<size_t>(argc));
      *outVal = rt->rawFromValue(ret);
      return CH_DISPATCH_OK;
    } catch (const fjsi::JSError& err) {
      vm->exception = rt->rawFromValue(err.value());
      return CH_DISPATCH_THROW;
    } catch (const std::exception& ex) {
      rt->setCppExceptionAsJsError(
          vm,
          CH_JSI_ERR_ERROR,
          std::string("Exception in HostFunction: ") + ex.what());
      return CH_DISPATCH_THROW;
    } catch (...) {
      rt->setCppExceptionAsJsError(
          vm, CH_JSI_ERR_ERROR, "Exception in HostFunction: <unknown>");
      return CH_DISPATCH_THROW;
    }
  }

  static void hostFunctionReleaseTrampoline(void* ctx) noexcept {
    delete static_cast<HostFunctionBox*>(ctx);
  }

  static void nativeStateReleaseTrampoline(void* ctx) noexcept {
    delete static_cast<NativeStateBox*>(ctx);
  }

  static void mutableBufferDeallocTrampoline(void* ctx) noexcept {
    delete static_cast<MutableBufferBox*>(ctx);
  }

  ChJsiBridgeOps ops_{};
  void* swiftVm_ = nullptr;
  ChVmState* vmState_ = nullptr;
  bool gcStress_ = false;
  uint8_t threadSafetyMode_ = 0;
  uint32_t jsErrorDepth_ = 0;
  std::unique_ptr<ChJsiHandlePool> pool_;
  std::unique_ptr<ChamoisInstrumentation> instrumentation_;
  std::mutex runtimeDataMutex_;
  std::unordered_map<
      fjsi::UUID,
      std::pair<const void*, void (*)(const void*)>,
      fjsi::UUID::Hash>
      runtimeData_;
};

} // namespace

std::unique_ptr<facebook::jsi::Runtime> makeChamoisJSIRuntime(
    const ChJsiRuntimeConfig& config) {
  return std::make_unique<ChamoisJSIRuntime>(config);
}

} // namespace chamois::jsi

extern "C" {

void* chamois_jsi_runtime_create(const ChJsiRuntimeConfig* config) {
  ChJsiRuntimeConfig cfg{};
  if (config) {
    cfg = *config;
  }
  return chamois::jsi::makeChamoisJSIRuntime(cfg).release();
}

void chamois_jsi_runtime_destroy(void* runtime) {
  delete static_cast<facebook::jsi::Runtime*>(runtime);
}

} // extern "C"
