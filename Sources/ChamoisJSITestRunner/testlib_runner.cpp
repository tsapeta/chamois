#include "ChamoisJSIBridge.h"
#include "ChamoisJSIRuntime.h"

#include <chrono>
#include <cstdlib>
#include <iostream>
#include <mutex>
#include <string>
#include <string_view>
#include <thread>
#include <vector>

#include <jsi/decorator.h>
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

  // The bundle of an app with Hermes: the error says so, and is not a syntax error of the file.
  const std::string hermes("\xC6\x1F\xBC\x03\xC1\x03\x19\x1F\x63\x00\x00\x00", 12);
  std::string message;
  try {
    rt.evaluateJavaScript(std::make_shared<StringBuffer>(hermes), "main.jsbundle");
  } catch (const JSIException& error) {
    message = error.what();
  }
  EXPECT_NE(message.find("main.jsbundle is Hermes bytecode"), std::string::npos);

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

// The debugger session of a runtime: breakpoints, steps, console messages, pause from a second
// thread, and breakpoints that go to the next runtime (a reload).
namespace {

struct InspectorTestClient {
  std::mutex mutex;
  std::vector<std::string> messages;
  // The requests to send at each `Debugger.paused` event, in order.
  std::vector<std::vector<std::string>> onPause;
  size_t pauseCount = 0;
  chamois::jsi::InspectorClient* client = nullptr;
  int nextId = 100;

  std::string request(const std::string& method, const std::string& params = "{}") {
    return "{\"id\":" + std::to_string(nextId++) + ",\"method\":\"" + method +
        "\",\"params\":" + params + "}";
  }

  void onMessage(std::string_view json) {
    std::vector<std::string> toSend;
    {
      std::lock_guard<std::mutex> lock(mutex);
      messages.emplace_back(json);
      if (json.find("\"Debugger.paused\"") != std::string_view::npos) {
        toSend = pauseCount < onPause.size()
            ? onPause[pauseCount]
            : std::vector<std::string>{request("Debugger.resume")};
        pauseCount++;
      }
    }
    for (const auto& r : toSend) {
      client->dispatch(r);
    }
  }

  std::vector<std::string> withText(const std::string& text) {
    std::lock_guard<std::mutex> lock(mutex);
    std::vector<std::string> out;
    for (const auto& m : messages) {
      if (m.find(text) != std::string::npos) {
        out.push_back(m);
      }
    }
    return out;
  }
};

// The text of a string field of a JSON message, or "".
std::string jsonStringField(const std::string& json, const std::string& key) {
  const std::string needle = "\"" + key + "\":\"";
  size_t at = json.find(needle);
  if (at == std::string::npos) {
    return "";
  }
  at += needle.size();
  size_t end = json.find('"', at);
  return end == std::string::npos ? "" : json.substr(at, end - at);
}

const char* kInspectorScript =
    "function add(a, b) {\n"
    "  const s = a + b;\n"
    "  return s;\n"
    "}\n"
    "var total = 0;\n"
    "for (var i = 0; i < 3; i++) { total = add(total, i); }\n"
    "total;\n";

} // namespace

TEST_P(JSITest, ChamoisInspector) {
  ChJsiRuntimeConfig cfg{};
  cfg.debugStatements = 1;
  if (const char* env = std::getenv("CHAMOIS_JSI_GC_STRESS")) {
    cfg.gcStress = std::string(env) == "1" ? 1 : 0;
  }
  EXPECT_FALSE(chamois::jsi::makeChamoisJSIRuntime()->isInspectable());
  EXPECT_TRUE(chamois::jsi::InspectorClient::handles("Debugger.pause"));
  EXPECT_FALSE(chamois::jsi::InspectorClient::handles("Page.reload"));

  std::string exported;
  {
    std::unique_ptr<Runtime> owned = chamois::jsi::makeChamoisJSIRuntime(cfg);
    Runtime& r = *owned;
    EXPECT_TRUE(r.isInspectable());

    InspectorTestClient test;
    chamois::jsi::InspectorClient::Options options;
    options.executionContextId = 3;
    options.executionContextName = "main";
    auto client = chamois::jsi::InspectorClient::connect(
        r, options, [&test](std::string_view json) { test.onMessage(json); });
    EXPECT_TRUE(client != nullptr);
    test.client = client.get();

    EXPECT_FALSE(client->dispatch("not json"));
    EXPECT_TRUE(client->dispatch(test.request("Runtime.enable")));
    EXPECT_TRUE(client->dispatch(test.request("Debugger.enable")));
    EXPECT_TRUE(client->dispatch(test.request(
        "Debugger.setBreakpointByUrl", "{\"url\":\"app.js\",\"lineNumber\":1}")));
    // Nothing runs before the JS thread drains.
    EXPECT_EQ(test.messages.size(), 0u);
    chamois::jsi::drainInspector(r);
    EXPECT_EQ(test.withText("\"Runtime.executionContextCreated\"").size(), 1u);
    EXPECT_TRUE(test.withText("\"Runtime.executionContextCreated\"")[0].find("\"name\":\"main\"") != std::string::npos);

    // Pause 1: the breakpoint in add. Pause 2: the next statement. Then breakpoints off.
    test.onPause = {
        {test.request("Debugger.stepOver")},
        {test.request("Debugger.setBreakpointsActive", "{\"active\":false}"),
         test.request("Debugger.resume")},
    };
    Value result = r.evaluateJavaScript(std::make_unique<StringBuffer>(kInspectorScript), "app.js");
    EXPECT_EQ(result.getNumber(), 3);
    auto pauses = test.withText("\"Debugger.paused\"");
    EXPECT_EQ(pauses.size(), 2u);
    if (pauses.size() == 2) {
      EXPECT_TRUE(pauses[0].find("\"reason\":\"breakpoint\"") != std::string::npos);
      EXPECT_TRUE(pauses[0].find("\"functionName\":\"add\"") != std::string::npos);
      EXPECT_TRUE(pauses[0].find("\"lineNumber\":1") != std::string::npos);
      EXPECT_TRUE(pauses[1].find("\"reason\":\"step\"") != std::string::npos);
      EXPECT_TRUE(pauses[1].find("\"lineNumber\":2") != std::string::npos);
    }
    EXPECT_EQ(test.withText("\"Debugger.breakpointResolved\"").size(), 1u);

    // The client can read the source of the script.
    auto parsed = test.withText("\"Debugger.scriptParsed\"");
    EXPECT_EQ(parsed.size(), 1u);
    if (!parsed.empty()) {
      EXPECT_EQ(jsonStringField(parsed[0], "url"), std::string("app.js"));
      client->dispatch(test.request(
          "Debugger.getScriptSource", "{\"scriptId\":\"" + jsonStringField(parsed[0], "scriptId") + "\"}"));
      chamois::jsi::drainInspector(r);
      EXPECT_EQ(test.withText("function add(a, b)").size(), 1u);
    }

    // A console call with a string and an object.
    {
      Object obj(r);
      obj.setProperty(r, "answer", 42);
      Value args[2] = {Value(r, String::createFromAscii(r, "hello")), Value(r, obj)};
      chamois::jsi::addInspectorConsoleMessage(r, "warning", args, 2, 1234.0);
    }
    r.instrumentation().collectGarbage("test");
    auto consoleEvents = test.withText("\"Runtime.consoleAPICalled\"");
    EXPECT_EQ(consoleEvents.size(), 1u);
    if (!consoleEvents.empty()) {
      EXPECT_TRUE(consoleEvents[0].find("\"type\":\"warning\"") != std::string::npos);
      EXPECT_TRUE(consoleEvents[0].find("\"value\":\"hello\"") != std::string::npos);
      EXPECT_TRUE(consoleEvents[0].find("\"executionContextId\":3") != std::string::npos);
      std::string objectId = jsonStringField(consoleEvents[0], "objectId");
      EXPECT_FALSE(objectId.empty());
      client->dispatch(test.request("Runtime.getProperties", "{\"objectId\":\"" + objectId + "\"}"));
      chamois::jsi::drainInspector(r);
      EXPECT_EQ(test.withText("\"name\":\"answer\"").size(), 1u);
    }

    // Debugger.pause from a second thread stops JS that runs. At the pause, the client ends
    // the loop with Runtime.evaluate.
    client->dispatch(test.request("Debugger.setBreakpointsActive", "{\"active\":true}"));
    chamois::jsi::drainInspector(r);
    test.onPause = {{}, {},
        {test.request("Runtime.evaluate", "{\"expression\":\"globalThis.stopLoop = true; 1\"}"),
         test.request("Debugger.resume")}};
    std::thread pauser([&]() {
      std::this_thread::sleep_for(std::chrono::milliseconds(50));
      client->dispatch(test.request("Debugger.pause"));
    });
    Value loops = r.evaluateJavaScript(
        std::make_unique<StringBuffer>(
            "globalThis.stopLoop = false;\nvar n = 0;\nwhile (!globalThis.stopLoop && n < 2000000000) { n++; }\nn;\n"),
        "loop.js");
    pauser.join();
    EXPECT_TRUE(loops.getNumber() > 0 && loops.getNumber() < 2000000000.0);
    EXPECT_EQ(test.withText("\"Debugger.paused\"").size(), 3u);

    exported = client->exportState();
    EXPECT_TRUE(exported.find("app.js") != std::string::npos);

    // A second client gets the events too. A client that leaves gets no more messages.
    InspectorTestClient second;
    auto secondClient = chamois::jsi::InspectorClient::connect(
        r, {}, [&second](std::string_view json) { second.onMessage(json); });
    second.client = secondClient.get();
    secondClient->dispatch(second.request("Runtime.enable"));
    chamois::jsi::drainInspector(r);
    size_t secondCount = second.messages.size();
    EXPECT_TRUE(secondCount >= 2u);
    secondClient->disconnect();
    Value none[1] = {Value(1)};
    chamois::jsi::addInspectorConsoleMessage(r, "log", none, 1);
    EXPECT_EQ(second.messages.size(), secondCount);
    EXPECT_EQ(test.withText("\"Runtime.consoleAPICalled\"").size(), 2u);
  }

  // The next runtime (a reload): the domains and the breakpoints of the client come back with
  // no request from the client.
  {
    std::unique_ptr<Runtime> owned = chamois::jsi::makeChamoisJSIRuntime(cfg);
    Runtime& r = *owned;
    InspectorTestClient test;
    chamois::jsi::InspectorClient::Options options;
    options.enableRuntimeDomain = true;
    options.enableDebuggerDomain = true;
    options.importedState = exported;
    auto client = chamois::jsi::InspectorClient::connect(
        r, options, [&test](std::string_view json) { test.onMessage(json); });
    test.client = client.get();
    chamois::jsi::drainInspector(r);
    EXPECT_EQ(test.withText("\"Runtime.executionContextCreated\"").size(), 1u);
    // Events only: no response message.
    EXPECT_EQ(test.withText("\"result\":").size(), 0u);

    Value result = r.evaluateJavaScript(std::make_unique<StringBuffer>(kInspectorScript), "app.js");
    EXPECT_EQ(result.getNumber(), 3);
    // One pause for each call of add.
    EXPECT_EQ(test.withText("\"reason\":\"breakpoint\"").size(), 3u);

    // A client can outlive its runtime. The session of a destroyed runtime refuses requests.
    owned.reset();
    EXPECT_FALSE(client->dispatch(test.request("Runtime.evaluate", "{\"expression\":\"1\"}")));
    client->exportState();
    client.reset();
  }

  // A runtime that is destroyed while a client is connected and has requests in its queue.
  {
    std::unique_ptr<Runtime> owned = chamois::jsi::makeChamoisJSIRuntime(cfg);
    InspectorTestClient test;
    auto client = chamois::jsi::InspectorClient::connect(
        *owned, {}, [&test](std::string_view json) { test.onMessage(json); });
    test.client = client.get();
    client->dispatch(test.request("Runtime.enable"));
    owned.reset();
    EXPECT_EQ(test.messages.size(), 0u);
  }
}

