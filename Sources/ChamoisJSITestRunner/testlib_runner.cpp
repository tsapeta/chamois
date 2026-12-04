#include "ChamoisJSIRuntime.h"

#include <cstdlib>
#include <iostream>
#include <string>
#include <vector>

#include <jsi/test/testlib.cpp>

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
