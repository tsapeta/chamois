#include "ChamoisJSIBridge.h"
#include "ChamoisJSIRuntime.h"

#include <cstdlib>
#include <iostream>
#include <string>
#include <thread>
#include <vector>

#include <jsi/test/testlib.cpp>

// Chamois-specific tests for the direct C++ -> JS call path (chamois_jsi_call_fast) and its
// fallback to the Swift call path. They run on every runtime from runtimeGenerators(), so with
// CHAMOIS_JSI_GC_STRESS=1 they also run with a minor GC on every allocation.

TEST_P(JSITest, ChamoisBytecodeFile) {
  // evaluateJavaScript and prepareJavaScript take a `.chbc` bytecode file as well as source. The
  // script runs twice, so it declares no top-level `class`.
  const std::string src =
      "var chbcLog = [];"
      "var P = class { constructor(x) { this.x = x; } twice() { return () => this.x * 2; } };"
      "chbcLog.push([1, 2, 3].map(function (x) { return new P(x).twice()(); }).join(','));"
      "chbcLog.push('caf\\u00e9 \\u{1F600}'.length);"
      "chbcLog.join('|')";
  uint8_t* bytes = nullptr;
  size_t len = 0;
  EXPECT_EQ(
      chamois_jsi_compile_bytecode(
          reinterpret_cast<const uint8_t*>(src.data()), src.size(), "bytecode.js", &bytes, &len),
      1);
  const std::string chbc(reinterpret_cast<const char*>(bytes), len);
  free(bytes);
  EXPECT_EQ(chbc.compare(0, 4, "CHBC"), 0);

  EXPECT_EQ(
      rt.evaluateJavaScript(std::make_shared<StringBuffer>(chbc), "bytecode.chbc")
          .getString(rt)
          .utf8(rt),
      "2,4,6|7");
  auto prepared = rt.prepareJavaScript(std::make_shared<StringBuffer>(chbc), "bytecode.chbc");
  EXPECT_EQ(rt.evaluatePreparedJavaScript(prepared).getString(rt).utf8(rt), "2,4,6|7");

  // A damaged file is an error, not a crash.
  EXPECT_THROW(
      rt.evaluateJavaScript(std::make_shared<StringBuffer>(chbc.substr(0, chbc.size() / 2)), "half.chbc"),
      JSIException);
  std::string flipped = chbc;
  flipped[flipped.size() - 5] ^= 0x40;
  EXPECT_THROW(rt.evaluateJavaScript(std::make_shared<StringBuffer>(flipped), "flipped.chbc"), JSIException);

  // A compile error comes back as a message.
  const std::string broken = "var = 1;";
  EXPECT_EQ(
      chamois_jsi_compile_bytecode(
          reinterpret_cast<const uint8_t*>(broken.data()), broken.size(), nullptr, &bytes, &len),
      0);
  EXPECT_NE(std::string(reinterpret_cast<const char*>(bytes)).find("Parse"), std::string::npos);
  free(bytes);

  // Zero-copy .chbc v2 buffer pinning: a closure returned by evaluateJavaScript keeps the
  // jsi::Buffer alive after the caller drops its own shared_ptr, so lazy preparation, constants,
  // and external long strings still work after the caller releases the buffer.
  const std::string bigLiteral =
      "chamois_pinned_jsi_buffer_0123456789_0123456789_0123456789_0123456789_end";
  const std::string lazySrc =
      "var bigStr = '" + bigLiteral + "';"
      "function coldFn(x) { return bigStr.length + x + 3.5; }"
      "coldFn;";
  EXPECT_EQ(
      chamois_jsi_compile_bytecode(
          reinterpret_cast<const uint8_t*>(lazySrc.data()), lazySrc.size(), "pinned.js", &bytes, &len),
      1);
  struct TrackedBuffer final : public Buffer {
    std::vector<uint8_t> storage;
    std::shared_ptr<bool> alive;
    TrackedBuffer(const uint8_t* p, size_t n, std::shared_ptr<bool> flag)
        : storage(p, p + n), alive(std::move(flag)) {
      *alive = true;
    }
    ~TrackedBuffer() override { *alive = false; }
    size_t size() const override { return storage.size(); }
    const uint8_t* data() const override { return storage.data(); }
  };
  auto bufferAlive = std::make_shared<bool>(false);
  bool wasAligned = false;
  {
    auto ownedRt = chamois::jsi::makeChamoisJSIRuntime();
    Value fnVal = Value::undefined();
    {
      auto buf = std::make_shared<TrackedBuffer>(bytes, len, bufferAlive);
      free(bytes);
      wasAligned = (reinterpret_cast<uintptr_t>(buf->data()) & 7u) == 0u;
      fnVal = ownedRt->evaluateJavaScript(buf, "pinned.chbc");
    }
    // Caller dropped `buf`; Chamois's MappedBytecodeImage keeps aligned buffers pinned zero-copy.
    if (wasAligned) {
      EXPECT_TRUE(*bufferAlive);
    }
    Function coldFn = fnVal.asObject(*ownedRt).asFunction(*ownedRt);
    EXPECT_EQ(coldFn.call(*ownedRt, 10).getNumber(), static_cast<double>(bigLiteral.size()) + 13.5);
  }
  // Destroying the runtime releases the pinned jsi::Buffer cleanly (no leaks).
  EXPECT_FALSE(*bufferAlive);
}

