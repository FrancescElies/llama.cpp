# llama.cpp development toolkit (Linux)
const ROOT = path self .
const BACKENDS = {
    cpu: 'CPU inference'
    cpu-mkl: 'Intel CPU with oneMKL BLAS'
    vulkan: 'Cross-vendor GPU acceleration'
    sycl: 'Intel GPU via oneAPI'
    cuda: 'NVIDIA GPU acceleration'
    openvino: 'Intel CPU, GPU and NPU'
}

def backend-names [] {
    $BACKENDS | transpose value description
}

def check-backend [backend: string] {
    if $backend not-in ($BACKENDS | columns) {
        error make {msg: $"Unknown backend: ($backend)"}
    }
}

def build-dir [backend: string, debug: bool, variant: string = ""] {
    check-backend $backend
    if $variant != "" and not ($variant =~ '^[a-zA-Z0-9][a-zA-Z0-9_-]*$') {
        error make {msg: 'Invalid variant name'}
    }
    let base = if $variant == "" { $backend } else { $"($backend)-($variant)" }
    let name = if $debug { $"($base)-debug" } else { $base }
    $ROOT | path join build $name
}

def selection-file [] { $ROOT | path join build toolkit-selection.json }

def selection [] {
    let file = selection-file
    let defaults = {backend: vulkan, device: CPU, debug: false, variant: "", profile: balanced}
    if ($file | path exists) { return ($defaults | merge (open $file)) }
    for b in [vulkan sycl openvino cpu cpu-mkl cuda] {
        if (build-dir $b false | path join bin llama-cli | path exists) {
            return ($defaults | upsert backend $b | upsert profile balanced)
        }
    }
    $defaults
}

# Minimum supported runtime; the download is pinned to the upstream CI version.
const OV_RELEASE = '2026.5.0.23836.73088206582'

