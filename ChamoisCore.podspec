require_relative 'scripts/chamois_podspec'

Pod::Spec.new do |s|
  ChamoisPodspec.swift(s, 'ChamoisCore', 'Chamois values, heap, and bytecode.', ['CChamoisABI'])
end
