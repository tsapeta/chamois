require_relative 'scripts/chamois_podspec'

Pod::Spec.new do |s|
  ChamoisPodspec.swift(s, 'ChamoisInspector', 'Chrome DevTools Protocol debugger session for Chamois.',
                       ['CChamoisABI', 'ChamoisCore', 'ChamoisVM', 'ChamoisCompile'])
end