TEST_P(JSITest, ChamoisFastPathParityAndGC) {
  // 1. Date constructor, instanceOf, getTime, and Date.parse fast paths
  Function dateCtor = rt.global().getPropertyAsFunction(rt, "Date");
  Function dateGetTime =
      dateCtor.getPropertyAsObject(rt, "prototype").getPropertyAsFunction(rt, "getTime");
  Function dateParse = dateCtor.getPropertyAsFunction(rt, "parse");

  Object d1 = dateCtor.callAsConstructor(rt, 1700000000123.0).getObject(rt);
  EXPECT_TRUE(d1.instanceOf(rt, dateCtor));
  EXPECT_EQ(dateGetTime.callWithThis(rt, d1).getNumber(), 1700000000123.0);

  Object dNan = dateCtor.callAsConstructor(rt, 9e15).getObject(rt);
  EXPECT_TRUE(dNan.instanceOf(rt, dateCtor));
  EXPECT_TRUE(std::isnan(dateGetTime.callWithThis(rt, dNan).getNumber()));

  Object plain(rt);
  EXPECT_FALSE(plain.instanceOf(rt, dateCtor));

  EXPECT_EQ(
      dateParse.call(rt, String::createFromUtf8(rt, "2025-01-15T12:30:45.678Z")).getNumber(),
      1736944245678.0);
  EXPECT_EQ(
      dateParse.call(rt, String::createFromUtf8(rt, "2025-01-15T14:30:45.678+02:00")).getNumber(),
      1736944245678.0);
  EXPECT_EQ(
      dateParse.call(rt, String::createFromUtf8(rt, "1970-01-01")).getNumber(),
      0.0);
  EXPECT_TRUE(std::isnan(
      dateParse.call(rt, String::createFromUtf8(rt, "not-a-date")).getNumber()));

  // 2. BigInt(str) fast path + slow path parity
  Function bigIntCtor = rt.global().getPropertyAsFunction(rt, "BigInt");
  EXPECT_EQ(bigIntCtor.call(rt, String::createFromAscii(rt, "42")).getBigInt(rt).asInt64(rt), 42);
  EXPECT_EQ(bigIntCtor.call(rt, String::createFromAscii(rt, " -98765432101234567 ")).getBigInt(rt).asInt64(rt), -98765432101234567LL);
  EXPECT_EQ(bigIntCtor.call(rt, String::createFromAscii(rt, "-0")).getBigInt(rt).asInt64(rt), 0);
  EXPECT_EQ(bigIntCtor.call(rt, String::createFromAscii(rt, "   ")).getBigInt(rt).asInt64(rt), 0);
  EXPECT_EQ(bigIntCtor.call(rt, String::createFromAscii(rt, "0xff")).getBigInt(rt).asInt64(rt), 255);
  EXPECT_THROW(bigIntCtor.call(rt, String::createFromAscii(rt, "12x")), JSError);

  // 3. Inline small Uint8Array across minor + major GC and ArrayBuffer.prototype.transfer
  Uint8Array ta(rt, 16);
  {
    ArrayBuffer ab = ta.buffer(rt);
    uint8_t* ptr = ab.data(rt);
    for (int i = 0; i < 16; ++i) ptr[i] = static_cast<uint8_t>(i * 7 + 3);
  }
  // Force nursery pressure + major GC so the inline ArrayBuffer relocates and fixes up `data`.
  for (int i = 0; i < 2000; ++i) {
    Object tmp(rt);
    tmp.setProperty(rt, "v", i);
  }
  rt.instrumentation().collectGarbage("inline-ab-major");
  {
    ArrayBuffer ab = ta.buffer(rt);
    EXPECT_EQ(ab.size(rt), 16u);
    const uint8_t* ptr = ab.data(rt);
    for (int i = 0; i < 16; ++i) {
      EXPECT_EQ(ptr[i], static_cast<uint8_t>(i * 7 + 3));
    }
  }
  rt.global().setProperty(rt, "__ch_inline_ta", ta);
  EXPECT_EQ(
      eval("var b2 = __ch_inline_ta.buffer.transfer(); __ch_inline_ta.byteLength * 1000 + new Uint8Array(b2)[5]").getNumber(),
      38.0);
  rt.instrumentation().collectGarbage("inline-ab-post-detach");

  // 4. Array push (in-place nursery growth + PACKED_DOUBLE upgrade + mixed push fallback)
  {
    Array dblArr(rt, 0);
    std::vector<Value> chunk;
    chunk.reserve(64);
    for (int base = 0; base < 1000; base += 64) {
      chunk.clear();
      int n = std::min(64, 1000 - base);
      for (int j = 0; j < n; ++j) chunk.emplace_back(static_cast<double>(base + j) + 0.5);
      rt.push(dblArr, chunk.data(), chunk.size());
    }
    EXPECT_EQ(dblArr.size(rt), 1000u);
    EXPECT_EQ(dblArr.getValueAtIndex(rt, 0).getNumber(), 0.5);
    EXPECT_EQ(dblArr.getValueAtIndex(rt, 999).getNumber(), 999.5);
    Value extraBool(true);
    rt.push(dblArr, &extraBool, 1);
    EXPECT_EQ(dblArr.size(rt), 1001u);
    EXPECT_TRUE(dblArr.getValueAtIndex(rt, 1000).getBool());
  }

  // 5. Reflect.defineProperty with >16-byte key (longDefineCache)
  Function reflectDefine = rt.global()
                               .getPropertyAsObject(rt, "Reflect")
                               .getPropertyAsFunction(rt, "defineProperty");
  for (int i = 0; i < 10; ++i) {
    Object o(rt);
    Object desc(rt);
    desc.setProperty(rt, "configurable", false);
    desc.setProperty(rt, "enumerable", false);
    desc.setProperty(rt, "writable", true);
    desc.setProperty(rt, "value", i);
    Value ok = reflectDefine.call(
        rt, o, String::createFromAscii(rt, "__expo_shared_object_id__"), desc);
    EXPECT_TRUE(ok.getBool());
    EXPECT_EQ(o.getProperty(rt, "__expo_shared_object_id__").getNumber(), static_cast<double>(i));
  }

  // 6. getStringData UTF-16 decoding for Polish, emoji, CJK, and >2048-byte non-ASCII
  auto checkUtf16RoundTrip = [&](const char* jsExpr, size_t expectedUnits) {
    String s = eval(jsExpr).getString(rt);
    std::u16string collected;
    rt.getStringData(s, &collected, [](void* ctx, bool ascii, const void* data, size_t num) {
      auto* out = static_cast<std::u16string*>(ctx);
      if (ascii) {
        const auto* p = static_cast<const uint8_t*>(data);
        for (size_t i = 0; i < num; ++i) out->push_back(static_cast<char16_t>(p[i]));
      } else {
        const auto* p = static_cast<const char16_t*>(data);
        out->append(p, num);
      }
    });
    EXPECT_EQ(collected.size(), expectedUnits);
    EXPECT_EQ(collected, s.utf16(rt));
  };
  checkUtf16RoundTrip("'za\\u017c\\u00f3\\u0142\\u0107 g\\u0119\\u015bl\\u0105 ja\\u017a\\u0144 '.repeat(16).slice(0, 256)", 256);
  checkUtf16RoundTrip("'\\u{1F389}'.repeat(128)", 256);
  checkUtf16RoundTrip("'\\u4e2d\\u6587abc'.repeat(600)", 3000);
  // Pure 2-byte (vld2_u8 NEON), pure 3-byte (vld3_u8 NEON), and lone surrogates
  checkUtf16RoundTrip("'\\u00e9\\u0105\\u017c\\u0142\\u00fc\\u00f6\\u00df\\u00e4'.repeat(32)", 256);
  checkUtf16RoundTrip("'\\u4e2d\\u6587\\u65e5\\u672c\\u8a9e\\ud55c\\uad6d\\uc5b4'.repeat(32)", 256);
  checkUtf16RoundTrip("'\\ud800\\udc00a\\ud800b\\udfffc\\u00e9\\u4e2d'.repeat(16)", 144);

  // 6b. C++ fast paths for createStringFromUtf16, createPropNameIDFromUtf16, createPropNameIDFromString,
  // and non-ASCII getProperty(obj, String), including lone surrogates and repeated cache hits.
  {
    const std::u16string ascii16 = u"hello_world_0123456789_ascii_fast";
    String sAscii = String::createFromUtf16(rt, ascii16);
    EXPECT_EQ(sAscii.utf16(rt), ascii16);
    EXPECT_EQ(sAscii.utf8(rt), "hello_world_0123456789_ascii_fast");

    const std::u16string polish16 = u"za\u017c\u00f3\u0142\u0107 g\u0119\u015bl\u0105 ja\u017a\u0144";
    String sPolish = String::createFromUtf16(rt, polish16);
    EXPECT_EQ(sPolish.utf16(rt), polish16);

    const std::u16string cjkEmoji16 = u"\u4e2d\u6587\U0001F600\u65e5\u672c\u8a9e";
    String sCjk = String::createFromUtf16(rt, cjkEmoji16);
    EXPECT_EQ(sCjk.utf16(rt), cjkEmoji16);

    // Lone high and lone low surrogates must round-trip losslessly in String::createFromUtf16
    const char16_t loneRaw[] = { u'A', static_cast<char16_t>(0xD800), u'B', static_cast<char16_t>(0xDC00), static_cast<char16_t>(0xDBFF) };
    std::u16string lone16(loneRaw, 5);
    String sLone = String::createFromUtf16(rt, lone16);
    EXPECT_EQ(sLone.utf16(rt), lone16);

    // Empty UTF-16 string
    String sEmpty = String::createFromUtf16(rt, u"", 0);
    EXPECT_EQ(sEmpty.utf8(rt), "");
    EXPECT_EQ(sEmpty.utf16(rt), u"");

    // Non-ASCII PropNameID from UTF-16 and String + object property get/set
    PropNameID pPolish1 = PropNameID::forUtf16(rt, u"klucz_\u017c\u00f3\u0142\u0107");
    PropNameID pPolish2 = PropNameID::forString(rt, String::createFromUtf16(rt, u"klucz_\u017c\u00f3\u0142\u0107"));
    EXPECT_TRUE(PropNameID::compare(rt, pPolish1, pPolish2));
    PropNameID pCjk = PropNameID::forUtf16(rt, u"\u4e2d\u6587\u952e");
    String sCjkKey = String::createFromUtf16(rt, u"\u4e2d\u6587\u952e");

    Object obj(rt);
    obj.setProperty(rt, pPolish1, 42);
    obj.setProperty(rt, pCjk, 99);
    EXPECT_EQ(obj.getProperty(rt, pPolish2).getNumber(), 42.0);
    EXPECT_EQ(obj.getProperty(rt, sCjkKey).getNumber(), 99.0);
    // Repeat getProperty to exercise C++ PropGetCache + non-ASCII utf8AtomCache_ hit path
    EXPECT_EQ(obj.getProperty(rt, sCjkKey).getNumber(), 99.0);

    // Non-ASCII PropNameID parity between forUtf16, forString, and forUtf8 across 2-byte, 3-byte, and 4-byte emoji
    PropNameID pEmoji1 = PropNameID::forUtf16(rt, u"e_\U0001F600_k");
    PropNameID pEmoji2 = PropNameID::forString(rt, String::createFromUtf16(rt, u"e_\U0001F600_k"));
    EXPECT_TRUE(PropNameID::compare(rt, pEmoji1, pEmoji2));

    // Lone surrogate in PropNameID::forUtf16 replaces each lone UTF-16 unit with one U+FFFD (matching Swift String(decoding:as:UTF16.self))
    PropNameID pLone1 = PropNameID::forUtf16(rt, loneRaw, 5);
    PropNameID pLoneExpected = PropNameID::forUtf8(rt, "A\xEF\xBF\xBD" "B\xEF\xBF\xBD\xEF\xBF\xBD");
    EXPECT_TRUE(PropNameID::compare(rt, pLone1, pLoneExpected));
    // PropNameID::forString on a lone-surrogate string matches JS computed property access obj[sLone]
    PropNameID pLoneStr = PropNameID::forString(rt, sLone);
    obj.setProperty(rt, pLoneStr, 123);
    EXPECT_EQ(obj.getProperty(rt, sLone).getNumber(), 123.0);
  }

  // 7. Young-handle minor-GC root tracking with many old-gen handles
  {
    std::vector<Object> kept;
    kept.reserve(2500);
    for (int i = 0; i < 2000; ++i) {
      Object o(rt);
      o.setProperty(rt, "k", i);
      kept.push_back(std::move(o));
    }
    // Trigger minor GCs while `kept` holds old-gen handles and new nursery handles arrive.
    for (int i = 2000; i < 2500; ++i) {
      Object o(rt);
      o.setProperty(rt, "k", i);
      kept.push_back(std::move(o));
      for (int g = 0; g < 20; ++g) {
        String::createFromAscii(rt, "nursery_churn_padding_string_0123456789");
      }
    }
    for (int i = 0; i < 2500; ++i) {
      EXPECT_EQ(kept[i].getProperty(rt, "k").getNumber(), static_cast<double>(i));
    }
  }
}

// Fills the nursery up to about `bytes`, or until a minor GC runs. Returns the number of new strings.
static int fillNursery(Runtime& rt, int64_t bytes) {
  auto info = [&](const char* key) {
    return rt.instrumentation().getHeapInfo(false).at(std::string("chamois_") + key);
  };
  const std::string text(16 * 1024 - 64, 'x');
  const int64_t gcs = info("minorGcCount");
  int count = 0;
  while (info("minorGcCount") == gcs && info("nurseryUsedBytes") < bytes) {
    String::createFromAscii(rt, text);
    count++;
  }
  return count;
}

// Makes handles to cells in all parts of the nursery, runs two minor GCs, and returns the number of
// handles with a wrong value.
static int countWrongHandlesAfterGC(Runtime& rt, int64_t nurseryBytes) {
  auto info = [&](const char* key) {
    return rt.instrumentation().getHeapInfo(false).at(std::string("chamois_") + key);
  };
  Function makeObject = rt.evaluateJavaScript(
                              std::make_shared<StringBuffer>(
                                  "(function (i) { return { k: i, s: 'v' + i, a: [i, i + 1] }; })"),
                              "make.js")
                            .getObject(rt)
                            .getFunction(rt);
  Function checkObject =
      rt.evaluateJavaScript(
            std::make_shared<StringBuffer>(
                "(function (o, i) { return o.k === i && o.s === 'v' + i && o.a.length === 2 && o.a[1] === i + 1; })"),
            "check.js")
          .getObject(rt)
          .getFunction(rt);
  std::vector<Object> kept;
  std::vector<String> strings;
  const int parts = 16;
  for (int part = 0; part < parts; part++) {
    fillNursery(rt, nurseryBytes / parts * part);
    for (int i = 0; i < 40; i++) {
      kept.push_back(makeObject.call(rt, static_cast<double>(kept.size())).getObject(rt));
      strings.push_back(String::createFromAscii(rt, "text " + std::to_string(strings.size())));
    }
  }
  const int64_t gcs = info("minorGcCount");
  while (info("minorGcCount") < gcs + 2) {
    fillNursery(rt, INT64_MAX);
  }
  int wrong = 0;
  for (size_t i = 0; i < kept.size(); i++) {
    if (!checkObject.call(rt, kept[i], static_cast<double>(i)).getBool()) {
      wrong++;
    }
    if (strings[i].utf8(rt) != "text " + std::to_string(i)) {
      wrong++;
    }
  }
  return wrong;
}

