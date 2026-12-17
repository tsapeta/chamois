require_relative 'scripts/chamois_podspec'

# The Chamois `facebook::jsi::Runtime` (C++) and a React Native JS runtime factory for it.
Pod::Spec.new do |s|
  ChamoisPodspec.common(s, 'ChamoisReactNative', 'Chamois as the JavaScript engine of a React Native app.')
  s.source_files = 'Sources/CChamoisJSI/**/*.{cpp,h}', 'ReactNative/**/*.{cpp,h}'
  s.public_header_files = [
    'ReactNative/ChamoisRuntimeFactory.h',
    'Sources/CChamoisJSI/include/ChamoisJSIRuntime.h',
  ]
  s.dependency 'CChamoisABI'
  s.dependency 'ChamoisJSI'
  s.pod_target_xcconfig = {
    'DEFINES_MODULE' => 'YES',
    'USE_HEADERMAP' => 'YES',
    'CLANG_CXX_LANGUAGE_STANDARD' => 'c++20',
  }
  if respond_to?(:install_modules_dependencies, true)
    install_modules_dependencies(s)
  else
    s.dependency 'React-Core'
  end
end