TEST_P(JSITest, ChamoisDirectCallArgumentsAndThis) {
  Function sum = function("function(a, b, c) { return a + b + (c === undefined ? 100 : c); }");
  EXPECT_EQ(sum.call(rt, 1, 2, 3).getNumber(), 6);
  EXPECT_EQ(sum.call(rt, 1, 2).getNumber(), 103);

  Function argCount = function("function() { return arguments.length * 1000 + arguments[arguments.length - 1]; }");
  EXPECT_EQ(argCount.call(rt, 7, 8, 9).getNumber(), 3009);
  // More arguments than the callee has registers: this takes the Swift path.
  std::vector<Value> many;
  for (int i = 0; i < 40; i++) {
    many.emplace_back(i);
  }
  EXPECT_EQ(
      argCount.call(rt, static_cast<const Value*>(many.data()), many.size()).getNumber(),
      40039);

  Function sloppyThis = function("function() { return this === globalThis; }");
  EXPECT_TRUE(sloppyThis.call(rt).getBool());
  Function strictThis = function("function() { 'use strict'; return this === undefined; }");
  EXPECT_TRUE(strictThis.call(rt).getBool());
  Object receiver(rt);
  receiver.setProperty(rt, "x", 41);
  Function readThis = function("function(d) { return this.x + d; }");
  EXPECT_EQ(readThis.callWithThis(rt, receiver, 1).getNumber(), 42);
}

TEST_P(JSITest, ChamoisDirectCallExceptions) {
  Function throwsError = function("function(m) { throw new TypeError('bad ' + m); }");
  bool caught = false;
  try {
    throwsError.call(rt, String::createFromAscii(rt, "arg"));
  } catch (const JSError& e) {
    caught = true;
    EXPECT_TRUE(e.getMessage().find("bad arg") != std::string::npos);
  }
  EXPECT_TRUE(caught);

  Function throwsNumber = function("function() { throw 42; }");
  caught = false;
  try {
    throwsNumber.call(rt);
  } catch (const JSError& e) {
    caught = true;
    EXPECT_TRUE(e.value().isNumber());
    EXPECT_EQ(e.value().getNumber(), 42);
  }
  EXPECT_TRUE(caught);

  // A class constructor called without `new` throws a TypeError (the Swift path reports it).
  Function klass = function("class K { constructor() { this.v = 1; } }");
  EXPECT_THROW(klass.call(rt), JSError);
  EXPECT_EQ(klass.callAsConstructor(rt).getObject(rt).getProperty(rt, "v").getNumber(), 1);

  // The runtime stays usable after the exceptions.
  Function add = function("function(a, b) { return a + b; }");
  EXPECT_EQ(add.call(rt, 20, 22).getNumber(), 42);
}

TEST_P(JSITest, ChamoisDirectCallNestedDepthLimit) {
  // JS -> C++ host function -> JS recursion. The C fast path and the Swift path share one depth
  // counter, so unbounded recursion ends with a JS exception instead of a native stack overflow.
  rt.global().setProperty(
      rt,
      "reenter",
      Function::createFromHostFunction(
          rt,
          PropNameID::forAscii(rt, "reenter"),
          1,
          [](Runtime& r, const Value&, const Value* args, size_t) -> Value {
            Function f = r.global().getPropertyAsFunction(r, "recurse");
            return f.call(r, args[0].getNumber() + 1);
          }));
  eval("var recurse = function(n) { return n >= globalThis.limit ? n : reenter(n); };");

  rt.global().setProperty(rt, "limit", 20);
  Function recurse = rt.global().getPropertyAsFunction(rt, "recurse");
  EXPECT_EQ(recurse.call(rt, 0).getNumber(), 20);

  rt.global().setProperty(rt, "limit", 1000000);
  EXPECT_THROW(recurse.call(rt, 0), JSError);

  // The depth counter is balanced again after the unwinding.
  rt.global().setProperty(rt, "limit", 30);
  EXPECT_EQ(recurse.call(rt, 0).getNumber(), 30);
  for (int i = 0; i < 3; i++) {
    rt.global().setProperty(rt, "limit", 1000000);
    EXPECT_THROW(recurse.call(rt, 0), JSError);
  }
  rt.global().setProperty(rt, "limit", 40);
  EXPECT_EQ(recurse.call(rt, 0).getNumber(), 40);
}

