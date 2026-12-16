require_relative 'scripts/chamois_podspec'

Pod::Spec.new do |s|
  ChamoisPodspec.swift(s, 'ChamoisJSI', 'Swift side of the Chamois JSI runtime (a C ABI).',
                       ['CChamoisABI', 'ChamoisCore', 'ChamoisVM', 'ChamoisCompile', 'ChamoisInspector'])
end