TEST_P(JSITest, ChamoisHandlesInGrownNursery) {
  // The nursery starts with 4 MiB and becomes larger when few cells survive. The handle pool must
  // then also find the handles to cells above the first 4 MiB (LLP 0008).
  const int64_t mib = 1024 * 1024;
  auto capacity = [](Runtime& r) {
    return r.instrumentation().getHeapInfo(false).at("chamois_nurseryCapacityBytes");
  };
  // Strings that die at once: the nursery grows, but not in a runtime with GC stress
  // (one collection for each string).
  int allocations = 0;
  for (int i = 0; i < 16; i++) {
    allocations += fillNursery(rt, INT64_MAX);
  }
  if (allocations > 1000) {
    EXPECT_TRUE(capacity(rt) >= 8 * mib);
  }
  EXPECT_EQ(countWrongHandlesAfterGC(rt, capacity(rt)), 0);

  // The larger nursery before the first GC (LLP 0002#launch-nursery).
  ChJsiRuntimeConfig cfg{};
  cfg.nurseryBytes = 1 * mib;
  cfg.launchNurseryBytes = 16 * mib;
  auto launch = chamois::jsi::makeChamoisJSIRuntime(cfg);
  EXPECT_EQ(capacity(*launch), 1 * mib);
  EXPECT_EQ(countWrongHandlesAfterGC(*launch, 15 * mib), 0);
  EXPECT_TRUE(launch->instrumentation().getHeapInfo(false).at("chamois_nurseryUsedBytes") <= 8 * mib);
}

TEST_P(JSITest, ChamoisDefineLazyProperties) {
  struct ResolverState {
    int countA = 0;
    int countB = 0;
    int countHidden = 0;
    int countMethod = 0;
    int countUntouched = 0;
    int* destroyedCount = nullptr;
    ~ResolverState() {
      if (destroyedCount) {
        (*destroyedCount)++;
      }
    }
  };

  struct TestNativeState : public NativeState {
    int tag;
    explicit TestNativeState(int t) : tag(t) {}
  };

  int destroyedCount = 0;

  // 1. Plain object with NativeState + prototype inheritance + lazy properties.
  {
    auto state = std::make_shared<ResolverState>();
    state->destroyedCount = &destroyedCount;

    Function baseCtor = eval("function NativeMod() {} NativeMod;").getObject(rt).getFunction(rt);
    Object baseProto = baseCtor.getPropertyAsObject(rt, "prototype");

    chamois::jsi::LazyPropertySpec protoSpecs[] = {
        {"lazyMethod", 10, CH_LAZY_ATTR_WRITABLE | CH_LAZY_ATTR_CONFIGURABLE},
        {"roProp", 6, CH_LAZY_ATTR_ENUMERABLE | CH_LAZY_ATTR_CONFIGURABLE},
        {"untouched", 9, CH_LAZY_ATTR_DEFAULT},
    };
    EXPECT_TRUE(chamois::jsi::defineLazyProperties(
        rt,
        baseProto,
        protoSpecs,
        3,
        [state](Runtime& r, const Object&, const PropNameID& prop) -> Value {
          std::string name = prop.utf8(r);
          if (name == "lazyMethod") {
            state->countMethod++;
            return Function::createFromHostFunction(
                r,
                PropNameID::forAscii(r, "lazyMethod"),
                1,
                [](Runtime&, const Value&, const Value* args, size_t count) -> Value {
                  double x = count > 0 ? args[0].getNumber() : 0.0;
                  return Value(x + 10.0);
                });
          }
          if (name == "roProp") {
            state->countB++;
            return String::createFromAscii(r, "inherited-ro");
          }
          state->countUntouched++;
          return Value(999);
        }));

    Object mod = baseCtor.callAsConstructor(rt).getObject(rt);
    mod.setNativeState(rt, std::make_shared<TestNativeState>(77));

    chamois::jsi::LazyPropertySpec ownSpecs[] = {
        {"answer", 6, CH_LAZY_ATTR_DEFAULT},
        {"hidden", 6, CH_LAZY_ATTR_WRITABLE | CH_LAZY_ATTR_CONFIGURABLE},
    };
    EXPECT_TRUE(chamois::jsi::defineLazyProperties(
        rt,
        mod,
        ownSpecs,
        2,
        [state](Runtime& r, const Object&, const PropNameID& prop) -> Value {
          std::string name = prop.utf8(r);
          if (name == "answer") {
            state->countA++;
            return Value(42);
          }
          state->countHidden++;
          return String::createFromAscii(r, "secret");
        }));

    // Prototype inheritance + instanceof + NativeState all work normally.
    EXPECT_TRUE(mod.instanceOf(rt, baseCtor));
    EXPECT_TRUE(mod.hasNativeState(rt));
    EXPECT_EQ(std::static_pointer_cast<TestNativeState>(mod.getNativeState(rt))->tag, 77);

    // getPropertyNames (for..in semantics) sees own + inherited enumerable pending keys
    // WITHOUT materializing any of them.
    Array names = mod.getPropertyNames(rt);
    EXPECT_EQ(names.size(rt), 3u);
    EXPECT_EQ(names.getValueAtIndex(rt, 0).getString(rt).utf8(rt), "answer");
    EXPECT_EQ(names.getValueAtIndex(rt, 1).getString(rt).utf8(rt), "roProp");
    EXPECT_EQ(names.getValueAtIndex(rt, 2).getString(rt).utf8(rt), "untouched");
    EXPECT_EQ(state->countA, 0);
    EXPECT_EQ(state->countHidden, 0);
    EXPECT_EQ(state->countMethod, 0);
    EXPECT_EQ(state->countB, 0);
    EXPECT_EQ(state->countUntouched, 0);

    // Repeated JSI + JS reads resolve each property at most once.
    rt.global().setProperty(rt, "__lazyMod", mod);
    EXPECT_EQ(
        eval("let s = 0; for (let i = 0; i < 2000; i++) s += __lazyMod.answer + __lazyMod.lazyMethod(i); s").getNumber(),
        static_cast<double>(2000 * 42 + 2000 * 10 + (1999 * 2000) / 2));
    EXPECT_EQ(mod.getProperty(rt, "answer").getNumber(), 42.0);
    EXPECT_EQ(mod.getProperty(rt, "roProp").getString(rt).utf8(rt), "inherited-ro");
    EXPECT_EQ(mod.getProperty(rt, "hidden").getString(rt).utf8(rt), "secret");
    EXPECT_EQ(state->countA, 1);
    EXPECT_EQ(state->countB, 1);
    EXPECT_EQ(state->countHidden, 1);
    EXPECT_EQ(state->countMethod, 1);
    EXPECT_EQ(state->countUntouched, 0);

    // Writing a new property after lazy registration still works (no stale add-transition cache).
    mod.setProperty(rt, "extra", 123);
    EXPECT_EQ(mod.getProperty(rt, "extra").getNumber(), 123.0);

    rt.global().setProperty(rt, "__lazyMod", Value::undefined());
  }

  // 2. Dead object releases its C++ resolver closure on GC.
  {
    auto tmpState = std::make_shared<ResolverState>();
    tmpState->destroyedCount = &destroyedCount;
    {
      Object dead(rt);
      chamois::jsi::LazyPropertySpec spec{"k", 1, CH_LAZY_ATTR_DEFAULT};
      EXPECT_TRUE(chamois::jsi::defineLazyProperties(
          rt,
          dead,
          &spec,
          1,
          [tmpState](Runtime&, const Object&, const PropNameID&) -> Value {
            return Value(1);
          }));
    }
    tmpState.reset();
    rt.instrumentation().collectGarbage("lazy-release");
    EXPECT_GE(destroyedCount, 1);
  }
}

TEST_P(JSITest, ChamoisNativeClass) {
  struct BoxState {
    int* destroyedCount = nullptr;
    int ctorCalls = 0;
    ~BoxState() {
      if (destroyedCount) {
        ++(*destroyedCount);
      }
    }
  };

  int destroyedCount = 0;

  // 1. Construction, metadata, inheritance (native -> native -> JS), replacement return,
  //    NativeState, lazy properties on prototype, null prototype, static inheritance.
  {
    auto baseState = std::make_shared<BoxState>();
    baseState->destroyedCount = &destroyedCount;
    auto baseOpt = chamois::jsi::createClass(
        rt,
        PropNameID::forAscii(rt, "Point"),
        [baseState](Runtime& r, const Value& thisVal, const Value* args, size_t count) -> Value {
          baseState->ctorCalls++;
          Object self = thisVal.getObject(r);
          self.setProperty(r, "x", count > 0 ? args[0].asNumber() : 0.0);
          self.setProperty(r, "y", count > 1 ? args[1].asNumber() : 0.0);
          return Value::undefined();
        },
        chamois::jsi::ClassOptions{nullptr, false, 2, false});
    EXPECT_TRUE(baseOpt.has_value());
    Function baseCls = std::move(*baseOpt);
    EXPECT_FALSE(baseCls.isHostFunction(rt));
    EXPECT_EQ(baseCls.getProperty(rt, "name").getString(rt).utf8(rt), "Point");
    EXPECT_EQ(baseCls.getProperty(rt, "length").getNumber(), 2.0);
    baseCls.setProperty(rt, "staticTag", String::createFromAscii(rt, "base-static"));

    Object baseProto = baseCls.getPropertyAsObject(rt, "prototype");
    baseProto.setProperty(
        rt,
        "sum",
        Function::createFromHostFunction(
            rt,
            PropNameID::forAscii(rt, "sum"),
            0,
            [](Runtime& r, const Value& thisVal, const Value*, size_t) -> Value {
              Object self = thisVal.getObject(r);
              return Value(self.getProperty(r, "x").asNumber() + self.getProperty(r, "y").asNumber());
            }));
    chamois::jsi::LazyPropertySpec lazySpec{"lazyProto", 9, CH_LAZY_ATTR_DEFAULT};
    EXPECT_TRUE(chamois::jsi::defineLazyProperties(
        rt,
        baseProto,
        &lazySpec,
        1,
        [](Runtime& r, const Object&, const PropNameID&) -> Value {
          return String::createFromAscii(r, "lazy-from-proto");
        }));

    // Native child inheriting native base
    chamois::jsi::ClassOptions childOpts;
    childOpts.superClass = &baseCls;
    childOpts.paramCount = 3;
    auto childOpt = chamois::jsi::createClass(
        rt,
        PropNameID::forAscii(rt, "Point3D"),
        [](Runtime& r, const Value& thisVal, const Value* args, size_t count) -> Value {
          Object self = thisVal.getObject(r);
          self.setProperty(r, "x", count > 0 ? args[0].asNumber() : 0.0);
          self.setProperty(r, "y", count > 1 ? args[1].asNumber() : 0.0);
          self.setProperty(r, "z", count > 2 ? args[2].asNumber() : 0.0);
          return Value::undefined();
        },
        childOpts);
    EXPECT_TRUE(childOpt.has_value());
    Function childCls = std::move(*childOpt);

    // Replacement-returning native class
    auto replOpt = chamois::jsi::createClass(
        rt,
        PropNameID::forAscii(rt, "Replaced"),
        [](Runtime& r, const Value&, const Value*, size_t) -> Value {
          Object obj(r);
          obj.setProperty(r, "isReplacement", true);
          return obj;
        });
    EXPECT_TRUE(replOpt.has_value());

    // Null-prototype native class
    chamois::jsi::ClassOptions nullOpts;
    nullOpts.nullPrototype = true;
    auto nullOpt = chamois::jsi::createClass(
        rt,
        PropNameID::forAscii(rt, "NullProto"),
        [](Runtime& r, const Value& thisVal, const Value*, size_t) -> Value {
          thisVal.getObject(r).setProperty(r, "flag", 1);
          return Value::undefined();
        },
        nullOpts);
    EXPECT_TRUE(nullOpt.has_value());

    // Callable without new
    chamois::jsi::ClassOptions dualOpts;
    dualOpts.allowCallWithoutNew = true;
    auto dualOpt = chamois::jsi::createClass(
        rt,
        PropNameID::forAscii(rt, "Dual"),
        [](Runtime& r, const Value& thisVal, const Value* args, size_t count) -> Value {
          double v = count > 0 ? args[0].asNumber() : 0.0;
          if (thisVal.isObject() && !Object::strictEquals(r, thisVal.getObject(r), r.global())) {
            thisVal.getObject(r).setProperty(r, "v", v);
            return Value::undefined();
          }
          return Value(v + 1.0);
        },
        dualOpts);
    EXPECT_TRUE(dualOpt.has_value());

    rt.global().setProperty(rt, "Point", baseCls);
    rt.global().setProperty(rt, "Point3D", childCls);
    rt.global().setProperty(rt, "Replaced", *replOpt);
    rt.global().setProperty(rt, "NullProto", *nullOpt);
    rt.global().setProperty(rt, "Dual", *dualOpt);

    // JSI callAsConstructor + NativeState on created instance
    struct InstanceState : NativeState {
      int value;
      explicit InstanceState(int v) : value(v) {}
    };
    Object inst = baseCls.callAsConstructor(rt, 10, 20).getObject(rt);
    inst.setNativeState(rt, std::make_shared<InstanceState>(55));
    EXPECT_EQ(inst.getProperty(rt, "x").asNumber(), 10.0);
    EXPECT_EQ(inst.getProperty(rt, "y").asNumber(), 20.0);
    EXPECT_EQ(std::static_pointer_cast<InstanceState>(inst.getNativeState(rt))->value, 55);
    EXPECT_TRUE(inst.instanceOf(rt, baseCls));

    // JS checks: calling without `new`, static inheritance, 3-level JS `extends`, replacement, nullProto
    std::string jsRes = eval(R"(
      let threw = false;
      try { Point(1, 2); } catch (e) { threw = e instanceof TypeError; }
      class JSGrandChild extends Point3D {
        constructor(x, y, z, tag) {
          super(x, y, z);
          this.tag = tag;
        }
      }
      const g = new JSGrandChild(2, 3, 4, "hi");
      const r = new Replaced();
      const np = new NullProto();
      const d1 = Dual(41);
      const d2 = new Dual(9).v;
      [
        threw,
        Point.prototype.constructor === Point,
        Object.getPrototypeOf(Point3D) === Point,
        Point3D.staticTag,
        JSGrandChild.staticTag,
        g.sum(),
        g.z,
        g.tag,
        g.lazyProto,
        g instanceof JSGrandChild,
        g instanceof Point3D,
        g instanceof Point,
        Object.getPrototypeOf(g) === JSGrandChild.prototype,
        r.isReplacement,
        r instanceof Replaced,
        np.flag,
        Object.getPrototypeOf(NullProto.prototype) === null,
        d1,
        d2
      ].join("|");
    )").getString(rt).utf8(rt);
    EXPECT_EQ(
        jsRes,
        "true|true|true|base-static|base-static|5|4|hi|lazy-from-proto|true|true|true|true|true|false|1|true|42|9");

    // Native class inheriting JS class
    Object jsBase = eval("globalThis.JSBase = class JSBase { static s = 'from-js'; m() { return this.k * 2; } }").getObject(rt);
    chamois::jsi::ClassOptions fromJsOpts;
    fromJsOpts.superClass = &jsBase;
    auto fromJsOpt = chamois::jsi::createClass(
        rt,
        PropNameID::forAscii(rt, "NativeFromJS"),
        [](Runtime& r, const Value& thisVal, const Value* args, size_t count) -> Value {
          thisVal.getObject(r).setProperty(r, "k", count > 0 ? args[0].asNumber() : 0.0);
          return Value::undefined();
        },
        fromJsOpts);
    EXPECT_TRUE(fromJsOpt.has_value());
    rt.global().setProperty(rt, "NativeFromJS", *fromJsOpt);
    EXPECT_EQ(
        eval("const f = new NativeFromJS(21); f.m() + '|' + NativeFromJS.s + '|' + (f instanceof JSBase)").getString(rt).utf8(rt),
        "42|from-js|true");

    // Invalid superclass throws JSError and immediately releases C++ constructor closure
    int invalidDestroyed = 0;
    {
      auto badState = std::make_shared<BoxState>();
      badState->destroyedCount = &invalidDestroyed;
      Object arrow = eval("(() => {})").getObject(rt);
      chamois::jsi::ClassOptions badOpts;
      badOpts.superClass = &arrow;
      EXPECT_THROW(
          chamois::jsi::createClass(
              rt,
              PropNameID::forAscii(rt, "Bad"),
              [badState](Runtime&, const Value&, const Value*, size_t) -> Value {
                return Value::undefined();
              },
              badOpts),
          JSError);
      badState.reset();
    }
    EXPECT_EQ(invalidDestroyed, 1);

    // Clear globals so baseCls becomes collectible
    rt.global().setProperty(rt, "Point", Value::undefined());
    rt.global().setProperty(rt, "Point3D", Value::undefined());
    rt.global().setProperty(rt, "Replaced", Value::undefined());
    rt.global().setProperty(rt, "NullProto", Value::undefined());
    rt.global().setProperty(rt, "Dual", Value::undefined());
    rt.global().setProperty(rt, "NativeFromJS", Value::undefined());
  }

  // 2. Unreachable native class releases its C++ constructor closure on GC
  rt.instrumentation().collectGarbage("native-class-release");
  EXPECT_GE(destroyedCount, 1);
}

