const ROOT = path self .
const BACKENDS = [cpu vulkan sycl cuda openvino]

def backends [] { $BACKENDS }

# Execute a command inside the appropriate vendor environment.
def --wrapped backend-exec [
    backend: string
    ...args: string
] {
    let setup = match $backend {
        sycl => "/opt/intel/oneapi/setvars.sh"
        openvino => (
            $env.LLAMA_OPENVINO_ROOT?
            | default "/opt/intel/openvino_2026.5"
            | path join "setupvars.sh"
        )
        _ => null
    }

    if $setup != null {
        if not ($setup | path exists) {
            error make {msg: $"Missing environment: ($setup)"}
        }

        ^bash -c '
            setup_env() {
                local script="$1"
                shift
                source "$script"
            }
            setup_env "$1" >&2 || exit $?
            shift
            exec "$@"
        ' backend-env $setup ...$args
    } else {
        ^env ...$args
    }
}

# Build llama.cpp into an independent backend directory.
export def build [
    backend: string@backends = "vulkan"
    --clean
    --jobs(-j): int
    --update
] {
    if $backend not-in $BACKENDS {
        error make {msg: $"Unknown backend: ($backend)"}
    }

    let dir = $ROOT | path join "build" $backend
    let jobs = $jobs | default (sys cpu | length)

    if $jobs < 1 {
        error make {msg: "--jobs must be positive"}
    }

    if $update {
        ^git -C $ROOT pull --ff-only
    }

    if $clean and ($dir | path exists) {
        rm -rf $dir
    }

    let flags = [sycl vulkan cuda openvino] | each {|b|
        let value = if $b == $backend { "ON" } else { "OFF" }
        $"-DGGML_($b | str upcase)=($value)"
    }

    let compiler = if $backend == "sycl" {
        [
            "-DCMAKE_C_COMPILER=icx"
            "-DCMAKE_CXX_COMPILER=icpx"
        ]
    } else {
        []
    }

    print $"Building ($backend) into ($dir)"

    backend-exec $backend cmake -S $ROOT -B $dir -G Ninja -DCMAKE_BUILD_TYPE=Release ...$flags ...$compiler

    backend-exec $backend cmake --build $dir --config Release --parallel $jobs

    print $"Binaries: ($dir | path join 'bin')"
}

# Build every backend independently.
export def build-all [
    --clean
    --jobs(-j): int
] {
    for backend in $BACKENDS {
        mut args = []

        if $clean { $args = ($args | append "--clean") }
        if $jobs != null {
            $args = ($args | append ["--jobs" ($jobs | into string)])
        }

        ^nu -c $"use '($ROOT)/toolkit.nu' *; build ($backend) ($args | str join ' ')"
    }
}

# List compiled backends.
export def builds [] {
    $BACKENDS | each {|backend|
        let dir = $ROOT | path join "build" $backend "bin"

        {
            backend: $backend
            built: ($dir | path join "llama-cli" | path exists)
            path: $dir
        }
    }
}

# Install OpenVINO C++ runtime on Ubuntu x86_64.
export def openvino-setup [] {
    let dest = (
        $env.LLAMA_OPENVINO_ROOT?
        | default "/opt/intel/openvino_2026.5"
        | path expand
    )

    let major = (
        ^bash -c '. /etc/os-release; printf "%s" "${VERSION_ID%%.*}"'
        | str trim
    )

    let distro = (
        ^bash -c '. /etc/os-release; printf "%s" "$ID"'
        | str trim
    )

    if $distro != "ubuntu" or $major not-in ["22" "24" "26"] or (^uname -m | str trim) != "x86_64" {
        error make {msg: "Install OpenVINO manually on this platform"}
    }

    ^sudo apt-get update

    ^sudo apt-get install -y build-essential libssl-dev libtbb12 cmake ninja-build python3-pip curl wget tar git ocl-icd-opencl-dev opencl-headers opencl-clhpp-headers intel-opencl-icd

    if not ($dest | path join "setupvars.sh" | path exists) {
        let version = "2026.5.0.23836.73088206582"
        let url = $"https://storage.openvinotoolkit.org/repositories/openvino/packages/2026.5/linux/openvino_toolkit_ubuntu($major)_($version)_x86_64.tgz"

        let tmp = mktemp -d
        let archive = $tmp | path join "openvino.tgz"

        ^curl -fL -o $archive $url
        ^sudo mkdir -p $dest
        ^sudo tar -xzf $archive -C $dest --strip-components=1

        rm -rf $tmp
    }

    let deps = $dest | path join "install_dependencies" "install_openvino_dependencies.sh"

    if ($deps | path exists) {
        ^sudo -E bash $deps
    }

    print $"OpenVINO installed: ($dest)"
}
