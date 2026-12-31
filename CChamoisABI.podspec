require_relative 'scripts/chamois_podspec'

Pod::Spec.new do |s|
  ChamoisPodspec.common(s, 'CChamoisABI', 'Chamois C ABI, interpreter, and JSON (C11).')
  s.source_files = 'Sources/CChamoisABI/**/*.{c,h,m}'
  s.public_header_files = 'Sources/CChamoisABI/include/*.h'
  s.libraries = 'icucore', 'compression' # RegExpICU.c and Domain.c, Brotli.c
  # JavaScript number semantics need IEEE-754 without contraction (see AGENTS.md).
  s.compiler_flags = '-O3 -ffp-contract=off -fno-fast-math'
  s.pod_target_xcconfig = { 'DEFINES_MODULE' => 'YES', 'GCC_C_LANGUAGE_STANDARD' => 'gnu11' }
end
