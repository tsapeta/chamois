#pragma once

#include <exception>
#include <functional>
#include <iostream>
#include <map>
#include <set>
#include <sstream>
#include <string>
#include <type_traits>
#include <vector>

namespace testing {

struct FailureContext {
  int failureCount = 0;
  std::vector<std::string> messages;
};

inline FailureContext*& currentFailureContext() noexcept {
  static thread_local FailureContext* ctx = nullptr;
  return ctx;
}

class AssertionStream {
 public:
  AssertionStream(bool failed, const char* file, int line, const std::string& header)
      : failed_(failed) {
    if (failed_) {
      ss_ << file << ":" << line << ": " << header;
    }
  }

  ~AssertionStream() {
    if (failed_) {
      auto* ctx = currentFailureContext();
      if (ctx) {
        ctx->failureCount += 1;
        ctx->messages.push_back(ss_.str());
      } else {
        std::cerr << ss_.str() << "\n";
      }
    }
  }

  template <typename T>
  AssertionStream& operator<<(const T& v) {
    if (failed_) {
      ss_ << " " << v;
    }
    return *this;
  }

 private:
  bool failed_;
  std::ostringstream ss_;
};

template <typename T>
std::string formatVal(const T& v) {
  if constexpr (std::is_same_v<T, std::u16string>) {
    std::ostringstream os;
    os << "u16(len=" << v.size() << ")";
    return os.str();
  } else if constexpr (std::is_pointer_v<T> || std::is_same_v<T, std::nullptr_t>) {
    std::ostringstream os;
    os << static_cast<const void*>(v);
    return os.str();
  } else if constexpr (requires(std::ostringstream& os, const T& x) { os << x; }) {
    std::ostringstream os;
    os << v;
    return os.str();
  } else {
    return "<unprintable>";
  }
}

template <typename A, typename B>
bool eqCompare(const A& a, const B& b) {
  if constexpr (std::is_integral_v<A> && std::is_integral_v<B> &&
                std::is_signed_v<A> != std::is_signed_v<B>) {
    if constexpr (std::is_signed_v<A>) {
      return a >= 0 && static_cast<std::make_unsigned_t<A>>(a) == b;
    } else {
      return b >= 0 && a == static_cast<std::make_unsigned_t<B>>(b);
    }
  } else {
    return a == b;
  }
}

template <typename A, typename B>
bool geCompare(const A& a, const B& b) {
  if constexpr (std::is_integral_v<A> && std::is_integral_v<B> &&
                std::is_signed_v<A> != std::is_signed_v<B>) {
    if constexpr (std::is_signed_v<A>) {
      return a >= 0 && static_cast<std::make_unsigned_t<A>>(a) >= b;
    } else {
      return b < 0 || a >= static_cast<std::make_unsigned_t<B>>(b);
    }
  } else {
    return a >= b;
  }
}

class Test {
 public:
  virtual ~Test() = default;
  virtual void SetUp() {}
  virtual void TearDown() {}
  virtual void TestBody() = 0;
};

template <typename ParamType>
class TestWithParam : public Test {
 public:
  using ParamT = ParamType;

  static void SetParam(const ParamType* p) noexcept {
    param_ = p;
  }

  static const ParamType& GetParam() noexcept {
    return *param_;
  }

 private:
  static inline thread_local const ParamType* param_ = nullptr;
};

template <typename Container>
auto ValuesIn(const Container& c) {
  return c;
}

struct ParamTestEntry {
  std::string suite;
  std::string name;
  std::function<void(const void* paramPtr)> runner;
};

struct ParamInstanceEntry {
  std::string prefix;
  std::string suite;
  std::function<void(
      const std::string& filter,
      int& passed,
      int& failed,
      std::vector<std::string>& failedNames)>
      runAll;
};

inline std::vector<ParamTestEntry>& paramTestRegistry() {
  static std::vector<ParamTestEntry> reg;
  return reg;
}

inline std::vector<ParamInstanceEntry>& paramInstanceRegistry() {
  static std::vector<ParamInstanceEntry> reg;
  return reg;
}

} // namespace testing

#define TEST_P(test_suite_name, test_name)                                     \
  class test_suite_name##_##test_name##_Test : public test_suite_name {        \
   public:                                                                     \
    void TestBody() override;                                                  \
  };                                                                           \
  static const bool test_suite_name##_##test_name##_registered = []() {        \
    ::testing::paramTestRegistry().push_back(::testing::ParamTestEntry{        \
        #test_suite_name,                                                      \
        #test_name,                                                            \
        [](const void* paramPtr) {                                             \
          test_suite_name::SetParam(                                           \
              static_cast<const test_suite_name::ParamT*>(paramPtr));          \
          test_suite_name##_##test_name##_Test instance;                       \
          instance.SetUp();                                                    \
          instance.TestBody();                                                 \
          instance.TearDown();                                                 \
        }});                                                                   \
    return true;                                                               \
  }();                                                                         \
  void test_suite_name##_##test_name##_Test::TestBody()