# Detect the actual installed OpenVINO CMake package version.
def ov-version [script: string] {
    if not ($script | path exists) { return null }

    # Bash is only needed to load Intel's environment.
    let r = (^bash -c '
        unset OpenVINO_DIR
        setup_vendor() { local script="$1"; shift; source "$script"; }
        setup_vendor "$1" >&2 || exit 1
        printf "%s" "$OpenVINO_DIR"
    ' toolkit $script | complete)

    if $r.exit_code != 0 { return null }

    let dir = $r.stdout | str trim
    if ($dir | is-empty) { return null }

    let file = $dir | path join "OpenVINOConfig-version.cmake"
    if not ($file | path exists) { return null }

    let versions = (
        open --raw $file
        | lines
        | parse --regex 'set\(PACKAGE_VERSION_(?<key>MAJOR|MINOR|PATCH)\s+"?(?<value>\d+)"?\s*\)'
        | reduce -f {} {|r, acc| $acc | upsert $r.key $r.value }
    )

    if not ([MAJOR MINOR PATCH] | all {|k| $k in ($versions | columns) }) {
        return null
    }

    $"($versions.MAJOR).($versions.MINOR).($versions.PATCH)"
}

def ov-compatible [version: any] {
    if $version == null { return false }
    let parts = $version | split row '.' | each {|x| $x | into int }
    if ($parts | length) < 2 { return false }
    ($parts.0 > 2026) or ($parts.0 == 2026 and $parts.1 >= 5)
}

def ov-discover [] {
    let explicit = $env.LLAMA_OPENVINO_ROOT? | default ''
    let preferred = if $explicit == '' { [] } else { [($explicit | path expand | path join setupvars.sh)] }
    let cmake_dir = $env.OpenVINO_DIR? | default ''
    let configured = if $cmake_dir == '' { [] } else { [($cmake_dir | path expand | path dirname | path dirname | path join setupvars.sh)] }
    let candidates = $preferred ++ $configured ++ [ '/opt/intel/openvino/setupvars.sh' ] ++ (try { glob '/opt/intel/openvino*/setupvars.sh' } catch { [] }) ++ (try { glob ($env.HOME | path join intel 'openvino*' setupvars.sh | into glob) } catch { [] }) ++ (try { glob ($env.HOME | path join .local share openvino '*' setupvars.sh | into glob) } catch { [] })
    for script in ($candidates | uniq) {
        if ($script | path exists) {
            let version = ov-version $script
            if (ov-compatible $version) { return {script: $script, version: $version} }
        }
    }
    null
}

def ov-install-dir [] { $env.HOME | path join .local share openvino '2026.5.0' }

# Only read key/value data; never execute /etc/os-release as shell code.
def os-release [] {
    open --raw /etc/os-release
    | lines
    | parse --regex '^(?<key>[A-Z_]+)=(?<value>.*)$'
    | reduce -f {} {|r, acc| $acc | upsert $r.key ($r.value | str trim --char '"' | str trim --char "'") }
}

def ov-download-url [] {
    let os = os-release
    let distro = $os.ID? | default "unknown"
    let major = $os.VERSION_ID? | default "unknown" | split row "." | first
    let arch = $nu.os-info.arch

    if $distro != "ubuntu" or $major not-in ["22" "24" "26"] or $arch != "x86_64" {
        error make {
            msg: $"Unsupported platform: ($distro) ($major) ($arch). Supply --archive or --url."
        }
    }

    $"https://storage.openvinotoolkit.org/repositories/openvino/packages/2026.5/linux/openvino_toolkit_ubuntu($major)_($OV_RELEASE)_($arch).tgz"
}

# Show the discovered compatible C++ runtime (does not install anything).
export def openvino-runtime [] { ov-discover }

# Support both the traditional oneAPI layout and the unified toolkit layout.
def oneapi-script [] {
    let explicit = $env.LLAMA_ONEAPI_SETUP? | default ''
    if $explicit != '' { return ($explicit | path expand) }
    let candidates = ['/opt/intel/oneapi/setvars.sh'] ++ (try { glob '/opt/intel/oneapi/*/oneapi-vars.sh' } catch { [] })
    $candidates | where {|f| $f | path exists } | get 0? | default '/opt/intel/oneapi/setvars.sh'
}

def vendor-script [backend: string] {
    match $backend {
        sycl => (oneapi-script)
        'cpu-mkl' => (oneapi-script)
        openvino => { let found = ov-discover; if $found == null { ov-install-dir | path join setupvars.sh } else { $found.script } }
        _ => null
    }
}

# OpenVINO runtime settings are independent of the compiled backend.
const OV_PROFILES = [default balanced low-memory long-context accuracy profiling]
def ov-profiles [] { $OV_PROFILES }

def ov-device [device: string] {
    let d = $device | str uppercase
    if not ($d =~ '^(CPU|NPU|GPU(\.[0-9]+)?|GPU\.[0-9]+(,GPU\.[0-9]+)+)$') {
        error make {msg: 'Expected CPU, NPU, GPU, GPU.N or comma-separated numbered GPUs'}
    }
    $d
}

def ov-settings [device: string, profile: string] {
    let d = ov-device $device
    if $profile not-in $OV_PROFILES { error make {msg: $"Unknown OpenVINO profile: ($profile)"} }
    let gpu = $d | str starts-with GPU
    let settings = match $profile {
        'low-memory' => {
            if $d == 'NPU' { {GGML_OPENVINO_NPU_HOST_GATHER: '1'} } else if $gpu {
                {GGML_OPENVINO_REQUANT_KQUANT: 'q4_asym64_all'}
            } else { {GGML_OPENVINO_REQUANT_KQUANT: 'q4_sym128'} }
        }
        'long-context' => {
            if $gpu { {GGML_OPENVINO_ROPE_SINCOS: 'device_f32'} } else { error make {msg: 'long-context profile requires GPU'} }
        }
        accuracy => {
            if $d == 'NPU' { error make {msg: 'accuracy profile requires CPU or GPU'} }
            {GGML_OPENVINO_EXACT_ZERO_POINT: '1'}
        }
        profiling => { {GGML_OPENVINO_PROFILING: '1'} }
        _ => { {} }
    }
    # Explicit environment overrides win over profile settings, except selected device.
    # Empty values are treated as unset; an empty path would be used literally.
    let overrides = $env | transpose key value | where {|r| ($r.key | str starts-with 'GGML_OPENVINO_') and ($r.value | is-not-empty)} | reduce -f {} {|r, acc| $acc | upsert $r.key $r.value }
    $settings | merge $overrides | upsert GGML_OPENVINO_DEVICE $d
}

def ov-cache [] {
    let configured = $env.GGML_OPENVINO_COMPILED_MODEL_CACHE_DIR? | default ''
    if $configured == '' { $env.HOME | path join .cache llama.cpp openvino } else { $configured }
}

# Add defaults only when the caller did not specify the relevant option.
def has-option [args: list<string>, names: list<string>] {
    $args | any {|arg| $names | any {|name| $arg == $name or ($arg | str starts-with $"($name)=") } }
}

def ov-launch-args [binary: string, args: list<string>, device: string, profile: string] {
    mut defaults = []
    if $device == 'NPU' and $profile != 'default' and $binary in [llama-cli llama-server llama-completion] {
        if not (has-option $args ['-c' '--ctx-size']) { $defaults = $defaults ++ ['-c' '512'] }
        if not (has-option $args ['-ub' '--ubatch-size']) { $defaults = $defaults ++ ['-ub' '256'] }
        if not (has-option $args ['-fa' '--flash-attn']) { $defaults = $defaults ++ ['-fa' 'on'] }
        if $binary == 'llama-server' and not (has-option $args ['-np' '--parallel']) { $defaults = $defaults ++ ['-np' '1'] }
    }
    if ($device | str contains ',') and not (has-option $args ['-sm' '--split-mode']) { $defaults = $defaults ++ ['-sm' 'layer'] }
    $defaults ++ $args
}

# Display proposed environment and profile settings without loading a model.
export def openvino-profile [device: string = 'NPU', profile: string@ov-profiles = 'balanced'] {
    ov-settings $device $profile
}

# Construct an external argv without interpolating user arguments into Bash.
def backend-command [backend: string, args: list<string>, dry: bool = false] {
    let script = vendor-script $backend
    let prefix = if $backend == 'sycl' {
        # Do NOT default SYCL_CACHE_PERSISTENT=1: upstream llama.cpp SYCL docs warn it crashes,
        # and here libsycl SIGSEGVs in PersistentDeviceCodeCache::getItemFromDisc ->
        # getSortedImages -> strcmp on the first cached kernel (oneAPI 2026.2, driver 1.18.40196).
        # Leave it unset (in-memory cache) unless the user opts in explicitly.
        let cache = if ($env.SYCL_CACHE_PERSISTENT? | is-empty) { [] } else { [$"SYCL_CACHE_PERSISTENT=($env.SYCL_CACHE_PERSISTENT)"] }
        ['env' $"ZES_ENABLE_SYSMAN=($env.ZES_ENABLE_SYSMAN? | default '1')" ...$cache]
    } else { ['env'] }
    if $script == null { return ($prefix ++ $args) }
    if not $dry and not ($script | path exists) {
        if $backend == 'openvino' { error make {msg: 'No compatible OpenVINO runtime found. Run toolkit build openvino or toolkit openvino-setup.'} }
        error make {msg: $"Missing vendor setup script: ($script)"}
    }
    if not $dry and $backend == 'openvino' and not (ov-compatible (ov-version $script)) {
        error make {msg: 'OpenVINO runtime could not be validated (requires 2026.5+). Run toolkit openvino-setup.'}
    }
    $prefix ++ ['bash' '-c' 'setup_vendor() { local script="$1"; shift; source "$script"; }; setup_vendor "$1" >&2 || exit $?; shift; exec "$@"' 'toolkit' $script] ++ $args
}

# Print and execute a command. Do not execute anything in dry-run mode.
def step [argv: list<string>, dry: bool = false] {
    print -e $"(ansi cyan)($argv | to json -r)(ansi reset)"
    if $dry { return }
    let exe = $argv.0
    ^$exe ...($argv | skip 1)
    if $env.LAST_EXIT_CODE != 0 {
        error make {msg: $"Command failed: ($exe), exit ($env.LAST_EXIT_CODE)"}
    }
}

def --wrapped backend-exec [backend: string, ...args: string] {
    let argv = backend-command $backend $args
    let exe = $argv.0
    ^$exe ...($argv | skip 1)
    if $env.LAST_EXIT_CODE != 0 {
        error make {msg: $"Command failed for ($backend): ($env.LAST_EXIT_CODE)"}
    }
}

# List available toolkit commands.
@example 'Show toolkit help' { toolkit }
export def --wrapped main [action?: string, ...args: string] {
    if $action == 'bridge' {
        # Script-mode API for external Nushell modules. Model arguments stay argv,
        # not interpolated into a shell command. JSON responses are machine-readable.
        match ($args | get 0?) {
            'status' => { selection-details | to json -r }
            'builds' => { builds | to json -r }
            'activate' => {
                let opts = $args.1 | from json
                activate $opts.backend --device $opts.device --debug=$opts.debug --variant $opts.variant --profile $opts.profile | to json -r
            }
            'launch' => { launch $args.1 ...($args | skip 2) }
            'devices' => { devices }
            'bench' => {
                # One JSON object of arguments; models keep their own paths.
                let o = $args.1 | from json
                let backends = $o.backends? | default [cpu cpu-mkl vulkan sycl cuda openvino]
                let devices = $o.devices? | default [CPU GPU NPU]
                bench --model $o.model --backends $backends --devices $devices --ubs ($o.ubs? | default '') --prompt ($o.prompt? | default 512) --gen ($o.gen? | default 128) --repeats ($o.repeats? | default 3) --fa ($o.fa? | default '') | to json -r
            }
            _ => { error make {msg: 'Unknown toolkit bridge action'} }
        }
    } else if $action == 'doctor' {
        # Routed so script callers (ai-tools llm diagnose) can reuse the real checks.
        doctor ($args | get 0?)
    } else if $action == 'deps' {
        # Routed so other checkouts can delegate host package provisioning here.
        let rest = $args | skip 1
        let backend = $args | get 0?
        if $backend == null {
            print 'Usage: toolkit deps <cpu|cpu-mkl|vulkan|sycl|cuda|openvino> [--dry-run --no-dnn --gpu-groups]'
        } else {
            deps $backend --dry-run=('--dry-run' in $rest) --no-dnn=('--no-dnn' in $rest) --gpu-groups=('--gpu-groups' in $rest)
        }
    } else {
        print 'llama.cpp Development Toolkit'
        print 'Usage: toolkit <command>'
        scope commands | where name =~ '^toolkit ' | sort-by name | select name description
    }
}

# AOT device images are lowered by ocloc; the AOT path stays off by default here.
def ocloc-available [] {
    (which ocloc | is-not-empty) or ('/usr/bin/ocloc' | path exists) or not ((glob '/opt/intel/oneapi/compiler/*/bin/ocloc' | where {|f| $f | path exists }) | is-empty)
}

def machine-file [] { $ROOT | path join build toolkit-machine.json }

# Saved per-machine tuning; null until `toolkit tune` runs.
def machine-profile [] {
    let file = machine-file
    if ($file | path exists) { open $file } else { null }
}

def cpu-name [] {
    open /proc/cpuinfo | lines | where {|l| $l | str starts-with 'model name' } | get 0? | default '' | split row ':' | get 1? | default '' | str trim
}

# Rendering GPU of the machine; the first card bound to an Intel display driver.
# /sys/class/drm entries are symlinks, so list the entries instead of globbing through them.
def gpu-pci [] {
    let root = '/sys/class/drm'
    if not ($root | path exists) { return 'unknown' }
    ls -a $root | get name | where {|n| ($n | path basename) =~ '^card[0-9]+$' } | each {|card|
        let file = $card | path join device uevent
        if not ($file | path exists) { return null }
        let kv = (open $file | lines | parse --regex '^(?<key>[A-Z_]+)=(?<value>.*)$' | reduce -f {} {|row, acc| $acc | upsert $row.key $row.value })
        if ($kv.DRIVER? | default '') in [xe i915] { $kv.PCI_ID? } else { null }
    } | compact | get 0? | default 'unknown'
}

# oneAPI ships versioned compiler folders; latest is a symlink whose version file is absent.
def oneapi-version [] {
    let root = '/opt/intel/oneapi/compiler'
    if not ($root | path exists) { return 'none' }
    ls -a $root | get name | where {|n| ($n | path basename) =~ '^[0-9]+[.][0-9]+$' } | sort | last | default 'none' | path basename
}

# Record the fastest measured build and launch options for this machine.
# Values come from dotfiles docs/llm-backend-perf.md; re-run `toolkit bench` and
# `toolkit tune` when the hardware or oneAPI changes.
@example 'Save the tuned options for this machine' { toolkit tune }
export def tune [--dry-run] {
    let profile = {
        host: (sys host | get hostname)
        cpu: (cpu-name)
        gpu: (gpu-pci)
        oneapi: (oneapi-version)
        saved_at: (date now | into string)
        source: 'dotfiles docs/llm-backend-perf.md'
        backends: {
            # F16 and oneDNN are the measured prompt-speed winners; AOT regressed here.
            sycl: {f16: true, dnn: true, xmx: true, lto: false, arch: null, ub: 2048, fa: 'auto'}
            vulkan: {ub: 2048, fa: 'auto'}
            cpu: {ub: 512, fa: 'auto'}
            'cpu-mkl': {ub: 512, fa: 'auto'}
            # its compiled kernels prefer a small ubatch
            openvino: {ub: 256, fa: 'auto'}
        }
    }
    if $dry_run { return $profile }
    mkdir ($ROOT | path join build)
    $profile | save -f (machine-file)
    print {saved: (machine-file), gpu: $profile.gpu, oneapi: $profile.oneapi}
    $profile
}

# Configure and compile an isolated backend build.
@example 'Build OpenVINO' { toolkit build openvino }
export def build [
    backend: string@backend-names = 'vulkan'
    --clean
    --debug
    --jobs(-j): int
    --cmake: list<string> = []
    --dry-run
    --variant: string = ''
    --f32
    --no-dnn
    --no-xmx
    --lto
    --arch: string
    --tuned
] {
    if $backend != 'sycl' and ($f32 or $no_dnn or $no_xmx or $lto or $arch != null) {
        error make {msg: 'SYCL options require the sycl backend'}
    }
    # --tuned applies the recorded machine profile; an explicit flag still wins.
    let machine = if $tuned { machine-profile } else { null }
    if $tuned and $machine == null { error make {msg: 'No machine profile. Run toolkit tune first.'} }
    let saved = if $machine == null { {} } else { $machine.backends? | default {} | get -o $backend | default {} }
    let use_f16 = (not $f32) and ($saved.f16? | default true)
    let use_dnn = (not $no_dnn) and ($saved.dnn? | default true)
    let use_xmx = (not $no_xmx) and ($saved.xmx? | default true)
    let use_lto = $lto or ($saved.lto? | default false)
    let arch = if $arch != null { $arch } else { $saved.arch? }
    let variant = if $variant != '' { $variant } else {
        let parts = ([(if not $use_f16 { 'f32' } else { '' }) (if not $use_dnn { 'no-dnn' } else { '' }) (if not $use_xmx { 'no-xmx' } else { '' }) (if $use_lto { 'lto' } else { '' }) ($arch | default '')] | where {|p| $p != ''})
        $parts | str join '-'
    }
    if $tuned and $backend == 'sycl' {
        print -e $"tuned: F16=(if $use_f16 { 'ON' } else { 'OFF' }) oneDNN=(if $use_dnn { 'ON' } else { 'OFF' }) XMX=(if $use_xmx { 'ON' } else { 'OFF' }) LTO=(if $use_lto { 'ON' } else { 'OFF' }) arch=($arch | default 'JIT')"
    }
    # Measured on the Arc B390 iGPU (Xe3, oneAPI 2026.2); see dotfiles docs/llm-backend-perf.md.
    # The fastest set is the default, so these flags only warn what a change costs.
    if $f32 { print -e 'warning: F16 off cost 2.5-3.2x prompt speed here (1138 vs 2869 t/s); decode unchanged' }
    if $no_dnn { print -e 'warning: oneDNN off cost 6-15% prompt speed here (2703 vs 2869 t/s); decode unchanged' }
    if $lto { print -e 'note: LTO is neutral here (2897 vs 2869 t/s, within noise)' }
    if $backend == 'sycl' and $arch != null and not (ocloc-available) {
        error make {msg: 'AOT needs ocloc (apt install intel-ocloc). AOT also measured 1.7-3.9x slower on the ESIMD MoE GEMM; leave --arch unset.'}
    }
    let dir = build-dir $backend $debug $variant
    let workers = $jobs | default ([8 (sys cpu | length)] | math min)
    if $workers < 1 { error make {msg: 'Jobs must be positive'} }
    if not ($ROOT | path join CMakeLists.txt | path exists) { error make {msg: 'Place toolkit.nu in the llama.cpp repository root'} }
    if $backend == 'openvino' {
        let runtime = ov-discover
        if $runtime == null { openvino-setup --dry-run=$dry_run } else { print $"OpenVINO ($runtime.version): ($runtime.script)" }
    }
    if $clean { step ['rm' '-rf' '--' $dir] $dry_run }
    let cache = $dir | path join CMakeCache.txt
    if not $clean and ($cache | path exists) {
        let text = open --raw $cache
        if ($text | str contains 'CMAKE_GENERATOR:INTERNAL=') and not ($text | str contains 'CMAKE_GENERATOR:INTERNAL=Ninja') {
            error make {msg: 'CMake generator mismatch; use --clean'}
        }
        if $backend in [sycl cpu-mkl] and not ($text | lines | any {|l| ($l | str starts-with 'CMAKE_CXX_COMPILER:') and ($l | str contains 'icpx') }) {
            error make {msg: 'Intel compiler cache mismatch; use --clean'}
        }
    }
    let kind = if $debug { 'Debug' } else { 'Release' }
    let flags = [sycl vulkan cuda openvino] | each {|b|
        let value = if $b == $backend { 'ON' } else { 'OFF' }
        $"-DGGML_($b | str uppercase)=($value)"
    }
    let compiler = if $backend in [sycl cpu-mkl] { ['-DCMAKE_C_COMPILER=icx' '-DCMAKE_CXX_COMPILER=icpx'] } else { [] }
    let sycl_flags = if $backend == 'sycl' {
        let arch_flag = if $arch == null { [] } else { [$"-DGGML_SYCL_DEVICE_ARCH=($arch)"] }
        [
            $"-DGGML_SYCL_F16=(if $use_f16 { 'ON' } else { 'OFF' })"
            $"-DGGML_SYCL_DNN=(if $use_dnn { 'ON' } else { 'OFF' })"
            $"-DGGML_SYCL_SUPPORT_XMX=(if $use_xmx { 'ON' } else { 'OFF' })"
        ] ++ $arch_flag
    } else { [] }
    let blas = if $backend == 'cpu-mkl' { ['-DGGML_BLAS=ON' '-DGGML_BLAS_VENDOR=Intel10_64lp'] } else { ['-DGGML_BLAS=OFF'] }
    let ccache = if (which ccache | is-not-empty) { ['-DGGML_CCACHE=ON'] } else { ['-DGGML_CCACHE=OFF'] }
    let lto_flag = if $use_lto { ['-DGGML_LTO=ON'] } else { ['-DGGML_LTO=OFF'] }
    let all_flags = $flags ++ $compiler ++ $sycl_flags ++ $blas ++ $ccache ++ $lto_flag ++ ['-DGGML_NATIVE=ON'] ++ $cmake
    step (backend-command $backend (['cmake' '-S' $ROOT '-B' $dir '-G' 'Ninja' $"-DCMAKE_BUILD_TYPE=($kind)"] ++ $all_flags) $dry_run) $dry_run
    step (backend-command $backend ['cmake' '--build' $dir '--parallel' ($workers | into string)] $dry_run) $dry_run
    if $dry_run { return }
    let commit = (^git -C $ROOT rev-parse HEAD | str trim)
    {backend: $backend, variant: $variant, configuration: $kind, commit: $commit, built_at: (date now | into string), flags: $all_flags} | save -f ($dir | path join toolkit-build.json)
    print $"Binaries: ($dir | path join bin)"
}

# Build selected backends sequentially, stopping on failure.
export def build-all [targets: list<string> = [cpu cpu-mkl vulkan sycl cuda openvino], --clean, --debug, --jobs(-j): int, --dry-run, --lto] {
    for backend in $targets { check-backend $backend }
    for backend in $targets {
        build $backend --clean=$clean --debug=$debug --dry-run=$dry_run --jobs ($jobs | default ([8 (sys cpu | length)] | math min)) --lto=$lto
    }
}

# List release/debug builds and the active selection.
export def builds [] {
    let active = selection
    let root = $ROOT | path join build
    if not ($root | path exists) { return [] }
    ls $root | where type == dir | each {|row|
        let dir = $row.name
        let meta = $dir | path join toolkit-build.json
        if ($meta | path exists) {
            let m = open $meta
            $m | merge {built: ($dir | path join bin llama-cli | path exists), active: ($dir == (build-dir $active.backend $active.debug $active.variant)), path: $dir}
        } else if ($dir | path join bin llama-cli | path exists) {
            {backend: ($dir | path basename), variant: '', configuration: 'unknown', built: true, active: ($dir == (build-dir $active.backend $active.debug $active.variant)), path: $dir}
        } else { null }
    } | compact
}

# Persist the selected build and OpenVINO device in this repository.
export def activate [backend: string@backend-names, --device: string = 'CPU', --debug, --variant: string = '', --profile: string@ov-profiles = 'balanced'] {
    let dir = build-dir $backend $debug $variant
    if not ($dir | path join bin llama-cli | path exists) { error make {msg: $"Missing build: ($dir)"} }
    let device = $device | str uppercase
    if $backend == 'openvino' { ov-settings $device $profile | ignore }
    mkdir ($ROOT | path join build)
    {backend: $backend, device: $device, debug: $debug, variant: $variant, profile: $profile} | save -f (selection-file)
    selection
}

# Report the selected path and whether the choice is explicit or automatic.
def selection-details [] {
    let s = selection
    let bin = build-dir $s.backend $s.debug $s.variant | path join bin
    $s | merge {
        path: $bin
        installed: ($bin | path join llama-cli | path exists)
        persisted: (selection-file | path exists)
        tuned: ((machine-file | path exists) | into bool)
    }
}

# Show active backend configuration.
export def status [] { selection-details }

# Execute a llama.cpp binary from the selected build.
export def --wrapped launch [binary: string, ...args: string] {
    if not ($binary =~ '^llama-[a-zA-Z0-9_-]+$') { error make {msg: 'Expected a llama-* binary name'} }
    let active = selection
    let exe = build-dir $active.backend $active.debug $active.variant | path join bin $binary
    if not ($exe | path exists) { error make {msg: $"Missing binary: ($exe)"} }
    if $active.backend == 'openvino' {
        let cache = ov-cache
        mkdir $cache
        let settings = ov-settings $active.device $active.profile | upsert GGML_OPENVINO_COMPILED_MODEL_CACHE_DIR $cache
        let actual = ov-launch-args $binary $args $active.device $active.profile
        with-env $settings { backend-exec $active.backend $exe ...$actual }
    } else {
        backend-exec $active.backend $exe ...$args
    }
}

# List devices visible to the selected backend.
export def devices [] {
    let active = selection
    let exe = build-dir $active.backend $active.debug $active.variant | path join bin llama-cli
    if $active.backend == 'openvino' {
        with-env {GGML_OPENVINO_DEVICE: $active.device} { backend-exec openvino $exe --list-devices }
    } else { backend-exec $active.backend $exe --list-devices }
}

# Remove only the specified backend/configuration build.
export def clean [backend: string@backend-names, --debug, --variant: string = '', --dry-run] {
    let dir = build-dir $backend $debug $variant
    step ['rm' '-rf' '--' $dir] $dry_run
}

# Update the shared repository without creating a merge commit.
export def update [--dry-run] {
    step ['git' '-C' $ROOT 'pull' '--ff-only'] $dry_run
}

# Report tools, hardware nodes, permissions and vendor runtime visibility.
export def doctor [backend?: string@backend-names] {
    let tuned = machine-profile
    print {machine_tuning: (if $tuned == null { 'none (run toolkit tune)' } else { $"($tuned.saved_at) gpu=($tuned.gpu) oneapi=($tuned.oneapi)" })}
    let tools = [git cmake ninja ccache bash gcc g++ nvcc vulkaninfo clinfo ldd] | each {|name| {name: $name, found: (which $name | is-not-empty)} }
    print $tools
    let groups = (^id -nG | str trim | split row ' ')
    print {render_group: ('render' in $groups), video_group: ('video' in $groups), gpu_nodes: (glob '/dev/dri/renderD*'), npu_nodes: (glob '/dev/accel/*')}
    let targets = if $backend == null { $BACKENDS | columns } else { [$backend] }
    for b in $targets {
        print $"--- ($b) ---"
        let script = vendor-script $b
        if $script != null and not ($script | path exists) {
            print $"Missing: ($script)"
            if $b == 'openvino' { print 'Run toolkit openvino-setup or toolkit build openvino.' }
            continue
        }
        match $b {
            sycl => { try { backend-exec sycl icpx --version }; try { backend-exec sycl sycl-ls } }
            'cpu-mkl' => { try { backend-exec cpu-mkl icpx --version } }
            vulkan => { try { ^vulkaninfo --summary } }
            cuda => { try { ^nvidia-smi } }
            openvino => {
                let version = ov-version $script
                print {
                    setup: $script
                    version: ($version | default "unknown")
                    detected: ($version != null)
                    compatible: (ov-compatible $version)
                }
            }
            _ => {}
        }
        let exe = build-dir $b false | path join bin llama-cli
        if ($exe | path exists) {
            try { backend-exec $b ldd $exe }
            try { backend-exec $b $exe --list-devices }
        }
    }
}

# Install Ubuntu development dependencies. GPU/NPU drivers and CUDA SDK are separate.
export def deps [backend: string@backend-names, --dry-run, --no-dnn, --gpu-groups] {
    check-backend $backend
    let common = [build-essential cmake ninja-build git curl gpg pkg-config libssl-dev ccache]
    let extra = match $backend {
        sycl => [clinfo intel-opencl-icd libze1 libze-intel-gpu1 libze-dev]
        vulkan => [libvulkan-dev vulkan-tools glslc spirv-headers mesa-vulkan-drivers]
        openvino => [libtbb12 python3-pip wget tar ocl-icd-opencl-dev opencl-headers opencl-clhpp-headers intel-opencl-icd]
        _ => []
    }
    step ['sudo' 'apt-get' 'update'] $dry_run
    step (['sudo' 'apt-get' 'install' '-y'] ++ $common ++ $extra) $dry_run
    if $backend in [sycl cpu-mkl] {
        let key_url = 'https://apt.repos.intel.com/intel-gpg-keys/GPG-PUB-KEY-INTEL-SW-PRODUCTS.PUB'
        let keyring = '/usr/share/keyrings/oneapi-archive-keyring.gpg'
        let apt_list = '/etc/apt/sources.list.d/oneAPI.list'
        if $dry_run {
            print $"Would download ($key_url), dearmor to ($keyring), and configure ($apt_list)"
        } else {
            let tmp = mktemp -d
            try {
                let key = $tmp | path join intel.pub
                let gpg = $tmp | path join intel.gpg
                let repo = $tmp | path join oneAPI.list
                step ['curl' '-fsSL' '-o' $key $key_url]
                step ['gpg' '--batch' '--dearmor' '--output' $gpg $key]
                $"deb [signed-by=($keyring)] https://apt.repos.intel.com/oneapi all main\n" | save $repo
                step ['sudo' 'install' '-m' '0644' $gpg $keyring]
                step ['sudo' 'install' '-m' '0644' $repo $apt_list]
            } catch {|e| rm -rf $tmp; error make {msg: $e.msg} }
            rm -rf $tmp
        }
        step ['sudo' 'apt-get' 'update'] $dry_run
        let packages = [intel-oneapi-compiler-dpcpp-cpp intel-oneapi-mkl-devel]
        let selected_packages = if $backend == 'cpu-mkl' { $packages } else if $no_dnn { $packages | append intel-oneapi-dpl-devel } else { $packages ++ [intel-oneapi-dpl-devel intel-oneapi-dnnl-devel] }
        step (['sudo' 'apt-get' 'install' '-y'] ++ $selected_packages) $dry_run
    }
    if $gpu_groups { step ['sudo' 'usermod' '-aG' 'render,video' (^id -un | str trim)] $dry_run }
    if $backend == 'openvino' { print 'OpenVINO runtime is discovered or installed automatically by toolkit build openvino.' }
    if $backend == 'cuda' { print 'Install the NVIDIA CUDA toolkit and driver separately.' }
    if $gpu_groups { print 'Log out and back in to apply group changes.' }
}

# Discover or install a compatible runtime without replacing an existing SDK.
export def openvino-setup [--dry-run, --archive: path, --url: string] {
    if $archive != null and $url != null { error make {msg: 'Choose --archive or --url, not both'} }
    let found = ov-discover
    if $found != null {
        print $"OpenVINO ($found.version): ($found.script)"
        return
    }
    let dest = ov-install-dir
    let download = if $archive != null { null } else if $url != null { $url } else { ov-download-url }
    if $dry_run {
        print $"Would install OpenVINO into ($dest) from ($archive | default $download)"
        deps openvino --dry-run
        return
    }
    if ($dest | path exists) { error make {msg: $"Incompatible or incomplete runtime at ($dest); move it aside before retrying."} }
    deps openvino
    mkdir ($dest | path dirname)
    let tmp = (^mktemp -d -p ($dest | path dirname) | str trim)
    try {
        let file = if $archive != null { $archive | path expand } else { $tmp | path join openvino.tgz }
        if $download != null { step ['curl' '--fail' '--location' '--retry' '3' '--output' $file $download] }
        if not ($file | path exists) { error make {msg: 'Archive not found'} }
        let staged = $tmp | path join runtime
        mkdir $staged
        step ['tar' '-xzf' $file '-C' $staged '--strip-components=1']
        let script = $staged | path join setupvars.sh
        if not ($script | path exists) or not (ov-compatible (ov-version $script)) {
            error make {msg: 'Archive does not provide a detectable OpenVINO C++ runtime 2026.5+'}
        }
        step ['mv' '-T' '--' $staged $dest]
    } catch {|e|
        rm -rf $tmp
        error make {msg: $e.msg}
    }
    rm -rf $tmp
    print $"Runtime installed: ($dest). GPU/NPU drivers remain separate."
}


# Install the official NPU driver packages for this Ubuntu release. No automatic
# package purges or third-party PPA changes; dependency resolution is left to apt.
export def install-npu-driver [--dry-run] {
    let os = os-release
    if ($os.ID? | default '') != 'ubuntu' { error make {msg: 'NPU driver installer supports Ubuntu only'} }
    let tag = $"ubuntu($os.VERSION_ID | str replace --all '.' '')"
    let release = http get https://api.github.com/repos/intel/linux-npu-driver/releases/latest
    let asset = $release.assets | where {|r| ($r.name | str contains $tag) and ($r.name | str ends-with '.tar.gz') } | get 0?
    if $asset == null { error make {msg: $"No ($tag) driver archive in ($release.tag_name)"} }
    print $"NPU driver: ($release.tag_name), ($asset.name)"
    if $dry_run { print $asset.browser_download_url; return }
    let tmp = mktemp -d
    try {
        let archive = $tmp | path join npu.tar.gz
        step ['curl' '-fL' '-o' $archive $asset.browser_download_url]
        step ['tar' '-xzf' $archive '-C' $tmp]
        let packages = glob ($tmp | path join '**' '*.deb' | into glob) | where {|f| not ($f | str contains 'dbgsym') }
        if ($packages | is-empty) { error make {msg: 'No driver packages found in archive'} }
        step ['sudo' 'apt-get' 'install' '-y' 'libtbb12' 'libze1' ...$packages]
    } catch {|e| rm -rf $tmp; error make {msg: $e.msg} }
    rm -rf $tmp
    print 'Reboot, then run toolkit doctor openvino. Add render group separately if required.'
}

def "nu-complete models" [] { glob ($env.HOME | path join models '**' '*.gguf' | into glob) }

# Compare identical prompt/decode tests across builds; failed tests remain in the output.
export def bench [
    --model: path@"nu-complete models"
    --backends: list<string> = [cpu cpu-mkl vulkan sycl cuda openvino]
    --devices: list<string> = [CPU GPU NPU]
    --prompt: int = 512
    --gen: int = 128
    --repeats: int = 3
    --ngl: int = 99
    --variant: string = ''
    --out: path
    --profile: string@ov-profiles = 'balanced'
    --cache: string = 'warm'
    --ubs: string = ''
    --fa: string = ''
] {
    if $model == null { error make {msg: 'Pass --model <file.gguf>'} }
    let model = $model | path expand
    if not ($model | path exists) { error make {msg: $"Model not found: ($model)"} }
    if $prompt < 1 or $gen < 1 or $repeats < 1 { error make {msg: 'Benchmark counts must be positive'} }
    if $cache not-in [cold warm off] { error make {msg: 'Cache must be cold, warm or off'} }
    # llama-bench takes comma-separated lists; a larger ubatch is the biggest prompt-speed lever.
    # Empty means: take the saved machine value for each backend (toolkit tune).
    if $ubs != '' and not ($ubs =~ '^\d+(,\d+)*$') { error make {msg: 'Ubatch sizes must be a comma-separated list of positive numbers'} }
    if $fa != '' and $fa not-in [on off auto] { error make {msg: 'Flash attention must be on, off or auto'} }
    let machine = machine-profile
    mut results = []
    for b in $backends {
        check-backend $b
        let exe = build-dir $b false $variant | path join bin llama-bench
        let targets = if $b == 'openvino' { $devices } else { ['default'] }
        for d in $targets {
            let layers = if $b in [cpu cpu-mkl] { 0 } else { $ngl }
            let tuned = if $machine == null { {} } else { $machine.backends? | default {} | get -o $b | default {} }
            let bubs = if $ubs != '' { $ubs } else { $tuned.ub? | default 2048 | into string }
            let bfa = if $fa != '' { $fa } else { $tuned.fa? | default 'auto' }
            let base = {backend: $b, device: $d, variant: $variant, profile: (if $b == "openvino" { $profile } else { "default" }), cache: (if $b == "openvino" { $cache } else { "n/a" })}
            print -e $"Benchmarking ($b)/($d)"
            let row = try {
                if not ($exe | path exists) { error make {msg: $"Missing: ($exe)"} }
                let args = [$exe '-m' $model '-p' ($prompt | into string) '-n' ($gen | into string) '-r' ($repeats | into string) '-ngl' ($layers | into string) '-ub' $bubs '-fa' $bfa '-o' 'json']
                let args = if $b == 'openvino' and ($d | str contains ',') { $args ++ ['-sm' 'layer'] } else { $args }
                let argv = backend-command $b $args
                let cmd = $argv.0
                let t0 = date now
                let r = if $b == 'openvino' {
                    # Cold tests get a fresh isolated cache; never delete the user's cache.
                    # Off means no override at all; an empty env var would be read as a literal path.
                    let folder = if $cache == 'cold' { mktemp -d } else if $cache == 'warm' { ov-cache } else { '' }
                    let settings = if $folder == '' { ov-settings $d $profile } else {
                        ov-settings $d $profile | upsert GGML_OPENVINO_COMPILED_MODEL_CACHE_DIR $folder
                    }
                    if $folder != '' { mkdir $folder }
                    let result = with-env $settings { ^$cmd ...($argv | skip 1) | complete }
                    if $cache == 'cold' { rm -rf $folder }
                    $result
                } else { ^$cmd ...($argv | skip 1) | complete }
                let elapsed = (date now) - $t0
                if $r.exit_code != 0 { error make {msg: ($r.stderr | str trim)} }
                let data = $r.stdout | from json
                let rows = $data | group-by n_ubatch | transpose ub tests | each {|g|
                    let pp = $g.tests | where n_prompt > 0 and n_gen == 0 | get avg_ts | first
                    let tg = $g.tests | where n_gen > 0 and n_prompt == 0 | get avg_ts | first
                    $base | merge {ub: ($g.ub | into int), fa: $bfa, prompt_tps: $pp, generation_tps: $tg, elapsed: ($elapsed | into string), status: 'ok', error: null}
                }
                if ($rows | is-empty) { error make {msg: 'llama-bench returned no rows'} }
                $rows
            } catch {|e| [$base | merge {ub: null, fa: $bfa, prompt_tps: null, generation_tps: null, elapsed: null, status: 'failed', error: $e.msg}] }
            $results = $results ++ $row
        }
    }
    let ranked = $results | sort-by generation_tps --reverse
    if $out != null { $ranked | save -f $out }
    $ranked
}
