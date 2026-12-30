require_relative 'scripts/chamois_podspec'

Pod::Spec.new do |s|
  ChamoisPodspec.swift(s, 'ChamoisVM', 'Chamois virtual machine and built-ins.', ['CChamoisABI', 'ChamoisCore'],
                       optimize_for_size: true)
end