#define INSTANTIATE_TEST_CASE_P(prefix, test_suite_name, generator)            \
  static const bool prefix##_##test_suite_name##_instantiated = []() {         \
    ::testing::paramInstanceRegistry().push_back(::testing::ParamInstanceEntry{\
        #prefix,                                                               \
        #test_suite_name,                                                      \
        [](const std::string& filter,                                          \
           int& passed,                                                        \
           int& failed,                                                        \
           std::vector<std::string>& failedNames) {                            \
          auto params = (generator);                                           \
          for (size_t pi = 0; pi < params.size(); ++pi) {                      \
            for (const auto& t : ::testing::paramTestRegistry()) {             \
              if (t.suite != #test_suite_name) {                               \
                continue;                                                      \
              }                                                                \
              std::string fullName = std::string(#prefix) + "/" + t.suite +    \
                  "." + t.name + "/" + std::to_string(pi);                     \
              if (!filter.empty() &&                                           \
                  fullName.find(filter) == std::string::npos) {                \
                continue;                                                      \
              }                                                                \
              ::testing::FailureContext ctx;                                   \
              ::testing::currentFailureContext() = &ctx;                       \
              try {                                                            \
                t.runner(&params[pi]);                                         \
              } catch (const std::exception& ex) {                             \
                ctx.failureCount += 1;                                         \
                ctx.messages.push_back(                                        \
                    std::string("Unhandled std::exception: ") + ex.what());    \
              } catch (...) {                                                  \
                ctx.failureCount += 1;                                         \
                ctx.messages.push_back("Unhandled unknown exception");         \
              }                                                                \
              ::testing::currentFailureContext() = nullptr;                    \
              if (ctx.failureCount == 0) {                                     \
                ++passed;                                                      \
                std::cout << "[  PASS  ] " << fullName << "\n";                \
              } else {                                                         \
                ++failed;                                                      \
                failedNames.push_back(fullName);                               \
                std::cout << "[  FAIL  ] " << fullName << "\n";                \
                for (const auto& m : ctx.messages) {                           \
                  std::cout << "    " << m << "\n";                            \
                }                                                              \
              }                                                                \
            }                                                                  \
          }                                                                    \
        }});                                                                   \
    return true;                                                               \
  }()

#define EXPECT_TRUE(cond)                                                      \
  ::testing::AssertionStream(                                                  \
      !static_cast<bool>(cond),                                                \
      __FILE__,                                                                \
      __LINE__,                                                                \
      "EXPECT_TRUE(" #cond ") failed")

#define EXPECT_FALSE(cond)                                                     \
  ::testing::AssertionStream(                                                  \
      static_cast<bool>(cond),                                                 \
      __FILE__,                                                                \
      __LINE__,                                                                \
      "EXPECT_FALSE(" #cond ") failed")

#define EXPECT_EQ(val1, val2)                                                  \
  [&]() {                                                                      \
    const auto& _v1 = (val1);                                                  \
    const auto& _v2 = (val2);                                                  \
    bool _ok = ::testing::eqCompare(_v1, _v2);                                 \
    return ::testing::AssertionStream(                                         \
        !_ok,                                                                  \
        __FILE__,                                                              \
        __LINE__,                                                              \
        _ok ? ""                                                               \
            : ("EXPECT_EQ(" #val1 ", " #val2 ") failed: " +                    \
               ::testing::formatVal(_v1) + " != " +                            \
               ::testing::formatVal(_v2)));                                    \
  }()

#define EXPECT_NE(val1, val2)                                                  \
  [&]() {                                                                      \
    const auto& _v1 = (val1);                                                  \
    const auto& _v2 = (val2);                                                  \
    bool _ok = !::testing::eqCompare(_v1, _v2);                                \
    return ::testing::AssertionStream(                                         \
        !_ok,                                                                  \
        __FILE__,                                                              \
        __LINE__,                                                              \
        _ok ? ""                                                               \
            : ("EXPECT_NE(" #val1 ", " #val2 ") failed: both are " +           \
               ::testing::formatVal(_v1)));                                    \
  }()

#define EXPECT_GE(val1, val2)                                                  \
  [&]() {                                                                      \
    const auto& _v1 = (val1);                                                  \
    const auto& _v2 = (val2);                                                  \
    bool _ok = ::testing::geCompare(_v1, _v2);                                 \
    return ::testing::AssertionStream(                                         \
        !_ok,                                                                  \
        __FILE__,                                                              \
        __LINE__,                                                              \
        _ok ? ""                                                               \
            : ("EXPECT_GE(" #val1 ", " #val2 ") failed: " +                    \
               ::testing::formatVal(_v1) + " < " +                             \
               ::testing::formatVal(_v2)));                                    \
  }()

#define EXPECT_THROW(stmt, exc_type)                                           \
  [&]() {                                                                      \
    bool _caughtExpected = false;                                              \
    std::string _errMsg;                                                       \
    try {                                                                      \
      stmt;                                                                    \
      _errMsg = "EXPECT_THROW(" #stmt ", " #exc_type "): did not throw";       \
    } catch (const exc_type&) {                                                \
      _caughtExpected = true;                                                  \
    } catch (const std::exception& _e) {                                       \
      _errMsg = std::string("EXPECT_THROW(" #stmt ", " #exc_type               \
                            "): threw different std::exception: ") +           \
          _e.what();                                                           \
    } catch (...) {                                                            \
      _errMsg = "EXPECT_THROW(" #stmt ", " #exc_type                           \
                "): threw unknown exception type";                             \
    }                                                                          \
    return ::testing::AssertionStream(!_caughtExpected, __FILE__, __LINE__, _errMsg); \
  }()

#define EXPECT_NO_THROW(stmt)                                                  \
  [&]() {                                                                      \
    bool _threw = false;                                                       \
    std::string _errMsg;                                                       \
    try {                                                                      \
      stmt;                                                                    \
    } catch (const std::exception& _e) {                                       \
      _threw = true;                                                           \
      _errMsg = std::string("EXPECT_NO_THROW(" #stmt ") threw: ") + _e.what(); \
    } catch (...) {                                                            \
      _threw = true;                                                           \
      _errMsg = "EXPECT_NO_THROW(" #stmt ") threw unknown exception";          \
    }                                                                          \
    return ::testing::AssertionStream(_threw, __FILE__, __LINE__, _errMsg);    \
  }()

#define FAIL()                                                                 \
  ::testing::AssertionStream(true, __FILE__, __LINE__, "FAIL()")