TEST_P(JSITest, ChamoisBatchedProperties) {
  struct LifecycleCounter {
    int* destroyed = nullptr;
    int calls = 0;
    ~LifecycleCounter() {
      if (destroyed) {
        ++(*destroyed);
      }
    }
  };

  int destroyedBoxes = 0;

  // 1. createObjectWithProperties with custom prototype, mixed value/method/accessor/lazy,
  //    duplicate keys (superseded box freed immediately), and null prototype.
  {
    auto methodState = std::make_shared<LifecycleCounter>();
    methodState->destroyed = &destroyedBoxes;
    auto supersededState = std::make_shared<LifecycleCounter>();
    supersededState->destroyed = &destroyedBoxes;
    auto getterState = std::make_shared<LifecycleCounter>();
    getterState->destroyed = &destroyedBoxes;
    auto setterState = std::make_shared<LifecycleCounter>();
    setterState->destroyed = &destroyedBoxes;
    auto lazyState = std::make_shared<LifecycleCounter>();
    lazyState->destroyed = &destroyedBoxes;

    Object proto(rt);
    proto.setProperty(rt, "inherited", String::createFromAscii(rt, "from-proto"));

    auto backing = std::make_shared<double>(10.0);

    std::vector<chamois::jsi::PropertyDescriptor> descs;
    descs.push_back(chamois::jsi::PropertyDescriptor::data("num", Value(42)));
    descs.push_back(chamois::jsi::PropertyDescriptor::data(
        "str", String::createFromAscii(rt, "hello-jsi-batch")));
    descs.push_back(chamois::jsi::PropertyDescriptor::data(
        "ro", Value(99), CH_PROP_ATTR_ENUMERABLE));
    // Duplicate key: superseded HostFunction box must be freed immediately without leak
    descs.push_back(chamois::jsi::PropertyDescriptor::method(
        "add",
        1,
        [supersededState](Runtime&, const Value&, const Value*, size_t) -> Value {
          return Value(-1);
        }));
    descs.push_back(chamois::jsi::PropertyDescriptor::method(
        "add",
        2,
        [methodState](Runtime&, const Value&, const Value* args, size_t count) -> Value {
          methodState->calls++;
          double a = count > 0 ? args[0].asNumber() : 0.0;
          double b = count > 1 ? args[1].asNumber() : 0.0;
          return Value(a + b);
        }));
    descs.push_back(chamois::jsi::PropertyDescriptor::accessor(
        "val",
        [getterState, backing](Runtime&, const Value&, const Value*, size_t) -> Value {
          getterState->calls++;
          return Value(*backing);
        },
        [setterState, backing](Runtime&, const Value&, const Value* args, size_t count) -> Value {
          setterState->calls++;
          if (count > 0) {
            *backing = args[0].asNumber();
          }
          return Value::undefined();
        }));
    descs.push_back(chamois::jsi::PropertyDescriptor::accessor(
        "roVal",
        [backing](Runtime&, const Value&, const Value*, size_t) -> Value {
          return Value(*backing * 2.0);
        }));
    descs.push_back(chamois::jsi::PropertyDescriptor::lazy("lazyProp"));
    descs.push_back(chamois::jsi::PropertyDescriptor::lazy("untouchedLazy"));

    auto objOpt = chamois::jsi::createObjectWithProperties(
        rt,
        Value(rt, proto),
        descs.data(),
        descs.size(),
        [lazyState](Runtime& r, const Object&, const PropNameID& prop) -> Value {
          lazyState->calls++;
          return String::createFromUtf8(r, "lazy:" + prop.utf8(r));
        });
    EXPECT_TRUE(objOpt.has_value());
    Object obj = std::move(*objOpt);

    // The superseded method box was already destroyed even before GC.
    supersededState.reset();
    EXPECT_EQ(destroyedBoxes, 1);

    // Verify method metadata + isHostFunction + direct C-to-C++ call fast path
    Function addFn = obj.getPropertyAsFunction(rt, "add");
    EXPECT_TRUE(addFn.isHostFunction(rt));
    EXPECT_EQ(addFn.getProperty(rt, "name").getString(rt).utf8(rt), "add");
    EXPECT_EQ(addFn.getProperty(rt, "length").getNumber(), 2.0);
    EXPECT_EQ(addFn.call(rt, 17, 25).getNumber(), 42.0);

    // getPropertyNames sees pending lazy keys without materializing them
    Array names = obj.getPropertyNames(rt);
    EXPECT_EQ(lazyState->calls, 0);
    bool foundLazyProp = false;
    bool foundUntouched = false;
    for (size_t i = 0; i < names.size(rt); ++i) {
      std::string k = names.getValueAtIndex(rt, i).getString(rt).utf8(rt);
      if (k == "lazyProp") foundLazyProp = true;
      if (k == "untouchedLazy") foundUntouched = true;
    }
    EXPECT_TRUE(foundLazyProp);
    EXPECT_TRUE(foundUntouched);
    EXPECT_EQ(lazyState->calls, 0);

    // JS checks: data, prototype, descriptors, accessors, lazy materialization
    rt.global().setProperty(rt, "__batchObj", obj);
    std::string jsRes = eval(R"(
      const roD = Object.getOwnPropertyDescriptor(__batchObj, "ro");
      const accD = Object.getOwnPropertyDescriptor(__batchObj, "val");
      const v0 = __batchObj.val;
      __batchObj.val = 30;
      const v1 = __batchObj.val;
      const v2 = __batchObj.roVal;
      let sum = 0;
      for (let i = 0; i < 200; i++) sum += __batchObj.add(i, 1);
      [
        __batchObj.inherited,
        __batchObj.num,
        __batchObj.str,
        roD.writable,
        roD.enumerable,
        roD.configurable,
        typeof accD.get,
        typeof accD.set,
        v0,
        v1,
        v2,
        __batchObj.lazyProp,
        sum
      ].join("|");
    )").getString(rt).utf8(rt);
    EXPECT_EQ(
        jsRes,
        "from-proto|42|hello-jsi-batch|false|true|false|function|function|10|30|60|lazy:lazyProp|20100");
    EXPECT_EQ(lazyState->calls, 1);
    EXPECT_EQ(methodState->calls, 201);
    EXPECT_EQ(getterState->calls, 2);
    EXPECT_EQ(setterState->calls, 1);

    // Null prototype object
    chamois::jsi::PropertyDescriptor nullDesc =
        chamois::jsi::PropertyDescriptor::data("x", Value(7));
    auto nullObjOpt = chamois::jsi::createObjectWithProperties(
        rt, Value::null(), &nullDesc, 1);
    EXPECT_TRUE(nullObjOpt.has_value());
    EXPECT_TRUE(rt.getPrototypeOf(*nullObjOpt).isNull());
    EXPECT_EQ(nullObjOpt->getProperty(rt, "x").getNumber(), 7.0);

    rt.global().setProperty(rt, "__batchObj", Value::undefined());
    methodState.reset();
    getterState.reset();
    setterState.reset();
    lazyState.reset();
  }

  // Collecting the unreachable batched object must release all remaining 4 boxes
  // (method + getter + setter + lazy resolver; total 5 including superseded box).
  rt.instrumentation().collectGarbage("batch-obj-release");
  EXPECT_EQ(destroyedBoxes, 5);

  // 2. Large batch (>64 properties -> exercises >16 heap specs AND single pre-allocated overflow)
  //    installed on a native class prototype via `defineProperties`.
  {
    auto clsOpt = chamois::jsi::createClass(
        rt,
        PropNameID::forAscii(rt, "BigProto"),
        [](Runtime&, const Value&, const Value*, size_t) -> Value {
          return Value::undefined();
        });
    EXPECT_TRUE(clsOpt.has_value());
    Object clsProto = clsOpt->getPropertyAsObject(rt, "prototype");

    // Pre-register a pending lazy key that the batch will overwrite with eager data
    int oldLazyCalled = 0;
    chamois::jsi::LazyPropertySpec preLazy{"overwrittenLazy", 15, CH_LAZY_ATTR_DEFAULT};
    EXPECT_TRUE(chamois::jsi::defineLazyProperties(
        rt,
        clsProto,
        &preLazy,
        1,
        [&oldLazyCalled](Runtime&, const Object&, const PropNameID&) -> Value {
          oldLazyCalled++;
          return Value(-1);
        }));

    std::vector<std::string> keyStorage;
    keyStorage.reserve(72);
    for (int i = 0; i < 70; ++i) {
      keyStorage.push_back("k" + std::to_string(i));
    }
    std::vector<chamois::jsi::PropertyDescriptor> bigDescs;
    bigDescs.reserve(72);
    for (int i = 0; i < 70; ++i) {
      bigDescs.push_back(chamois::jsi::PropertyDescriptor::data(keyStorage[i], Value(i * 2)));
    }
    bigDescs.push_back(chamois::jsi::PropertyDescriptor::data("overwrittenLazy", Value(888)));
    bigDescs.push_back(chamois::jsi::PropertyDescriptor::lazy("tailLazy"));

    EXPECT_TRUE(chamois::jsi::defineProperties(
        rt,
        clsProto,
        bigDescs.data(),
        bigDescs.size(),
        [](Runtime&, const Object&, const PropNameID&) -> Value {
          return Value(999);
        }));

    Object inst = clsOpt->callAsConstructor(rt).getObject(rt);
    double sum = 0.0;
    for (int i = 0; i < 70; ++i) {
      sum += inst.getProperty(rt, keyStorage[i].c_str()).getNumber();
    }
    EXPECT_EQ(sum, 4830.0);
    EXPECT_EQ(inst.getProperty(rt, "overwrittenLazy").getNumber(), 888.0);
    EXPECT_EQ(oldLazyCalled, 0);
    EXPECT_EQ(inst.getProperty(rt, "tailLazy").getNumber(), 999.0);
  }

  // 3. Frozen target returns false and releases every C++ box immediately;
  //    invalid prototype / missing lazy resolver throw and release cleanly.
  {
    int errorBoxesDestroyed = 0;
    auto makeBox = [&errorBoxesDestroyed]() {
      auto s = std::make_shared<LifecycleCounter>();
      s->destroyed = &errorBoxesDestroyed;
      return s;
    };

    Object frozen = eval("Object.freeze({ fixed: 1 })").getObject(rt);
    {
      auto f1 = makeBox();
      auto f2 = makeBox();
      auto f3 = makeBox();
      chamois::jsi::PropertyDescriptor specs[3] = {
          chamois::jsi::PropertyDescriptor::method(
              "m", 0, [f1](Runtime&, const Value&, const Value*, size_t) -> Value { return Value(1); }),
          chamois::jsi::PropertyDescriptor::accessor(
              "a", [f2](Runtime&, const Value&, const Value*, size_t) -> Value { return Value(2); }),
          chamois::jsi::PropertyDescriptor::lazy("l"),
      };
      EXPECT_FALSE(chamois::jsi::defineProperties(
          rt,
          frozen,
          specs,
          3,
          [f3](Runtime&, const Object&, const PropNameID&) -> Value { return Value(3); }));
      f1.reset();
      f2.reset();
      f3.reset();
    }
    EXPECT_EQ(errorBoxesDestroyed, 3);

    // Invalid primitive prototype throws JSError and frees boxes immediately
    {
      auto f4 = makeBox();
      chamois::jsi::PropertyDescriptor spec = chamois::jsi::PropertyDescriptor::method(
          "m", 0, [f4](Runtime&, const Value&, const Value*, size_t) -> Value { return Value(1); });
      EXPECT_THROW(
          chamois::jsi::createObjectWithProperties(rt, Value(123), &spec, 1),
          JSError);
      f4.reset();
    }
    EXPECT_EQ(errorBoxesDestroyed, 4);

    // Lazy descriptor without resolver throws JSINativeException without leaking
    {
      auto f5 = makeBox();
      chamois::jsi::PropertyDescriptor specs[2] = {
          chamois::jsi::PropertyDescriptor::method(
              "m", 0, [f5](Runtime&, const Value&, const Value*, size_t) -> Value { return Value(1); }),
          chamois::jsi::PropertyDescriptor::lazy("l"),
      };
      EXPECT_THROW(
          chamois::jsi::createObjectWithProperties(rt, Value::undefined(), specs, 2),
          JSINativeException);
      f5.reset();
    }
    EXPECT_EQ(errorBoxesDestroyed, 5);
  }
}

