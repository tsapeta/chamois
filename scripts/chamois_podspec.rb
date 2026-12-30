# Settings that the Chamois podspecs share. The podspecs build Chamois from source in a
# CocoaPods app (for example a React Native app); `Package.swift` stays the main build.
# Each Swift module is its own pod, because the sources import each other by module name.
module ChamoisPodspec
  VERSION = '0.6.0'

  def self.common(s, name, summary)
    s.name = name
    s.version = VERSION
    s.summary = summary
    s.homepage = 'https://github.com/tsapeta/chamois'
    s.license = { :type => 'MIT', :file => 'LICENSE' }
    s.author = 'Chamois'
    s.source = { :git => 'https://github.com/tsapeta/chamois.git' }
    s.platforms = { :ios => '16.4', :osx => '14.0' }
    s.static_framework = true
  end

  # Swift 6 modules of the runtime. Hot C/core/JSI pods optimize for speed (-O/-O3), while large
  # Swift pods (ChamoisVM, ChamoisCompile, ChamoisInspector) pass optimize_for_size: true (-Osize)
  # to keep Release iOS binaries smaller without slowing down the C interpreter/GC hot paths.
  # Release builds skip the dynamic exclusivity checks, as in `Package.swift`.
  def self.swift(s, name, summary, dependencies, optimize_for_size: false)
    common(s, name, summary)
    s.swift_version = '6.0'
    s.source_files = "Sources/#{name}/**/*.swift"
    dependencies.each { |d| s.dependency d }
    xcconfig = {
      'DEFINES_MODULE' => 'YES',
      'OTHER_SWIFT_FLAGS[config=Release]' => '$(inherited) -enforce-exclusivity=unchecked',
    }
    xcconfig['SWIFT_OPTIMIZATION_LEVEL[config=Release]'] = '-Osize' if optimize_for_size
    s.pod_target_xcconfig = xcconfig
  end
end
