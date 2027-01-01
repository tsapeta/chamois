cmake_minimum_required(VERSION 3.16)
project(chamoisinstancejni LANGUAGES CXX)

set(CMAKE_CXX_STANDARD 20)
set(CMAKE_CXX_STANDARD_REQUIRED ON)

find_package(ReactAndroid REQUIRED CONFIG)
find_package(fbjni REQUIRED CONFIG)

set(CHAMOIS_ENGINE_SO "${CMAKE_CURRENT_SOURCE_DIR}/../jniLibs/${ANDROID_ABI}/libchamois_engine.so")
if(NOT EXISTS "${CHAMOIS_ENGINE_SO}")
  message(FATAL_ERROR "ChamoisReactNative: missing prebuilt engine library ${CHAMOIS_ENGINE_SO}")
endif()

add_library(chamois_engine SHARED IMPORTED)
set_target_properties(chamois_engine PROPERTIES IMPORTED_LOCATION "${CHAMOIS_ENGINE_SO}")

add_library(
  chamoisinstancejni
  SHARED
  JChamoisInstance.cpp
  OnLoad.cpp
  vendor/ChamoisJSIRuntime.cpp
  vendor/ChamoisRuntimeFactory.cpp
)

target_include_directories(
  chamoisinstancejni
  PRIVATE
  "${CMAKE_CURRENT_SOURCE_DIR}"
  "${CMAKE_CURRENT_SOURCE_DIR}/vendor/include"
  "${REACT_NATIVE_DIR}/ReactAndroid/src/main/jni/react/runtime/jni"
)

target_compile_options(
  chamoisinstancejni
  PRIVATE
  -fexceptions
  -frtti
  -fvisibility=hidden
)

target_compile_definitions(
  chamoisinstancejni
  PRIVATE
  FOLLY_NO_CONFIG=1
  FOLLY_HAVE_CLOCK_GETTIME=1
  FOLLY_USE_LIBCPP=1
  FOLLY_CFG_NO_COROUTINES=1
  FOLLY_MOBILE=1
  FOLLY_HAVE_RECVMMSG=1
  FOLLY_HAVE_PTHREAD=1
)

if(CMAKE_BUILD_TYPE MATCHES Debug)
  target_compile_definitions(chamoisinstancejni PRIVATE DEBUG=1 CHAMOIS_ENABLE_DEBUGGER=1)
else()
  target_compile_options(chamoisinstancejni PRIVATE -O3)
endif()

target_link_options(
  chamoisinstancejni
  PRIVATE
  "-Wl,-z,max-page-size=16384"
)

target_link_libraries(
  chamoisinstancejni
  PRIVATE
  chamois_engine
  ReactAndroid::jsi
  ReactAndroid::reactnative
  fbjni::fbjni
  log
)
