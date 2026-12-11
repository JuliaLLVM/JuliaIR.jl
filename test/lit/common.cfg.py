# Settings shared by the lit configurations of JuliaIR's own tests and of the upstream
# fixtures (test/upstream): tools on PATH, the environment the Julia driver needs, and
# the substitutions used in RUN lines. Executed by those configurations.
import os
import platform

params = lit_config.params

for key in ('%{shlibext}', '%shlibext'):
    config.substitutions.append((key, params['shlibext']))

path = [params['bindir'], params['toolsdir']]
libpath_env = params['libpath_env']
if libpath_env == 'PATH':
    # Windows: libraries are found through PATH
    path.append(params['libpath'])
else:
    config.environment[libpath_env] = os.pathsep.join(
        p for p in [params['libpath'], os.environ.get(libpath_env, '')] if p)
path.append(os.environ.get('PATH', ''))
config.environment['PATH'] = os.pathsep.join(p for p in path if p)

# Windows cannot run the `opt` wrapper script that is on PATH elsewhere, so RUN lines
# get the command that runs jlopt instead (`substitute_jlopt=1` does that elsewhere too,
# to test it). Not for the C++ reference check of the upstream harness (`reference=1`),
# whose RUN lines run LLVM's `opt`.
if (platform.system() == 'Windows' or params.get('substitute_jlopt') == '1') and \
        params.get('reference') != '1':
    for tool in ('opt', 'jlopt'):
        config.substitutions.append((r'(?<![\w.%/-])' + tool + r'(?=\s)', params['jlopt_cmd']))

# what the Julia driver needs to find its packages and write its caches
for var, value in os.environ.items():
    if var.startswith('JULIA_') or var in ('HOME', 'USER', 'TMPDIR', 'TEMP', 'TMP',
                                           'USERPROFILE', 'APPDATA', 'LOCALAPPDATA',
                                           'SYSTEMROOT', 'SYSTEMDRIVE'):
        config.environment[var] = value
# JuliaIR's ledger is opted into per RUN line (`env JULIAIR_LEDGER=%t.ledger opt ...`)
config.environment.pop('JULIAIR_LEDGER', None)

if platform.machine() in ('x86_64', 'AMD64'):
    config.available_features.add('x86_64')
elif platform.machine() in ('aarch64', 'arm64'):
    config.available_features.add('aarch64')
elif platform.machine() == 'riscv64':
    config.available_features.add('riscv64')
config.environment['JULIA_OBJCACHE'] = '0'

# LLVM's names for the targets of the library, for `REQUIRES: x86-registered-target`
for target in params['targets'].split(','):
    if target:
        config.available_features.add(target + '-registered-target')

# the version of LLVM, for `REQUIRES: llvm-ge-20` (at least LLVM 20)
for major in range(15, int(params['llvm_major']) + 1):
    config.available_features.add('llvm-ge-%d' % major)

# Julia's own LLVM, with Julia's C++ passes, for `REQUIRES: julia-llvm`; not a standalone
# library that LLVM.jl was told to use instead
if params['julia_llvm'] == '1':
    config.available_features.add('julia-llvm')

# an LLVM built with assertions (Julia's, in an assert build of Julia), for
# `UNSUPPORTED: asserts`, like in LLVM's own tests
if params.get('llvm_asserts') == '1':
    config.available_features.add('asserts')

# the Julia version, by the minor version of its dialect (a nightly newer than the known
# versions has the newest one's), for `REQUIRES: julia-1.13` or `%if julia-1.12 %{ ... %}`;
# `julia-ge-1.12` for 1.12 or later
def minor_tuple(minor):
    return tuple(int(part) for part in minor.split('.'))

julia_minor = params['julia_minor']
config.available_features.add('julia-' + julia_minor)
for minor in params['julia_minors'].split(','):
    if minor_tuple(minor) <= minor_tuple(julia_minor):
        config.available_features.add('julia-ge-' + minor)

# what the running Julia's dialect does, for behaviours that changed in a patch release
# or prerelease rather than with a minor version: `dialect.<field>` for each field of
# `JuliaIR.Dialect` that is true, `dialect.<field>=<value>` for each field that is a
# symbol (`%if dialect.gc_alloc_sets_tag %{ ... %}`, `%if dialect.gc_final_barrier=levels`)
for feature in params.get('dialect_features', '').split(','):
    if feature:
        config.available_features.add(feature)