TEST_P(JSITest, ChamoisDirectCallRootsArgumentsAcrossGC) {
  // The callee allocates before it reads its heap arguments; the arguments must survive any GC.
  Function build = function(
      "function(obj, str, n) {"
      "  var keep = [];"
      "  for (var i = 0; i < n; i++) keep.push({ i: i, s: 'v' + i });"
      "  return obj.base + str.length + keep[n - 1].i + keep.length;"
      "}");
  for (int round = 0; round < 20; round++) {
    Object obj(rt);
    obj.setProperty(rt, "base", 1000);
    String str = String::createFromAscii(rt, "hello");
    EXPECT_EQ(build.call(rt, obj, str, 200).getNumber(), 1000 + 5 + 199 + 200);
  }
  Function makeObj = function("function(k) { var o = { k: k, list: [k, k + 1] }; return o; }");
  for (int i = 0; i < 50; i++) {
    Object o = makeObj.call(rt, i).getObject(rt);
    EXPECT_EQ(o.getProperty(rt, "k").getNumber(), i);
    EXPECT_EQ(o.getProperty(rt, "list").getObject(rt).getArray(rt).size(rt), 2u);
  }
}

// The handle pool takes releases from any thread on a lock-free list and reuses those slots on
// the allocating thread. These tests release values on other threads while this thread keeps
// allocating and collecting, and check that the values this thread keeps stay intact.
TEST_P(JSITest, ChamoisHandlesReleasedOnOtherThreads) {
  Function makeObj = function("function(k) { return { k: k, s: 'v' + k }; }");
  for (int round = 0; round < 12; round++) {
    std::vector<Value> batch;
    std::vector<Value> keep;
    for (int i = 0; i < 400; i++) {
      batch.push_back(makeObj.call(rt, i));
      if (i % 40 == 0) {
        keep.emplace_back(rt, batch.back());
      }
    }
    std::vector<Object> objects;
    for (int i = 0; i < 200; i++) {
      objects.emplace_back(rt);
    }
    std::thread releaser([b = std::move(batch), o = std::move(objects)]() mutable {
      b.clear();
      o.clear();
    });
    for (int i = 0; i < 3000; i++) {
      String s = String::createFromAscii(rt, "temporary", 9);
      Object o(rt);
      o.setProperty(rt, "s", s);
      if (i % 1000 == 999) {
        rt.instrumentation().collectGarbage("test");
      }
    }
    releaser.join();
    rt.instrumentation().collectGarbage("test");
    for (size_t j = 0; j < keep.size(); j++) {
      Object o = keep[j].getObject(rt);
      EXPECT_EQ(o.getProperty(rt, "k").getNumber(), static_cast<double>(j * 40));
      EXPECT_EQ(
          o.getProperty(rt, "s").getString(rt).utf8(rt),
          "v" + std::to_string(j * 40));
    }
  }
}

TEST_P(JSITest, ChamoisWeakObjectsReleasedOnOtherThreads) {
  std::vector<Object> strong;
  std::vector<WeakObject> weak;
  for (int i = 0; i < 300; i++) {
    Object o(rt);
    o.setProperty(rt, "i", i);
    weak.emplace_back(rt, o);
    strong.push_back(std::move(o));
  }
  // Release every other weak handle on another thread; the slots come back through allocation.
  std::vector<WeakObject> dropped;
  std::vector<WeakObject> kept;
  for (size_t i = 0; i < weak.size(); i++) {
    if (i % 2 == 0) {
      dropped.push_back(std::move(weak[i]));
    } else {
      kept.push_back(std::move(weak[i]));
    }
  }
  weak.clear();
  std::thread releaser([d = std::move(dropped)]() mutable { d.clear(); });
  releaser.join();
  for (int i = 0; i < 5000; i++) {
    Object o(rt);
  }
  rt.instrumentation().collectGarbage("test");
  for (size_t j = 0; j < kept.size(); j++) {
    Value v = kept[j].lock(rt);
    EXPECT_TRUE(v.isObject());
    if (v.isObject()) {
      EXPECT_EQ(v.getObject(rt).getProperty(rt, "i").getNumber(), static_cast<double>(2 * j + 1));
    }
  }
}