TEST_P(JSITest, ChamoisPropertyBatch) {
  struct LifecycleCounter {
    int* destroyed = nullptr;
    int calls = 0;
    ~LifecycleCounter() {
      if (destroyed) (*destroyed)++;
    }
  };

  // Explicit `IRuntime&` binding check (as used by React Native 0.86+ hosts such as ExpoModulesJSI).
  facebook::jsi::IRuntime& ir = rt;
  EXPECT_NE(chamois::jsi::asChamoisRuntime(ir), nullptr);

  // 1. Accessors (`empty`, `size`, `hasLazy`), move semantics, temporary string_view lifetime,
  //    empty name `""`, values, host functions, accessors (get-only, set-only, get+set), and
  //    mixed `createObject` with custom prototype + duplicate keys.
  int destroyedBoxes = 0;
  {
    auto methodState = std::make_shared<LifecycleCounter>();
    methodState->destroyed = &destroyedBoxes;
    auto supersededState = std::make_shared<LifecycleCounter>();
    supersededState->destroyed = &destroyedBoxes;
    auto getterState = std::make_shared<LifecycleCounter>();
    getterState->destroyed = &destroyedBoxes;
    auto setterState = std::make_shared<LifecycleCounter>();
    setterState->destroyed = &destroyedBoxes;
    auto lazyState = std::make_shared<LifecycleCounter>();
    lazyState->destroyed = &destroyedBoxes;

    chamois::jsi::PropertyBatch staged(8);
    EXPECT_TRUE(staged.empty());
    EXPECT_EQ(staged.size(), 0u);
    EXPECT_FALSE(staged.hasLazy());

    // Mutate temporary strings immediately after `add*` to verify names are copied into the batch.
    {
      std::string tmp = "num";
      staged.addValue(tmp, Value(42));
      tmp = "CORRUPTED_NUM";
    }
    {
      std::string tmp = "ro";
      staged.addValue(tmp, String::createFromUtf8(rt, "readonly"), CH_PROP_ATTR_ENUMERABLE);
      tmp = "CORRUPTED_RO";
    }
    {
      std::string tmp = "";
      staged.addValue(tmp, Value(7));
    }
    {
      std::string tmp = "dup";
      staged.addHostFunction(
          tmp,
          0,
          [supersededState](Runtime&, const Value&, const Value*, size_t) -> Value {
            supersededState->calls++;
            return Value(-1);
          });
      staged.addValue(tmp, Value(123));
      tmp = "CORRUPTED_DUP";
    }
    {
      std::string tmp = "add";
      staged.addHostFunction(
          tmp,
          2,
          [methodState](Runtime&, const Value&, const Value* args, size_t count) -> Value {
            methodState->calls++;
            double a = count > 0 ? args[0].getNumber() : 0.0;
            double b = count > 1 ? args[1].getNumber() : 0.0;
            return Value(a + b);
          });
      tmp = "CORRUPTED_ADD";
    }
    double backing = 10.0;
    {
      std::string tmp = "acc";
      staged.addAccessor(
          tmp,
          [getterState, &backing](Runtime&, const Value&, const Value*, size_t) -> Value {
            getterState->calls++;
            return Value(backing);
          },
          [setterState, &backing](Runtime&, const Value&, const Value* args, size_t count) -> Value {
            setterState->calls++;
            if (count > 0) backing = args[0].getNumber();
            return Value::undefined();
          });
      tmp = "CORRUPTED_ACC";
    }
    {
      std::string tmp = "roAcc";
      staged.addAccessor(
          tmp,
          [&backing](Runtime&, const Value&, const Value*, size_t) -> Value {
            return Value(backing * 2.0);
          });
      tmp = "CORRUPTED_RO_ACC";
    }
    {
      std::string tmp = "woAcc";
      staged.addAccessor(
          tmp,
          nullptr,
          [&backing](Runtime&, const Value&, const Value* args, size_t count) -> Value {
            if (count > 0) backing = args[0].getNumber() + 1.0;
            return Value::undefined();
          });
      tmp = "CORRUPTED_WO_ACC";
    }
    EXPECT_FALSE(staged.hasLazy());
    {
      std::string tmp = "lazyKey";
      staged.addLazy(tmp);
      tmp = "CORRUPTED_LAZY";
    }
    EXPECT_FALSE(staged.empty());
    EXPECT_EQ(staged.size(), 10u);
    EXPECT_TRUE(staged.hasLazy());

    // Exercise move constructor and verify moved-from state is empty.
    chamois::jsi::PropertyBatch batch = std::move(staged);
    EXPECT_TRUE(staged.empty());
    EXPECT_EQ(staged.size(), 0u);
    EXPECT_FALSE(staged.hasLazy());
    EXPECT_EQ(batch.size(), 10u);
    EXPECT_TRUE(batch.hasLazy());

    Object proto(rt);
    proto.setProperty(rt, "inherited", "yes");

    auto objOpt = batch.createObject(
        ir,
        Value(rt, proto),
        [lazyState](Runtime& r, const Object&, const PropNameID& name) -> Value {
          lazyState->calls++;
          return String::createFromUtf8(r, "resolved:" + name.utf8(r));
        });
    EXPECT_TRUE(objOpt.has_value());

    // Superseded duplicate host function was dropped immediately without allocating a box.
    supersededState.reset();
    EXPECT_EQ(destroyedBoxes, 1);

    rt.global().setProperty(rt, "__pbObj", *objOpt);
    std::string res = eval(R"(
      const dRo = Object.getOwnPropertyDescriptor(__pbObj, 'ro');
      const dWo = Object.getOwnPropertyDescriptor(__pbObj, 'woAcc');
      const before = __pbObj.acc;
      __pbObj.acc = 25;
      const after = __pbObj.acc;
      const doubled = __pbObj.roAcc;
      __pbObj.woAcc = 99;
      [
        __pbObj.inherited,
        __pbObj.num,
        __pbObj.ro,
        dRo.writable,
        dRo.enumerable,
        dRo.configurable,
        __pbObj[''],
        __pbObj.dup,
        __pbObj.add(3, 4),
        __pbObj.add.length,
        before,
        after,
        doubled,
        __pbObj.acc,
        typeof dWo.get,
        typeof dWo.set,
        __pbObj.lazyKey
      ].join('|');
    )").getString(rt).utf8(rt);
    EXPECT_EQ(
        res,
        "yes|42|readonly|false|true|false|7|123|7|2|10|25|50|100|undefined|function|resolved:lazyKey");
    EXPECT_EQ(methodState->calls, 1);
    EXPECT_EQ(getterState->calls, 3);
    EXPECT_EQ(setterState->calls, 1);
    EXPECT_EQ(lazyState->calls, 1);

    rt.global().setProperty(rt, "__pbObj", Value::undefined());
    methodState.reset();
    getterState.reset();
    setterState.reset();
    lazyState.reset();
  }
  rt.instrumentation().collectGarbage("pb-mixed-release");
  EXPECT_EQ(destroyedBoxes, 5);

  // 2. `createObject` with default prototype, null prototype, empty batch, and lazy-only batch.
  {
    chamois::jsi::PropertyBatch emptyDefault;
    auto oDef = emptyDefault.createObject(ir);
    EXPECT_TRUE(oDef.has_value());
    EXPECT_TRUE(Object::strictEquals(
        rt,
        rt.getPrototypeOf(*oDef).getObject(rt),
        eval("Object.prototype").getObject(rt)));

    chamois::jsi::PropertyBatch emptyNull;
    auto oNull = emptyNull.createObject(ir, Value::null());
    EXPECT_TRUE(oNull.has_value());
    EXPECT_TRUE(rt.getPrototypeOf(*oNull).isNull());

    Object customProto(rt);
    customProto.setProperty(rt, "tag", "custom");
    chamois::jsi::PropertyBatch emptyCustom;
    auto oCustom = emptyCustom.createObject(ir, Value(rt, customProto));
    EXPECT_TRUE(oCustom.has_value());
    EXPECT_EQ(oCustom->getProperty(rt, "tag").getString(rt).utf8(rt), "custom");

    int lazyOnlyCalls = 0;
    chamois::jsi::PropertyBatch lazyOnlyCreate(2);
    lazyOnlyCreate.addLazy("a").addLazy("b", CH_PROP_ATTR_ENUMERABLE);
    auto oLazy = lazyOnlyCreate.createObject(
        ir,
        Value::undefined(),
        [&lazyOnlyCalls](Runtime& r, const Object&, const PropNameID& name) -> Value {
          lazyOnlyCalls++;
          return String::createFromUtf8(r, "v:" + name.utf8(r));
        });
    EXPECT_TRUE(oLazy.has_value());
    EXPECT_EQ(lazyOnlyCalls, 0);
    EXPECT_EQ(oLazy->getProperty(rt, "a").getString(rt).utf8(rt), "v:a");
    EXPECT_EQ(lazyOnlyCalls, 1);
    EXPECT_EQ(oLazy->getProperty(rt, "a").getString(rt).utf8(rt), "v:a");
    EXPECT_EQ(lazyOnlyCalls, 1);
  }

  // 3. Lazy-only `defineOn` routes to `defineLazyProperties` (both <= 32 inline buffer and
  //    > 32 heap buffer, duplicate lazy keys, missing resolver throw, frozen target false).
  {
    Object smallTarget(rt);
    int smallCalls = 0;
    chamois::jsi::PropertyBatch smallLazy(4);
    smallLazy
        .addLazy("alpha", CH_PROP_ATTR_CONFIGURABLE)
        .addLazy("alpha", CH_PROP_ATTR_ENUMERABLE) // duplicate: last attrs win
        .addLazy("beta");
    EXPECT_TRUE(smallLazy.defineOn(
        ir,
        smallTarget,
        [&smallCalls](Runtime& r, const Object&, const PropNameID& name) -> Value {
          smallCalls++;
          return String::createFromUtf8(r, "small:" + name.utf8(r));
        }));
    rt.global().setProperty(rt, "__pbSmallLazy", smallTarget);
    std::string smallCheck = eval(R"(
      const keys = Object.keys(__pbSmallLazy).join(',');
      const a = __pbSmallLazy.alpha;
      const dA = Object.getOwnPropertyDescriptor(__pbSmallLazy, 'alpha');
      [keys, a, dA.writable, dA.enumerable, dA.configurable].join('|');
    )").getString(rt).utf8(rt);
    EXPECT_EQ(smallCheck, "alpha,beta|small:alpha|false|true|false");
    EXPECT_EQ(smallCalls, 1);
    rt.global().setProperty(rt, "__pbSmallLazy", Value::undefined());

    // > 32 lazy entries (40 entries -> exercises heapSpecs branch)
    Object bigLazyTarget(rt);
    int bigCalls = 0;
    chamois::jsi::PropertyBatch bigLazy(40);
    for (int i = 0; i < 40; ++i) {
      std::string key = "lz" + std::to_string(i);
      bigLazy.addLazy(key);
    }
    EXPECT_TRUE(bigLazy.defineOn(
        ir,
        bigLazyTarget,
        [&bigCalls](Runtime& r, const Object&, const PropNameID& name) -> Value {
          bigCalls++;
          return Value(static_cast<int>(name.utf8(r).size()));
        }));
    EXPECT_EQ(bigCalls, 0);
    EXPECT_EQ(bigLazyTarget.getProperty(rt, "lz0").getNumber(), 3.0);
    EXPECT_EQ(bigLazyTarget.getProperty(rt, "lz39").getNumber(), 4.0);
    EXPECT_EQ(bigCalls, 2);

    // Lazy-only `defineOn` without resolver throws JSINativeException
    chamois::jsi::PropertyBatch missingResolver;
    missingResolver.addLazy("nope");
    EXPECT_THROW(missingResolver.defineOn(ir, bigLazyTarget), JSINativeException);

    // Lazy-only `defineOn` on frozen target returns false and frees resolver box immediately
    int lazyFrozenDestroyed = 0;
    {
      auto box = std::make_shared<LifecycleCounter>();
      box->destroyed = &lazyFrozenDestroyed;
      Object frozen = eval("Object.freeze({ x: 1 })").getObject(rt);
      chamois::jsi::PropertyBatch frozenLazy;
      frozenLazy.addLazy("y");
      EXPECT_FALSE(frozenLazy.defineOn(
          ir,
          frozen,
          [box](Runtime&, const Object&, const PropNameID&) -> Value { return Value(1); }));
      box.reset();
    }
    EXPECT_EQ(lazyFrozenDestroyed, 1);
  }

  // 4. Mixed `defineOn`, empty `defineOn`, frozen mixed target, and invalid prototype error cleanup.
  {
    Object target(rt);
    target.setProperty(rt, "keep", 1);

    chamois::jsi::PropertyBatch emptyBatch;
    EXPECT_TRUE(emptyBatch.defineOn(ir, target));
    EXPECT_EQ(target.getProperty(rt, "keep").getNumber(), 1.0);

    chamois::jsi::PropertyBatch mixed(4);
    mixed
        .addValue("v", Value(9))
        .addHostFunction(
            "fn",
            1,
            [](Runtime&, const Value&, const Value* args, size_t count) -> Value {
              return Value((count > 0 ? args[0].getNumber() : 0.0) + 1.0);
            })
        .addLazy("lz");
    EXPECT_TRUE(mixed.defineOn(
        ir,
        target,
        [](Runtime&, const Object&, const PropNameID&) -> Value { return Value(77); }));
    EXPECT_EQ(target.getProperty(rt, "keep").getNumber(), 1.0);
    EXPECT_EQ(target.getProperty(rt, "v").getNumber(), 9.0);
    EXPECT_EQ(target.getPropertyAsFunction(rt, "fn").call(rt, Value(4)).getNumber(), 5.0);
    EXPECT_EQ(target.getProperty(rt, "lz").getNumber(), 77.0);

    int errDestroyed = 0;
    Object frozen = eval("Object.freeze({ f: 1 })").getObject(rt);
    {
      auto b1 = std::make_shared<LifecycleCounter>();
      b1->destroyed = &errDestroyed;
      auto b2 = std::make_shared<LifecycleCounter>();
      b2->destroyed = &errDestroyed;
      chamois::jsi::PropertyBatch frozenMixed(2);
      frozenMixed
          .addHostFunction(
              "m",
              0,
              [b1](Runtime&, const Value&, const Value*, size_t) -> Value { return Value(1); })
          .addLazy("l");
      EXPECT_FALSE(frozenMixed.defineOn(
          ir,
          frozen,
          [b2](Runtime&, const Object&, const PropNameID&) -> Value { return Value(2); }));
      b1.reset();
      b2.reset();
    }
    EXPECT_EQ(errDestroyed, 2);

    {
      auto b3 = std::make_shared<LifecycleCounter>();
      b3->destroyed = &errDestroyed;
      chamois::jsi::PropertyBatch badProto(1);
      badProto.addHostFunction(
          "m",
          0,
          [b3](Runtime&, const Value&, const Value*, size_t) -> Value { return Value(1); });
      EXPECT_THROW(badProto.createObject(ir, Value(42)), JSError);
      b3.reset();
    }
    EXPECT_EQ(errDestroyed, 3);
  }

  // 4b. Lazy redefinition over configurable/non-configurable own properties (no shadowing or zombie
  //     resurrection on `delete`) and duplicate key order consistency (`["a", "b", "a"]` -> `["a", "b"]`).
  {
    Object target = eval(R"JS(
      (() => {
        const o = { a: "oldA", b: "oldB", keep: 1 };
        Object.defineProperty(o, "locked", {
          value: "fixed",
          writable: false,
          enumerable: true,
          configurable: false
        });
        return o;
      })()
    )JS").getObject(rt);
    rt.global().setProperty(rt, "__pbRedef", target);

    // Warm up PIC reads before redefining `a` and `b` as lazy.
    eval("for (let i = 0; i < 20; i++) { __pbRedef.a; __pbRedef.b; }");

    // Lazy-only `defineOn` redefining configurable own property `a`.
    int lazyCallsA = 0;
    chamois::jsi::PropertyBatch redefA(1);
    redefA.addLazy("a");
    EXPECT_TRUE(redefA.defineOn(
        ir,
        target,
        [&lazyCallsA](Runtime& r, const Object&, const PropNameID&) -> Value {
          lazyCallsA++;
          return String::createFromAscii(r, "lazyA");
        }));
    EXPECT_EQ(lazyCallsA, 0);

    // Mixed `defineOn` redefining configurable own property `b` alongside eager `e`.
    int lazyCallsB = 0;
    chamois::jsi::PropertyBatch redefB(2);
    redefB.addValue("e", Value(55)).addLazy("b");
    EXPECT_TRUE(redefB.defineOn(
        ir,
        target,
        [&lazyCallsB](Runtime& r, const Object&, const PropNameID&) -> Value {
          lazyCallsB++;
          return String::createFromAscii(r, "lazyB");
        }));
    EXPECT_EQ(lazyCallsB, 0);

    // Delete `b` BEFORE materialization: resolver must not run, next read must stay undefined.
    EXPECT_EQ(
        eval("const db = delete __pbRedef.b; [db, 'b' in __pbRedef, __pbRedef.b === undefined].join('|')")
            .getString(rt)
            .utf8(rt),
        "true|false|true");
    EXPECT_EQ(lazyCallsB, 0);

    // Read `a` (must resolve lazy value, not old own value), then delete `a` (no resurrection).
    EXPECT_EQ(target.getProperty(rt, "a").getString(rt).utf8(rt), "lazyA");
    EXPECT_EQ(lazyCallsA, 1);
    EXPECT_EQ(
        eval("const da = delete __pbRedef.a; [da, 'a' in __pbRedef, __pbRedef.a === undefined].join('|')")
            .getString(rt)
            .utf8(rt),
        "true|false|true");
    EXPECT_EQ(lazyCallsA, 1);
    EXPECT_EQ(target.getProperty(rt, "e").getNumber(), 55.0);

    // Reject non-configurable own property `locked` in both lazy-only and mixed `defineOn`,
    // releasing all boxes with zero partial mutation.
    int rejectDestroyed = 0;
    {
      auto r1 = std::make_shared<LifecycleCounter>();
      r1->destroyed = &rejectDestroyed;
      chamois::jsi::PropertyBatch badLazy(2);
      badLazy.addLazy("neverAdded1").addLazy("locked");
      EXPECT_FALSE(badLazy.defineOn(
          ir,
          target,
          [r1](Runtime&, const Object&, const PropNameID&) -> Value { return Value(0); }));
      r1.reset();
    }
    EXPECT_EQ(rejectDestroyed, 1);

    {
      auto r2 = std::make_shared<LifecycleCounter>();
      r2->destroyed = &rejectDestroyed;
      auto r3 = std::make_shared<LifecycleCounter>();
      r3->destroyed = &rejectDestroyed;
      chamois::jsi::PropertyBatch badMixed(2);
      badMixed
          .addHostFunction(
              "neverAdded2",
              0,
              [r2](Runtime&, const Value&, const Value*, size_t) -> Value { return Value(1); })
          .addLazy("locked");
      EXPECT_FALSE(badMixed.defineOn(
          ir,
          target,
          [r3](Runtime&, const Object&, const PropNameID&) -> Value { return Value(2); }));
      r2.reset();
      r3.reset();
    }
    EXPECT_EQ(rejectDestroyed, 3);
    EXPECT_EQ(
        eval("[__pbRedef.locked, 'neverAdded1' in __pbRedef, 'neverAdded2' in __pbRedef].join('|')")
            .getString(rt)
            .utf8(rt),
        "fixed|false|false");

    // Duplicate key order consistency: ["a", "b", "a"] -> Object.keys is ["a", "b"] with the
    // second "a"'s value/attrs across lazy-only defineOn, mixed defineOn, and createObject.
    {
      Object lazyDupObj(rt);
      chamois::jsi::PropertyBatch lazyDup(3);
      lazyDup
          .addLazy("a", CH_PROP_ATTR_CONFIGURABLE)
          .addLazy("b", CH_PROP_ATTR_DEFAULT)
          .addLazy("a", CH_PROP_ATTR_DEFAULT);
      EXPECT_TRUE(lazyDup.defineOn(
          ir,
          lazyDupObj,
          [](Runtime& r, const Object&, const PropNameID& name) -> Value {
            return Value(name.utf8(r) == "a" ? 11 : 22);
          }));
      rt.global().setProperty(rt, "__pbLazyDup", lazyDupObj);
      EXPECT_EQ(
          eval("[Object.keys(__pbLazyDup).join(','), __pbLazyDup.a, __pbLazyDup.b].join('|')")
              .getString(rt)
              .utf8(rt),
          "a,b|11|22");
    }

    {
      int supDestroyed = 0;
      auto sup = std::make_shared<LifecycleCounter>();
      sup->destroyed = &supDestroyed;
      Object mixedDupObj(rt);
      chamois::jsi::PropertyBatch mixedDup(4);
      mixedDup
          .addHostFunction(
              "a",
              0,
              [sup](Runtime&, const Value&, const Value*, size_t) -> Value { return Value(-1); },
              CH_PROP_ATTR_CONFIGURABLE)
          .addValue("b", Value(2))
          .addValue("a", Value(3), CH_PROP_ATTR_DEFAULT)
          .addLazy("z");
      EXPECT_TRUE(mixedDup.defineOn(
          ir,
          mixedDupObj,
          [](Runtime&, const Object&, const PropNameID&) -> Value { return Value(9); }));
      sup.reset();
      EXPECT_EQ(supDestroyed, 1);
      rt.global().setProperty(rt, "__pbMixedDup", mixedDupObj);
      EXPECT_EQ(
          eval("const d = Object.getOwnPropertyDescriptor(__pbMixedDup, 'a'); [Object.keys(__pbMixedDup).join(','), __pbMixedDup.a, __pbMixedDup.b, __pbMixedDup.z, d.writable, d.enumerable].join('|')")
              .getString(rt)
              .utf8(rt),
          "a,b,z|3|2|9|true|true");
    }

    {
      // createObject duplicate key order across all 3 dedup tiers (<= 24, 25..128, > 128).
      for (int extra : {1, 30, 135}) {
        chamois::jsi::PropertyBatch b(static_cast<size_t>(extra + 2));
        b.addValue("first", Value(1), CH_PROP_ATTR_ENUMERABLE);
        for (int i = 0; i < extra; ++i) {
          b.addValue("k" + std::to_string(i), Value(i));
        }
        b.addValue("first", Value(777), CH_PROP_ATTR_DEFAULT);
        auto objOpt = b.createObject(ir);
        EXPECT_TRUE(objOpt.has_value());
        if (!objOpt.has_value()) continue;
        rt.global().setProperty(rt, "__pbTierDup", *objOpt);
        std::string expected = std::to_string(extra + 1) + "|first|k0|k" +
            std::to_string(extra - 1) + "|777|true";
        EXPECT_EQ(
            eval("const ks = Object.keys(__pbTierDup); const d = Object.getOwnPropertyDescriptor(__pbTierDup, 'first'); [ks.length, ks[0], ks[1], ks[ks.length - 1], __pbTierDup.first, d.writable].join('|')")
                .getString(rt)
                .utf8(rt),
            expected);
      }
    }
  }

  // 5. Non-Chamois runtime fallback: `castInterface` returns nullptr for `IChamoisRuntime::uuid`.
  {
    class NonChamoisRuntime final : public facebook::jsi::RuntimeDecorator<facebook::jsi::Runtime> {
     public:
      explicit NonChamoisRuntime(facebook::jsi::Runtime& plain)
          : RuntimeDecorator<facebook::jsi::Runtime>(plain) {}
      facebook::jsi::ICast* castInterface(const facebook::jsi::UUID& interfaceUUID) override {
        if (interfaceUUID == chamois::jsi::IChamoisRuntime::uuid) {
          return nullptr;
        }
        return RuntimeDecorator<facebook::jsi::Runtime>::castInterface(interfaceUUID);
      }
    };

    NonChamoisRuntime nonChamois(rt);
    facebook::jsi::IRuntime& nonChamoisIR = nonChamois;
    EXPECT_EQ(chamois::jsi::asChamoisRuntime(nonChamoisIR), nullptr);

    Object target(rt);
    chamois::jsi::PropertyBatch emptyBatch;
    EXPECT_FALSE(emptyBatch.defineOn(nonChamoisIR, target));
    EXPECT_FALSE(emptyBatch.createObject(nonChamoisIR).has_value());

    chamois::jsi::PropertyBatch nonEmpty(1);
    nonEmpty.addValue("x", Value(1));
    EXPECT_FALSE(nonEmpty.defineOn(nonChamoisIR, target));
    EXPECT_FALSE(nonEmpty.createObject(nonChamoisIR).has_value());

    auto clsOpt = chamois::jsi::createClass(
        nonChamoisIR,
        PropNameID::forAscii(rt, "NoClass"),
        [](Runtime&, const Value&, const Value*, size_t) -> Value { return Value::undefined(); });
    EXPECT_FALSE(clsOpt.has_value());

    chamois::jsi::LazyPropertySpec lspec{"k", 1, CH_LAZY_ATTR_DEFAULT};
    EXPECT_FALSE(chamois::jsi::defineLazyProperties(
        nonChamoisIR,
        target,
        &lspec,
        1,
        [](Runtime&, const Object&, const PropNameID&) -> Value { return Value(1); }));

    chamois::jsi::PropertyDescriptor desc = chamois::jsi::PropertyDescriptor::data("x", Value(1));
    EXPECT_FALSE(chamois::jsi::defineProperties(nonChamoisIR, target, &desc, 1));
    EXPECT_FALSE(
        chamois::jsi::createObjectWithProperties(nonChamoisIR, Value::undefined(), &desc, 1)
            .has_value());
  }
}

