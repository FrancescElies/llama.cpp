# llama.cpp development toolkit (Linux)
const ROOT = path self .
const BACKENDS = {
    cpu: 'CPU inference'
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

def build-dir [backend: string, debug: bool] {
    check-backend $backend
    let name = if $debug { $"($backend)-debug" } else { $backend }
    $ROOT | path join build $name
}

def selection-file [] { $ROOT | path join build toolkit-selection.json }

def selection [] {
    let file = selection-file
    let defaults = {backend: vulkan, device: CPU, debug: false}
    if ($file | path exists) { $defaults | merge (open $file) } else { $defaults }
}

def vendor-script [backend: string] {
    match $backend {
        sycl => ($env.LLAMA_ONEAPI_SETUP? | default '/opt/intel/oneapi/setvars.sh')
        openvino => ($env.LLAMA_OPENVINO_ROOT? | default '/opt/intel/openvino' | path expand | path join setupvars.sh)
        _ => null
    }
}

def --wrapped backend-exec [backend: string, ...args: string] {
    let script = vendor-script $backend
    if $script != null {
        if not ($script | path exists) {
            error make {msg: $"Missing vendor setup script: ($script)"}
        }
        ^bash -c 'source "$1" >&2 || exit $?; shift; exec "$@"' toolkit $script ...$args
    } else {
        ^env ...$args
    }
    if $env.LAST_EXIT_CODE != 0 {
        error make {msg: $"Command failed for ($backend): ($args | str join ' ')"}
    }
}

# List available toolkit commands.
@example 'Show toolkit help' { toolkit }
export def main [] {
    print 'llama.cpp Development Toolkit'
    print 'Usage: toolkit <command>'
    scope commands | where name =~ '^toolkit ' | sort-by name | select name description
}

# Configure and compile an isolated backend build.
@example 'Build OpenVINO' { toolkit build openvino }
export def build [
    backend: string@backend-names = 'vulkan'
    --clean
    --debug
    --jobs(-j): int
    --cmake: list<string> = []
] {
    let dir = build-dir $backend $debug
    let workers = $jobs | default (sys cpu | length)
    if $workers < 1 { error make {msg: 'Jobs must be positive'} }
    if not ($ROOT | path join CMakeLists.txt | path exists) { error make {msg: 'Place toolkit.nu in the llama.cpp repository root'} }
    if $clean and ($dir | path exists) { rm -rf $dir }
    let kind = if $debug { 'Debug' } else { 'Release' }
    let flags = [sycl vulkan cuda openvino] | each {|b|
        let value = if $b == $backend { 'ON' } else { 'OFF' }
        $"-DGGML_($b | str upcase)=($value)"
    }
    let compiler = if $backend == 'sycl' { ['-DCMAKE_C_COMPILER=icx' '-DCMAKE_CXX_COMPILER=icpx'] } else { [] }
    backend-exec $backend cmake -S $ROOT -B $dir -G Ninja $"-DCMAKE_BUILD_TYPE=($kind)" ...$flags ...$compiler ...$cmake
    backend-exec $backend cmake --build $dir --parallel ($workers | into string)
    let commit = (^git -C $ROOT rev-parse HEAD | str trim)
    {backend: $backend, configuration: $kind, commit: $commit, built_at: (date now | into string), flags: ($flags ++ $compiler ++ $cmake)} | save -f ($dir | path join toolkit-build.json)
    print $"Binaries: ($dir | path join bin)"
}

# Build selected backends sequentially, stopping on failure.
export def build-all [targets: list<string> = [cpu vulkan sycl cuda openvino], --clean, --debug, --jobs(-j): int] {
    for backend in $targets { check-backend $backend }
    for backend in $targets {
        build $backend --clean=$clean --debug=$debug --jobs ($jobs | default (sys cpu | length))
    }
}

# List release/debug builds and the active selection.
export def builds [] {
    let active = selection
    $BACKENDS | columns | each {|backend|
        [false true] | each {|debug|
            let dir = build-dir $backend $debug
            let meta = $dir | path join toolkit-build.json
            let commit = if ($meta | path exists) { open $meta | get commit } else { null }
            {backend: $backend, debug: $debug, built: ($dir | path join bin llama-cli | path exists), active: ($active.backend == $backend and $active.debug == $debug), commit: $commit, path: $dir}
        }
    } | flatten
}

# Persist the selected build and OpenVINO device in this repository.
export def select-backend [backend: string@backend-names, --device: string = 'CPU', --debug] {
    let dir = build-dir $backend $debug
    if not ($dir | path join bin llama-cli | path exists) { error make {msg: $"Build ($backend) first"} }
    mkdir ($ROOT | path join build)
    {backend: $backend, device: ($device | str upcase), debug: $debug} | save -f (selection-file)
    selection
}

# Show active backend configuration.
export def status [] { selection }

# Execute a llama.cpp binary from the selected build.
export def --wrapped run-with [binary: string, ...args: string] {
    if not ($binary =~ '^llama-[a-zA-Z0-9_-]+$') { error make {msg: 'Expected a llama-* binary name'} }
    let active = selection
    let exe = build-dir $active.backend $active.debug | path join bin $binary
    if not ($exe | path exists) { error make {msg: $"Missing binary: ($exe)"} }
    if $active.backend == 'openvino' {
        let cache = $env.GGML_OPENVINO_COMPILED_MODEL_CACHE_DIR? | default ($env.HOME | path join .cache llama.cpp openvino)
        mkdir $cache
        with-env {GGML_OPENVINO_DEVICE: $active.device, GGML_OPENVINO_COMPILED_MODEL_CACHE_DIR: $cache} {
            backend-exec $active.backend $exe ...$args
        }
    } else {
        backend-exec $active.backend $exe ...$args
    }
}

# List devices visible to the selected backend.
export def devices [] { exec llama-cli --list-devices }

# Remove only the specified backend/configuration build.
export def clean [backend: string@backend-names, --debug] {
    let dir = build-dir $backend $debug
    if ($dir | path exists) { rm -rf $dir }
}

# Update the shared repository without creating a merge commit.
export def update [] {
    ^git -C $ROOT pull --ff-only
    if $env.LAST_EXIT_CODE != 0 { error make {msg: 'Git update failed'} }
}

# Report tools and vendor environment script availability.
export def doctor [] {
    let tools = [git cmake ninja bash gcc g++ nvcc vulkaninfo] | each {|name| {name: $name, found: (which $name | is-not-empty)} }
    let vendors = [sycl openvino] | each {|backend|
        let script = vendor-script $backend
        {backend: $backend, script: $script, found: ($script | path exists)}
    }
    {tools: $tools, vendor_setup: $vendors, selection: (selection)}
}

# Install Ubuntu build prerequisites for OpenVINO (runtime installed separately).
export def openvino-setup [] {
    ^sudo apt-get update
    if $env.LAST_EXIT_CODE != 0 { error make {msg: 'apt update failed'} }
    ^sudo apt-get install -y build-essential libssl-dev libtbb12 cmake ninja-build python3-pip curl wget tar git ocl-icd-opencl-dev opencl-headers opencl-clhpp-headers intel-opencl-icd
    if $env.LAST_EXIT_CODE != 0 { error make {msg: 'apt install failed'} }
    print 'Install OpenVINO Runtime 2026.5+ from the official archive; set LLAMA_OPENVINO_ROOT if needed.'
    print 'https://docs.openvino.ai/2026/get-started/install-openvino/install-openvino-archive-linux.html'
}
