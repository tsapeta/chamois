require 'json'

package = JSON.parse(File.read(File.join(__dir__, 'package.json')))

# The engine is a prebuilt static library (`ios/ChamoisEngine.xcframework`) with a C interface. This pod compiles only the
# C++ code that needs the JSI and React Native headers of the app.
Pod::Spec.new do |s|
  s.name = 'ChamoisReactNative'
  s.version = package['version']
  s.summary = package['description']
  s.homepage = package['homepage']
  s.license = { :type => package['license'], :file => 'LICENSE' }
  s.author = package['author']
  s.source = { :git => 'https://github.com/tsapeta/chamois.git', :tag => "v#{s.version}" }
  s.platforms = { :ios => '16.4' }
  s.static_framework = true

  unless File.exist?(File.join(__dir__, 'ios', 'ChamoisEngine.xcframework'))
    raise 'ChamoisReactNative: ios/ChamoisEngine.xcframework is missing. In the Chamois repository, run scripts/prepare-react-native.sh first.'
  end

  s.source_files = 'ios/*.cpp', 'ios/include/*.h'
  s.public_header_files = 'ios/include/*.h'
  s.vendored_frameworks = 'ios/ChamoisEngine.xcframework'
  s.libraries = 'c++', 'compression', 'icucore'
  s.pod_target_xcconfig = {
    'CLANG_CXX_LANGUAGE_STANDARD' => 'c++20',
    'DEFINES_MODULE' => 'YES',
  }

  install_modules_dependencies(s)
end