TEST_P(JSITest, ChamoisBorrowedHandlesGCAndCrossThreadEscape) {
  // 1. Borrowed thisVal and args (object, string, symbol, bigint) survive nested calls + minor/major GC.
  std::vector<Value> escapedValues;
  std::vector<PropNameID> escapedNames;
  Function inner = Function::createFromHostFunction(
      rt,
      PropNameID::forAscii(rt, "inner"),
      4,
      [&](Runtime& r, const Value& thisVal, const Value* args, size_t count) -> Value {
        EXPECT_EQ(count, 4u);
        // Trigger allocations and major GC before reading borrowed handles.
        for (int i = 0; i < 64; i++) {
          Object tmp(r);
          tmp.setProperty(r, "i", i);
        }
        r.instrumentation().collectGarbage("inner");
        // Clone borrowed thisVal and all 4 borrowed args to escape this frame.
        escapedValues.emplace_back(r, thisVal);
        for (size_t i = 0; i < count; i++) {
          escapedValues.emplace_back(r, args[i]);
        }
        Object receiver = thisVal.getObject(r);
        Object obj = args[0].getObject(r);
        String str = args[1].getString(r);
        Symbol sym = args[2].getSymbol(r);
        BigInt bi = args[3].getBigInt(r);
        EXPECT_TRUE(sym.toString(r).find("tok") != std::string::npos);
        return Value(
            receiver.getProperty(r, "tag").getNumber() +
            obj.getProperty(r, "v").getNumber() +
            static_cast<double>(str.utf8(r).size()) +
            static_cast<double>(bi.getInt64(r)));
      });
  Function outer = Function::createFromHostFunction(
      rt,
      PropNameID::forAscii(rt, "outer"),
      4,
      [&](Runtime& r, const Value& thisVal, const Value* args, size_t count) -> Value {
        // Re-enter JS which calls `inner`, forcing nested BorrowedFrame chains + GC.
        Value res = inner.callWithThis(r, thisVal.getObject(r), args, count);
        r.instrumentation().collectGarbage("outer");
        // Original borrowed handles in `outer` must still be valid after inner + GC.
        EXPECT_EQ(thisVal.getObject(r).getProperty(r, "tag").getNumber(), 10.0);
        EXPECT_EQ(args[0].getObject(r).getProperty(r, "v").getNumber(), 20.0);
        EXPECT_EQ(args[1].getString(r).utf8(r), "borrowed-str");
        EXPECT_EQ(args[3].getBigInt(r).getInt64(r), 42);
        return res;
      });
  // >8 args path (hostFunctionCallManyArgs)
  Function manyArgs = Function::createFromHostFunction(
      rt,
      PropNameID::forAscii(rt, "manyArgs"),
      10,
      [](Runtime& r, const Value& thisVal, const Value* args, size_t count) -> Value {
        r.instrumentation().collectGarbage("many");
        double sum = thisVal.getObject(r).getProperty(r, "tag").getNumber();
        for (size_t i = 0; i < count; i++) {
          sum += args[i].isObject()
              ? args[i].getObject(r).getProperty(r, "v").getNumber()
              : args[i].getNumber();
        }
        return Value(sum);
      });

  // HostObject & lazy resolver escaping borrowed PropNameID and Value
  struct EscapeHostObject : HostObject {
    std::vector<Value>& vals;
    std::vector<PropNameID>& names;
    EscapeHostObject(std::vector<Value>& v, std::vector<PropNameID>& n)
        : vals(v), names(n) {}
    Value get(Runtime& r, const PropNameID& name) override {
      names.push_back(PropNameID::forUtf8(r, name.utf8(r)));
      names.emplace_back(r, name);
      r.instrumentation().collectGarbage("ho-get");
      return String::createFromUtf8(r, name.utf8(r));
    }
    void set(Runtime& r, const PropNameID& name, const Value& value) override {
      names.emplace_back(r, name);
      r.instrumentation().collectGarbage("ho-set");
      vals.emplace_back(r, value);
    }
  };

  Object holder(rt);
  holder.setProperty(rt, "tag", 10);
  holder.setProperty(rt, "outer", outer);
  holder.setProperty(rt, "manyArgs", manyArgs);
  rt.global().setProperty(rt, "holder", holder);
  rt.global().setProperty(
      rt,
      "escHo",
      Object::createFromHostObject(
          rt, std::make_shared<EscapeHostObject>(escapedValues, escapedNames)));

  Object lazyHolder(rt);
  chamois::jsi::LazyPropertySpec lspec{"prop", 4, CH_LAZY_ATTR_DEFAULT};
  chamois::jsi::defineLazyProperties(
      rt,
      lazyHolder,
      &lspec,
      1,
      [&](Runtime& r, const Object& obj, const PropNameID& name) -> Value {
        escapedNames.emplace_back(r, name);
        escapedValues.emplace_back(r, obj);
        r.instrumentation().collectGarbage("lazy");
        return Value(static_cast<double>(name.utf8(r).size()));
      });
  rt.global().setProperty(rt, "lazyHolder", lazyHolder);

  Value r1 = eval(
      "var total = 0;"
      "for (var i = 0; i < 15; i++) {"
      "  total += holder.outer({ v: 20 }, 'borrowed-str', Symbol('tok'), 42n);"
      "}"
      "escHo.alpha = { k: 99 };"
      "var hoName = escHo.beta;"
      "var mSum = holder.manyArgs(1, { v: 2 }, 3, 4, { v: 5 }, 6, 7, 8, 9, { v: 10 });"
      "total + lazyHolder.prop + mSum + (hoName === 'beta' ? 1000 : 0);");
  // 15 * (10 + 20 + 12 + 42) = 15 * 84 = 1260; lazy = 4; mSum = 10 + 55 = 65; + 1000 = 2329
  EXPECT_EQ(r1.getNumber(), 2329.0);
  EXPECT_TRUE(escapedValues.size() > 50u);
  EXPECT_TRUE(escapedNames.size() > 3u);

  // Release all cloned/escaped handles on a background thread while JS thread allocates + GCs.
  std::thread bg(
      [vals = std::move(escapedValues), names = std::move(escapedNames)]() mutable {
        vals.clear();
        names.clear();
      });
  for (int i = 0; i < 500; i++) {
    Object o(rt);
    o.setProperty(rt, "x", i);
  }
  rt.instrumentation().collectGarbage("after-escape");
  bg.join();
  rt.instrumentation().collectGarbage("after-join");
}

