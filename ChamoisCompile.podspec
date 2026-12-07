require_relative 'scripts/chamois_podspec'

Pod::Spec.new do |s|
  ChamoisPodspec.swift(s, 'ChamoisCompile', 'Chamois JavaScript parser and bytecode compiler.', ['ChamoisCore'])
end