// Handles may outlive their runtime; the pool stays until the last one goes, on any thread.
TEST_P(JSITest, ChamoisHandlesOutliveRuntime) {
  for (uint8_t mode = 0; mode <= 2; mode++) {
    std::vector<Value> values;
    std::vector<PropNameID> names;
    std::vector<WeakObject> weak;
    {
      ChJsiRuntimeConfig cfg{};
      cfg.threadSafetyMode = mode;
      std::unique_ptr<Runtime> owned = chamois::jsi::makeChamoisJSIRuntime(cfg);
      Runtime& r = *owned;
      for (int i = 0; i < 50; i++) {
        Object o(r);
        o.setProperty(r, "i", i);
        weak.emplace_back(r, o);
        values.emplace_back(r, o);
        values.emplace_back(r, String::createFromAscii(r, "outlives", 8));
        names.push_back(PropNameID::forAscii(r, "name" + std::to_string(i)));
        Object temp(r);
      }
    }
    std::thread releaser([v = std::move(values)]() mutable { v.clear(); });
    releaser.join();
    names.clear();
    weak.clear();
  }
}

// Thread-safety modes 1 and 2 allocate handles under the pool lock.
TEST_P(JSITest, ChamoisHandlesInCheckedThreadModes) {
  for (uint8_t mode = 1; mode <= 2; mode++) {
    ChJsiRuntimeConfig cfg{};
    cfg.threadSafetyMode = mode;
    std::unique_ptr<Runtime> owned = chamois::jsi::makeChamoisJSIRuntime(cfg);
    Runtime& r = *owned;
    std::vector<Value> keep;
    for (int round = 0; round < 4; round++) {
      std::vector<Value> batch;
      for (int i = 0; i < 1500; i++) {
        Object o(r);
        o.setProperty(r, "i", i);
        if (i % 100 == 0) {
          keep.emplace_back(r, o);
        }
        batch.emplace_back(r, String::createFromAscii(r, "checked", 7));
      }
      std::thread releaser([b = std::move(batch)]() mutable { b.clear(); });
      releaser.join();
      r.instrumentation().collectGarbage("test");
    }
    for (size_t j = 0; j < keep.size(); j++) {
      EXPECT_EQ(
          keep[j].getObject(r).getProperty(r, "i").getNumber(),
          static_cast<double>((j % 15) * 100));
    }
  }
}

namespace facebook::jsi {

std::vector<RuntimeFactory> runtimeGenerators() {
  std::vector<RuntimeFactory> factories;
  bool includeStress = false;
  if (const char* env = std::getenv("CHAMOIS_JSI_GC_STRESS")) {
    includeStress = (std::string(env) == "1");
  }
  factories.push_back([]() -> std::shared_ptr<Runtime> {
    ChJsiRuntimeConfig cfg{};
    return chamois::jsi::makeChamoisJSIRuntime(cfg);
  });
  if (includeStress) {
    factories.push_back([]() -> std::shared_ptr<Runtime> {
      ChJsiRuntimeConfig cfg{};
      cfg.gcStress = 1;
      return chamois::jsi::makeChamoisJSIRuntime(cfg);
    });
  }
  return factories;
}

} // namespace facebook::jsi

int main(int argc, char** argv) {
  std::string filter;
  for (int i = 1; i < argc; ++i) {
    std::string arg(argv[i]);
    if (arg == "--filter" && i + 1 < argc) {
      filter = argv[++i];
    } else if (arg.rfind("--filter=", 0) == 0) {
      filter = arg.substr(9);
    }
  }

  int passed = 0;
  int failed = 0;
  std::vector<std::string> failedNames;

  for (const auto& inst : ::testing::paramInstanceRegistry()) {
    inst.runAll(filter, passed, failed, failedNames);
  }

  std::cout << "\n========================================\n";
  std::cout << "Chamois JSI Conformance: " << passed << " passed, " << failed
            << " failed (total " << (passed + failed) << ")\n";
  if (!failedNames.empty()) {
    std::cout << "Failed tests:\n";
    for (const auto& name : failedNames) {
      std::cout << "  - " << name << "\n";
    }
  }
  return failed == 0 ? 0 : 1;
}