TEST_P(JSITest, ChamoisQuickenedJsiMethodDispatch) {
  // Exercise CH_XOP_CALL_METHOD_JSI across:
  //  - own inline slots (<= 8 properties)
  //  - own overflow slots (> 8 properties, e.g. 16-method module)
  //  - prototype inline & prototype overflow slots (createClass / Object.create)
  //  - polymorphic site mixing JSI HostFunction and JS closure + live method overwrite
  //  - JSError thrown from a quickened JSI method site with stack trace intact
  Object mod(rt);
  for (int i = 0; i < 16; i++) {
    std::string name = "f" + std::to_string(i);
    mod.setProperty(
        rt,
        name.c_str(),
        Function::createFromHostFunction(
            rt,
            PropNameID::forAscii(rt, name),
            1,
            [i](Runtime&, const Value&, const Value* args, size_t count) -> Value {
              double a = count > 0 ? args[0].getNumber() : 0.0;
              return Value(a + static_cast<double>(i));
            }));
  }
  mod.setProperty(
      rt,
      "boom",
      Function::createFromHostFunction(
          rt,
          PropNameID::forAscii(rt, "boom"),
          0,
          [](Runtime& r, const Value&, const Value*, size_t) -> Value {
            throw JSError(r, "quickened-boom");
          }));
  rt.global().setProperty(rt, "qMod", mod);

  Object proto(rt);
  for (int i = 0; i < 14; i++) {
    std::string name = "p" + std::to_string(i);
    proto.setProperty(
        rt,
        name.c_str(),
        Function::createFromHostFunction(
            rt,
            PropNameID::forAscii(rt, name),
            1,
            [i](Runtime& r, const Value& thisVal, const Value* args, size_t) -> Value {
              double base = thisVal.getObject(r).getProperty(r, "base").getNumber();
              return Value(base + args[0].getNumber() + static_cast<double>(i));
            }));
  }
  rt.global().setProperty(rt, "qProto", proto);

  Value res = eval(
      "function runAll() {"
      "  var s = 0;"
      "  var inst = Object.create(qProto);"
      "  inst.base = 100;"
      "  var deep = Object.create(inst);"
      "  for (var i = 0; i < 20; i++) {"
      "    s += qMod.f0(1);"    // own inline
      "    s += qMod.f15(1);"   // own overflow
      "    s += inst.p1(2);"    // proto inline
      "    s += inst.p12(2);"   // proto overflow
      "    s += deep.p1(2);"    // deep proto inline
      "  }"
      "  return s;"
      "}"
      "runAll();");
  // Per iter: (1+0) + (1+15) + (100+2+1) + (100+2+12) + (100+2+1) = 1 + 16 + 103 + 114 + 103 = 337
  EXPECT_EQ(res.getNumber(), 20.0 * 337.0);

  // Polymorphic call site: starts as JSI HostFunction (quickens to CH_XOP_CALL_METHOD_JSI),
  // then switches to JS closure, then overwrites method on original object with JS function.
  Value poly = eval(
      "function callF0(o, x) { return o.f0(x); }"
      "var jsObj = { f0: function(x) { return x * 10; } };"
      "var acc = 0;"
      "for (var i = 0; i < 10; i++) acc += callF0(qMod, 3);"
      "for (var i = 0; i < 10; i++) acc += callF0(jsObj, 3);"
      "qMod.f0 = function(x) { return x + 100; };"
      "for (var i = 0; i < 5; i++) acc += callF0(qMod, 3);"
      "acc;");
  // 10*3 + 10*30 + 5*103 = 30 + 300 + 515 = 845
  EXPECT_EQ(poly.getNumber(), 845.0);

  // Exception thrown from a quickened CH_XOP_CALL_METHOD_JSI site preserves stack line.
  Value errMsg = eval(
      "function triggerBoom(n) {\n"
      "  for (var i = 0; i < n; i++) {\n"
      "    if (i === 5) qMod.boom();\n"
      "    else qMod.f1(i);\n"
      "  }\n"
      "}\n"
      "var out = '';\n"
      "try { triggerBoom(10); } catch (e) { out = e.message + '|' + String(e.stack); }\n"
      "out;");
  std::string errStr = errMsg.getString(rt).utf8(rt);
  EXPECT_TRUE(errStr.find("quickened-boom") != std::string::npos);
  EXPECT_TRUE(errStr.find("triggerBoom") != std::string::npos);
}

TEST_P(JSITest, ChamoisMicrotaskErrors) {
  // drainMicrotasks throws the value that a microtask throws. The next call continues with the queue.
  eval(
      "var log = [];"
      "queueMicrotask(function () { log.push('a'); });"
      "queueMicrotask(function () { throw new RangeError('first'); });"
      "queueMicrotask(function () { throw 'second'; });"
      "queueMicrotask(function () { log.push('b'); });");
  bool threw = false;
  try {
    rt.drainMicrotasks();
  } catch (const JSError& error) {
    threw = true;
    EXPECT_EQ(error.getMessage(), "first");
    EXPECT_TRUE(error.value().isObject());
    EXPECT_TRUE(error.value().getObject(rt).instanceOf(rt, rt.global().getPropertyAsFunction(rt, "RangeError")));
  }
  EXPECT_TRUE(threw);
  threw = false;
  try {
    rt.drainMicrotasks();
  } catch (const JSError& error) {
    threw = true;
    EXPECT_TRUE(error.value().isString());
  }
  EXPECT_TRUE(threw);
  EXPECT_TRUE(rt.drainMicrotasks());
  EXPECT_EQ(eval("log.join()").getString(rt).utf8(rt), "a,b");
}

TEST_P(JSITest, ChamoisPromiseRejectionTracker) {
  std::optional<Function> tracker = chamois::jsi::makePromiseRejectionTracker(rt);
  EXPECT_TRUE(tracker.has_value());
  if (!tracker) return;
  rt.global().setProperty(rt, "enable", *tracker);
  eval(
      "var log = [], timers = new Map(), nextTimer = 1, names = new Map();"
      "function setTimeout(f, ms) { timers.set(nextTimer, { f: f, ms: ms }); return nextTimer++; }"
      "function clearTimeout(id) { if (timers.delete(id)) log.push('clear'); }"
      "function run(ms) { for (var e of [...timers]) if (e[1].ms <= ms) { timers.delete(e[0]); e[1].f(); } }"
      "function text(e) { return e instanceof Error ? e.name : String(e); }"
      "function take() { var s = log.join('|'); log = []; return s; }"
      "function ignore() {}"
      "var warnings = []; if (typeof console === 'undefined') globalThis.console = {}; console.warn = function (s) { log.push('warn ' + s.split('\\n')[0]); };");
  auto take = [&] {
    rt.drainMicrotasks();
    return eval("take()").getString(rt).utf8(rt);
  };
  // Before a call of the function, nothing is reported.
  eval("Promise.reject(0); (async function () { throw 1; })();");
  EXPECT_EQ(take(), "");

  // With timers.
  eval(
      "enable({ allRejections: true,"
      "  onUnhandled: function (id, e, p) { log.push('unhandled ' + id + ' ' + text(e) + ' ' + (p instanceof Promise)); },"
      "  onHandled: function (id, e, p) { log.push('handled ' + id + ' ' + text(e) + ' ' + (p instanceof Promise)); } });"
      "var a = Promise.reject('a'), b = Promise.reject(new TypeError('b')), c = Promise.reject('c');"
      "Promise.reject('d').catch(ignore); c.catch(ignore);");
  EXPECT_EQ(take(), "clear|clear");
  eval("run(100);");
  EXPECT_EQ(take(), "unhandled 0 TypeError true");
  eval("run(2000); a.catch(ignore); a.catch(ignore); b.then(ignore, ignore);");
  EXPECT_EQ(take(), "unhandled 1 a true|handled 1 a true|handled 0 TypeError true");
  eval("var e = (async function () { await null; throw 'e'; })();");
  rt.drainMicrotasks();
  EXPECT_EQ(eval("timers.size").getNumber(), 1);

  // Without timers. A handler stops the timer of the earlier options, and `onHandle` does not get that promise.
  eval(
      "enable({ onReject: function (p, e) { names.set(p, text(e)); log.push('reject ' + text(e)); },"
      "  onHandle: function (p) { log.push('handle ' + names.get(p)); } });"
      "e.catch(ignore); var f = Promise.reject('f'); f.catch(ignore); f.catch(ignore); Promise.reject(new RangeError('g'));");
  EXPECT_EQ(take(), "clear|reject f|handle f|reject RangeError");
  EXPECT_EQ(eval("timers.size").getNumber(), 0);

  // The default options: only errors that are usually mistakes, in the console.
  eval("enable(); var h = Promise.reject(new TypeError('h')); Promise.reject('i'); f = Promise.reject(null); run(2000); h.catch(ignore);");
  EXPECT_EQ(take(), "warn Possible unhandled promise rejection (id: 0):|warn Promise rejection handled (id: 0)");
  eval("enable({ whitelist: [Error], onUnhandled: function (id, e) { log.push(id + text(e)); } });"
       "Promise.reject(new SyntaxError('j')); Promise.reject('k'); run(2000);");
  EXPECT_EQ(take(), "0SyntaxError");

  // Changed built-in objects and functions that throw do not change the program.
  eval(
      "WeakMap.prototype.get = WeakMap.prototype.set = WeakMap.prototype.delete = function () { log.push('wrong'); };"
      "enable({ onReject: function (p, e) { log.push('reject ' + e); throw new Error('x'); }, onHandle: function () { log.push('handle'); throw 1; } });"
      "Promise.reject('l').catch(function (e) { log.push('caught ' + e); });");
  EXPECT_EQ(take(), "reject l|handle|caught l");
}

