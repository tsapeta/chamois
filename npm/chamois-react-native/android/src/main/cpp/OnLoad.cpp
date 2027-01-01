#include <fbjni/fbjni.h>
#include <ChamoisAndroid.h>

#include "JChamoisInstance.h"

JNIEXPORT jint JNICALL JNI_OnLoad(JavaVM *vm, void * /* unused */) {
  chamois_android_set_java_vm(vm);
  return facebook::jni::initialize(
      vm, [] { facebook::react::JChamoisInstance::registerNatives(); });
}