TEST_P(JSITest, ChamoisTextCodingGlobals) {
  // React Native apps expect TextEncoder and TextDecoder from the engine.
  EXPECT_EQ(
      eval("[typeof TextEncoder, typeof TextDecoder, Object.getOwnPropertyNames(globalThis).includes('TextDecoder'),"
           " new TextDecoder().decode(new TextEncoder().encode('caf\\u00e9 \\u{1F600}')).length].join()")
          .getString(rt)
          .utf8(rt),
      "function,function,true,7");
  Function decoder = rt.global().getPropertyAsFunction(rt, "TextDecoder");
  Object instance = decoder.callAsConstructor(rt).getObject(rt);
  EXPECT_TRUE(instance.instanceOf(rt, decoder));
  ArrayBuffer bytes = eval("new Uint8Array([0xE2, 0x82, 0xAC]).buffer").getObject(rt).getArrayBuffer(rt);
  EXPECT_EQ(
      instance.getPropertyAsFunction(rt, "decode").callWithThis(rt, instance, bytes).getString(rt).utf8(rt),
      "\u20AC");
}

TEST_P(JSITest, ChamoisBackgroundJsiFinalization) {
  const std::thread::id jsThreadId = std::this_thread::get_id();
  std::atomic<int> destroyedCount{0};
  std::atomic<int> offJsThreadCount{0};
  std::atomic<int> onJsThreadCount{0};

  struct TrackedNativeState : NativeState {
    std::thread::id jsId;
    std::atomic<int>& destroyed;
    std::atomic<int>& offJs;
    std::atomic<int>& onJs;
    // Hold JSI handles inside the NativeState to verify cross-thread release into ChJsiHandlePool.
    std::optional<Object> heldObj;
    std::optional<WeakObject> heldWeak;

    TrackedNativeState(
        std::thread::id js,
        std::atomic<int>& d,
        std::atomic<int>& off,
        std::atomic<int>& on,
        Object obj,
        WeakObject weak)
        : jsId(js),
          destroyed(d),
          offJs(off),
          onJs(on),
          heldObj(std::move(obj)),
          heldWeak(std::move(weak)) {}

    ~TrackedNativeState() override {
      if (std::this_thread::get_id() == jsId) {
        onJs.fetch_add(1, std::memory_order_relaxed);
      } else {
        offJs.fetch_add(1, std::memory_order_relaxed);
      }
      destroyed.fetch_add(1, std::memory_order_release);
    }
  };

  struct TrackedHostObject : HostObject {
    std::thread::id jsId;
    std::atomic<int>& destroyed;
    std::atomic<int>& offJs;
    std::optional<String> heldStr;

    TrackedHostObject(
        std::thread::id js,
        std::atomic<int>& d,
        std::atomic<int>& off,
        String s)
        : jsId(js), destroyed(d), offJs(off), heldStr(std::move(s)) {}

    ~TrackedHostObject() override {
      if (std::this_thread::get_id() != jsId) {
        offJs.fetch_add(1, std::memory_order_relaxed);
      }
      destroyed.fetch_add(1, std::memory_order_release);
    }
  };

  // 1. Overwriting NativeState destroys the previous NativeState synchronously on the JS thread.
  {
    Object obj(rt);
    Object keptA(rt);
    Object keptB(rt);
    obj.setNativeState(
        rt,
        std::make_shared<TrackedNativeState>(
            jsThreadId,
            destroyedCount,
            offJsThreadCount,
            onJsThreadCount,
            Object(rt),
            WeakObject(rt, keptA)));
    obj.setNativeState(
        rt,
        std::make_shared<TrackedNativeState>(
            jsThreadId,
            destroyedCount,
            offJsThreadCount,
            onJsThreadCount,
            Object(rt),
            WeakObject(rt, keptB)));
    EXPECT_EQ(destroyedCount.load(std::memory_order_acquire), 1);
    EXPECT_EQ(onJsThreadCount.load(std::memory_order_relaxed), 1);
    obj.setNativeState(rt, nullptr);
    EXPECT_EQ(destroyedCount.load(std::memory_order_acquire), 2);
    EXPECT_EQ(onJsThreadCount.load(std::memory_order_relaxed), 2);
  }

  // 2. Dead NativeStates, HostObjects, and HostFunctions collected by GC finalize off the JS thread.
  destroyedCount.store(0);
  offJsThreadCount.store(0);
  onJsThreadCount.store(0);
  {
    Object anchor(rt);
    for (int i = 0; i < 64; ++i) {
      Object nsObj(rt);
      nsObj.setNativeState(
          rt,
          std::make_shared<TrackedNativeState>(
              jsThreadId,
              destroyedCount,
              offJsThreadCount,
              onJsThreadCount,
              Object(rt),
              WeakObject(rt, anchor)));

      (void)Object::createFromHostObject(
          rt,
          std::make_shared<TrackedHostObject>(
              jsThreadId,
              destroyedCount,
              offJsThreadCount,
              String::createFromAscii(rt, "ho-held")));

      auto fnTag = std::make_shared<TrackedNativeState>(
          jsThreadId,
          destroyedCount,
          offJsThreadCount,
          onJsThreadCount,
          Object(rt),
          WeakObject(rt, anchor));
      (void)Function::createFromHostFunction(
          rt,
          PropNameID::forAscii(rt, "deadFn"),
          0,
          [fnTag](Runtime&, const Value&, const Value*, size_t) -> Value {
            return Value::undefined();
          });
    }
  }
  // collectGarbage() must drain the background finalizer queue deterministically before returning.
  rt.instrumentation().collectGarbage("drain-background-finalizers");
  EXPECT_EQ(destroyedCount.load(std::memory_order_acquire), 64 * 3);
  EXPECT_EQ(offJsThreadCount.load(std::memory_order_relaxed), 64 * 3);

  // 3. Dedicated runtime teardown with both GC-finalized and teardown-surviving native objects,
  //    tested in both unchecked (mode 0) and locked multi-thread (mode 2) runtimes.
  for (uint8_t mode : {uint8_t{0}, uint8_t{2}}) {
    std::atomic<int> tdDestroyed{0};
    std::atomic<int> tdOffJs{0};
    std::atomic<int> tdOnJs{0};
    {
      ChJsiRuntimeConfig cfg{};
      cfg.nurseryBytes = 256 * 1024;
      cfg.oldSemiSpaceBytes = 2 * 1024 * 1024;
      cfg.threadSafetyMode = mode;
      auto subRt = chamois::jsi::makeChamoisJSIRuntime(cfg);
      Object livePin(*subRt);
      for (int i = 0; i < 16; ++i) {
        Object dead(*subRt);
        dead.setNativeState(
            *subRt,
            std::make_shared<TrackedNativeState>(
                jsThreadId,
                tdDestroyed,
                tdOffJs,
                tdOnJs,
                Object(*subRt),
                WeakObject(*subRt, livePin)));
      }
      // Trigger minor GC to spawn the background thread before runtime destruction.
      subRt->evaluateJavaScript(
          std::make_shared<StringBuffer>(
              "for (let i = 0; i < 8000; i++) { const o = { i, s: 'x' + i }; }"),
          "churn.js");
      // Also pin one NativeState on globalThis so it survives until ~ChamoisJSIRuntime() Step 4.
      Object survivor(*subRt);
      survivor.setNativeState(
          *subRt,
          std::make_shared<TrackedNativeState>(
              jsThreadId,
              tdDestroyed,
              tdOffJs,
              tdOnJs,
              Object(*subRt),
              WeakObject(*subRt, livePin)));
      subRt->global().setProperty(*subRt, "__survivor", survivor);
    }
    EXPECT_EQ(tdDestroyed.load(std::memory_order_acquire), 17);
  }
}

TEST_P(JSITest, ChamoisPerObjectExternalMemoryPressure) {
  auto externalBytes = [&]() -> int64_t {
    return rt.instrumentation().getHeapInfo(false).at("chamois_externalBytes");
  };
  const int64_t baseline = externalBytes();

  // 1. Plain object: updates in place, hasNativeState stays false, hidden from JS, debits on GC.
  {
    Object plain(rt);
    plain.setProperty(rt, "a", 1);
    plain.setExternalMemoryPressure(rt, 128 * 1024);
    EXPECT_FALSE(plain.hasNativeState(rt));
    EXPECT_EQ(externalBytes(), baseline + 128 * 1024);
    plain.setExternalMemoryPressure(rt, 256 * 1024);
    EXPECT_EQ(externalBytes(), baseline + 256 * 1024);
    rt.global().setProperty(rt, "__extPlain", plain);
    EXPECT_EQ(
        eval("Reflect.ownKeys(__extPlain).join(',')").getString(rt).utf8(rt),
        "a");
    rt.global().setProperty(rt, "__extPlain", Value::undefined());
  }
  rt.instrumentation().collectGarbage("ext-plain");
  EXPECT_EQ(externalBytes(), baseline);

  // 2. HostObject: tracks pressure inline, updates in place, debits on GC.
  {
    struct DummyHostObject : HostObject {};
    Object ho = Object::createFromHostObject(rt, std::make_shared<DummyHostObject>());
    ho.setExternalMemoryPressure(rt, 300 * 1024);
    EXPECT_EQ(externalBytes(), baseline + 300 * 1024);
    ho.setExternalMemoryPressure(rt, 100 * 1024);
    EXPECT_EQ(externalBytes(), baseline + 100 * 1024);
  }
  rt.instrumentation().collectGarbage("ext-ho");
  EXPECT_EQ(externalBytes(), baseline);

  // 3. Object with NativeState: setting pressure before or after setNativeState stays exact.
  {
    struct DummyState : NativeState {};
    Object o1(rt);
    o1.setExternalMemoryPressure(rt, 50 * 1024);
    o1.setNativeState(rt, std::make_shared<DummyState>());
    EXPECT_TRUE(o1.hasNativeState(rt));
    EXPECT_EQ(externalBytes(), baseline + 50 * 1024);
    o1.setNativeState(rt, nullptr);
    EXPECT_EQ(externalBytes(), baseline + 50 * 1024);

    Object o2(rt);
    o2.setNativeState(rt, std::make_shared<DummyState>());
    o2.setExternalMemoryPressure(rt, 75 * 1024);
    EXPECT_EQ(externalBytes(), baseline + 125 * 1024);
  }
  rt.instrumentation().collectGarbage("ext-ns");
  EXPECT_EQ(externalBytes(), baseline);

  // 4. Uint8Array and ArrayBuffer (expo-modules-jsi pattern): accepted, not pinned, debited on GC.
  {
    Uint8Array ta = rt.createUint8Array(64);
    ArrayBuffer ab = ta.buffer(rt);
    const int64_t afterTaAlloc = externalBytes();
    ta.setExternalMemoryPressure(rt, 40 * 1024);
    ab.setExternalMemoryPressure(rt, 60 * 1024);
    EXPECT_EQ(externalBytes(), afterTaAlloc + 100 * 1024);
  }
  rt.instrumentation().collectGarbage("ext-ta");
  EXPECT_EQ(externalBytes(), baseline);

  // 5. Proxy must throw JSINativeException (matching Hermes).
  Object proxy = eval("new Proxy({}, {})").getObject(rt);
  EXPECT_THROW(proxy.setExternalMemoryPressure(rt, 1024), JSINativeException);

  // 6. Automatic GC triggers under repeated unweighted NativeState churn without collectGarbage().
  {
    ChJsiRuntimeConfig cfg{};
    cfg.nurseryBytes = 2 * 1024 * 1024;
    cfg.maxNurseryBytes = 2 * 1024 * 1024;
    cfg.oldSemiSpaceBytes = 16 * 1024 * 1024;
    auto subRt = chamois::jsi::makeChamoisJSIRuntime(cfg);
    std::atomic<int> autoDestroyed{0};
    struct CountingState : NativeState {
      std::atomic<int>& count;
      explicit CountingState(std::atomic<int>& c) : count(c) {}
      ~CountingState() override {
        count.fetch_add(1, std::memory_order_release);
      }
    };
    subRt->global().setProperty(
        *subRt,
        "__makeState",
        Function::createFromHostFunction(
            *subRt,
            PropNameID::forAscii(*subRt, "__makeState"),
            0,
            [&autoDestroyed](Runtime& r, const Value&, const Value*, size_t) -> Value {
              Object o(r);
              o.setNativeState(r, std::make_shared<CountingState>(autoDestroyed));
              return o;
            }));
    subRt->evaluateJavaScript(
        std::make_shared<StringBuffer>(
            "var win = new Array(1000).fill(null);"
            "for (var b = 0; b < 24; b++) {"
            "  for (var i = 0; i < 500; i++) {"
            "    var id = b * 500 + i;"
            "    var o = __makeState();"
            "    o.label = 'row-' + id;"
            "    win[id % 1000] = o;"
            "  }"
            "  for (var g = 0; g < 6000; g++) { var t = { g: g, a: [g, g + 1, g + 2, g + 3] }; }"
            "}"),
        "auto-native-churn.js");
    auto info = subRt->instrumentation().getHeapInfo(false);
    EXPECT_TRUE(info.at("chamois_majorGcCount") >= 1);
    EXPECT_TRUE(autoDestroyed.load(std::memory_order_acquire) > 4000);
    subRt->instrumentation().collectGarbage("drain-check");
    EXPECT_EQ(autoDestroyed.load(std::memory_order_acquire), 11000);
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
