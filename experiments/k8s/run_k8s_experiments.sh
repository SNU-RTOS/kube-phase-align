#!/bin/bash

# =========================================
# K8s Experiment Runner
# =========================================
# 3 Experiment Modes:
#   1. vanilla:  NRI plugin OFF, phase daemon OFF
#   2. zero-phase: NRI plugin ON, phase daemon ON with zero phases
#   3. phase:    NRI plugin ON, phase daemon ON with configured phases (default)
#
# Hook Modes (for zero-phase/phase only):
#   - oci-hook:   Legacy container-level comparison (runs BEFORE task startup)
#   - ld-preload: Uses LD_PRELOAD mechanism (runs AFTER container starts) (default)
#
# Architecture Support:
#   - x86: Local x86 machine (default)
#   - agx-orin: NVIDIA AGX Orin via SSH
#   - aadp: AADP target
#
# Supports two scenarios:
#   1. Quick Deployment: Deploy all tasks at once, run, delete tasks only
#   2. K3s Cluster Restart: Full cluster restart between each run
#
# Usage: ./experiments/k8s/run_k8s_experiments.sh --scenario 1 --nums 10
#        ./experiments/k8s/run_k8s_experiments.sh --scenario 1 --nums 10 --mode vanilla
#        ./experiments/k8s/run_k8s_experiments.sh --scenario 1 --nums 10 --mode zero-phase
#        ./experiments/k8s/run_k8s_experiments.sh --scenario 1,2 --nums 10 --arch x86 --mode phase
#        ./experiments/k8s/run_k8s_experiments.sh --scenario 1 --nums 10 --mode phase --hook-mode oci-hook
#
# Arguments:
#   --scenario SCENARIOS    Comma-separated scenario numbers (1, 2, or 1,2) [required]
#   --nums NUM_RUNS         Number of experiment runs per scenario (default: 10)
#   --arch ARCH             Target architecture: x86, agx-orin, or aadp (default: x86)
#   --mode MODE             Experiment mode: vanilla, zero-phase, or phase (default: phase)
#   --hook-mode HOOK_MODE   Hook mode: oci-hook or ld-preload (default: ld-preload, only for zero-phase/phase)
#   --benchmark BENCHMARK   waters2019, autonomous-robot, or rtss2021 (default: waters2019)
#   --profile PROFILE       full, chain1, chain2, or chain3 (benchmark-dependent)
#   --phase-preset PRESET   zero-phase or optimal (default: optimal)
#   --phase-file FILE       Custom phase ConfigMap YAML
#   --duration SECONDS      Measurement duration per run (default: 120)

set -e

# =========================================
# Configuration
# =========================================

# Base directory
BASE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
K8S_DIR="$BASE_DIR/deployment/k8s"
K8S_BENCHMARK_DIR="$K8S_DIR/benchmarks"
PHASE_SYSTEM_DIR="$BASE_DIR/phase-system"
PHASE_HOOKS_DIR="$PHASE_SYSTEM_DIR/hooks"
EXPERIMENTS_BASE_DIR="$BASE_DIR/experiments"
HOST_LOGS_DIR="$BASE_DIR/logs/k8s"
NAMESPACE="rtacc"

# Experiment-specific directory (will be set in main())
EXPERIMENTS_DIR=""
RUN_START_TIME=""

# Default values
SCENARIOS=""
NUM_RUNS=10
EXEC_TIME=120
ARCH="x86"  # x86 or agx-orin
MODE="phase"  # vanilla, zero-phase, or phase (default)
HOOK_MODE="ld-preload"  # oci-hook or ld-preload (default)
TASK_PROFILE="full"  # full or chain3
BENCHMARK="waters2019"
PHASE_PRESET="optimal"
PHASE_FILE=""
PHASE_CONFIG_FILE=""
SETUP_HOST_RT=false
SCHEDULER_TYPE="fifo"
DEADLINE_CPUSET_ACTIVE=false
RESET_INFRASTRUCTURE=true
GIT_HASH="$(git -C "$BASE_DIR" rev-parse --short HEAD 2>/dev/null || echo unknown)"
TASK_IMAGE="ghcr.io/snu-rtos/rtacc:${GIT_HASH}"
LOGGER_IMAGE="ghcr.io/snu-rtos/rtacc:logger-${GIT_HASH}"

# Core assignments
declare -A CORE_ASSIGNMENTS=(
    ["logger"]="0"
    ["20-detection-deployment.yaml"]="2"
    ["21-sfm-deployment.yaml"]="3"
    ["22-lane-deployment.yaml"]="4"
    ["23-lidar-grabber-deployment.yaml"]="5"
    ["24-canbus-polling-deployment.yaml"]="6"
    ["25-localization-deployment.yaml"]="7"
    ["26-ekf-deployment.yaml"]="8"
    ["27-planner-deployment.yaml"]="9"
    ["28-dasm-deployment.yaml"]="10"
    ["30-depth-estimation-deployment.yaml"]="2"
    ["31-slam-deployment.yaml"]="3"
    ["32-tsp-deployment.yaml"]="4"
    ["33-path-planning-deployment.yaml"]="5"
    ["34-mpc-deployment.yaml"]="6"
    ["40-2d-perception-deployment.yaml"]="2"
    ["41-3d-perception-deployment.yaml"]="3"
    ["42-perception-fusion-deployment.yaml"]="4"
    ["43-tracking-deployment.yaml"]="5"
    ["44-prediction-deployment.yaml"]="6"
    ["45-planning-deployment.yaml"]="7"
    ["46-control-deployment.yaml"]="8"
    ["47-localization-deployment.yaml"]="9"
)

# Deployment manifests selected by the task/core profile. The full profile is
# for the AADP target. chain3 is the 4-core functional-test profile:
# logger=0, sfm=1, planner=2, dasm=3.
TASK_MANIFESTS=()
TASK_NAMES=()
TASK_MANIFEST_DIR=""
declare -A TASK_PERIODS_MS=(
    ["detection"]="200"
    ["sfm"]="33"
    ["lane"]="66"
    ["lidar-grabber"]="33"
    ["canbus-polling"]="10"
    ["localization"]="400"
    ["ekf"]="15"
    ["planner"]="15"
    ["dasm"]="5"
    ["depth-estimation"]="500"
    ["slam"]="1000"
    ["tsp"]="10000"
    ["path-planning"]="2000"
    ["mpc"]="40"
    ["2d-perception"]="33"
    ["3d-perception"]="100"
    ["perception-fusion"]="100"
    ["tracking"]="100"
    ["prediction"]="100"
    ["planning"]="100"
    ["control"]="10"
    ["rtss2021/localization"]="100"
)

configure_task_profile() {
    TASK_MANIFEST_DIR="$K8S_BENCHMARK_DIR/$BENCHMARK"

    if [ "$BENCHMARK" = "waters2019" ]; then
        case "$TASK_PROFILE" in
            full)
                TASK_MANIFESTS=(
                    "20-detection-deployment.yaml"
                    "21-sfm-deployment.yaml"
                    "22-lane-deployment.yaml"
                    "23-lidar-grabber-deployment.yaml"
                    "24-canbus-polling-deployment.yaml"
                    "25-localization-deployment.yaml"
                    "26-ekf-deployment.yaml"
                    "27-planner-deployment.yaml"
                    "28-dasm-deployment.yaml"
                )
                TASK_NAMES=(
                    detection sfm lane lidar-grabber canbus-polling
                    localization ekf planner dasm
                )
                ;;
            chain3)
                TASK_MANIFESTS=(
                    "21-sfm-deployment.yaml"
                    "27-planner-deployment.yaml"
                    "28-dasm-deployment.yaml"
                )
                TASK_NAMES=(sfm planner dasm)
                CORE_ASSIGNMENTS["21-sfm-deployment.yaml"]="1"
                CORE_ASSIGNMENTS["27-planner-deployment.yaml"]="2"
                CORE_ASSIGNMENTS["28-dasm-deployment.yaml"]="3"
                ;;
            *)
                log_error "Invalid waters2019 profile: $TASK_PROFILE (must be full or chain3)"
                return 1
                ;;
        esac
        return
    fi

    if [ "$BENCHMARK" = "autonomous-robot" ]; then
      case "$TASK_PROFILE" in
        full)
            TASK_MANIFESTS=(
                "30-depth-estimation-deployment.yaml"
                "31-slam-deployment.yaml"
                "32-tsp-deployment.yaml"
                "33-path-planning-deployment.yaml"
                "34-mpc-deployment.yaml"
            )
            TASK_NAMES=(depth-estimation slam tsp path-planning mpc)
            ;;
        chain1)
            TASK_MANIFESTS=(
                "30-depth-estimation-deployment.yaml"
                "34-mpc-deployment.yaml"
            )
            TASK_NAMES=(depth-estimation mpc)
            CORE_ASSIGNMENTS["30-depth-estimation-deployment.yaml"]="1"
            CORE_ASSIGNMENTS["34-mpc-deployment.yaml"]="2"
            ;;
        chain2)
            TASK_MANIFESTS=(
                "31-slam-deployment.yaml"
                "33-path-planning-deployment.yaml"
                "34-mpc-deployment.yaml"
            )
            TASK_NAMES=(slam path-planning mpc)
            CORE_ASSIGNMENTS["31-slam-deployment.yaml"]="1"
            CORE_ASSIGNMENTS["33-path-planning-deployment.yaml"]="2"
            CORE_ASSIGNMENTS["34-mpc-deployment.yaml"]="3"
            ;;
        chain3)
            TASK_MANIFESTS=(
                "32-tsp-deployment.yaml"
                "33-path-planning-deployment.yaml"
                "34-mpc-deployment.yaml"
            )
            TASK_NAMES=(tsp path-planning mpc)
            CORE_ASSIGNMENTS["32-tsp-deployment.yaml"]="1"
            CORE_ASSIGNMENTS["33-path-planning-deployment.yaml"]="2"
            CORE_ASSIGNMENTS["34-mpc-deployment.yaml"]="3"
            ;;
        *)
            log_error "Invalid autonomous-robot profile: $TASK_PROFILE (must be full, chain1, chain2, or chain3)"
            return 1
            ;;
      esac
      return
    fi

    case "$TASK_PROFILE" in
        full)
            TASK_MANIFESTS=(
                "40-2d-perception-deployment.yaml"
                "41-3d-perception-deployment.yaml"
                "42-perception-fusion-deployment.yaml"
                "43-tracking-deployment.yaml"
                "44-prediction-deployment.yaml"
                "45-planning-deployment.yaml"
                "46-control-deployment.yaml"
                "47-localization-deployment.yaml"
            )
            TASK_NAMES=(2d-perception 3d-perception perception-fusion tracking prediction planning control localization)
            ;;
        chain1)
            TASK_MANIFESTS=(
                "40-2d-perception-deployment.yaml"
                "42-perception-fusion-deployment.yaml"
                "43-tracking-deployment.yaml"
                "44-prediction-deployment.yaml"
                "45-planning-deployment.yaml"
                "46-control-deployment.yaml"
            )
            TASK_NAMES=(2d-perception perception-fusion tracking prediction planning control)
            CORE_ASSIGNMENTS["40-2d-perception-deployment.yaml"]="1"
            CORE_ASSIGNMENTS["42-perception-fusion-deployment.yaml"]="2"
            CORE_ASSIGNMENTS["43-tracking-deployment.yaml"]="3"
            CORE_ASSIGNMENTS["44-prediction-deployment.yaml"]="4"
            CORE_ASSIGNMENTS["45-planning-deployment.yaml"]="5"
            CORE_ASSIGNMENTS["46-control-deployment.yaml"]="6"
            ;;
        chain2)
            TASK_MANIFESTS=(
                "41-3d-perception-deployment.yaml"
                "42-perception-fusion-deployment.yaml"
                "43-tracking-deployment.yaml"
                "44-prediction-deployment.yaml"
                "45-planning-deployment.yaml"
                "46-control-deployment.yaml"
            )
            TASK_NAMES=(3d-perception perception-fusion tracking prediction planning control)
            CORE_ASSIGNMENTS["41-3d-perception-deployment.yaml"]="1"
            CORE_ASSIGNMENTS["42-perception-fusion-deployment.yaml"]="2"
            CORE_ASSIGNMENTS["43-tracking-deployment.yaml"]="3"
            CORE_ASSIGNMENTS["44-prediction-deployment.yaml"]="4"
            CORE_ASSIGNMENTS["45-planning-deployment.yaml"]="5"
            CORE_ASSIGNMENTS["46-control-deployment.yaml"]="6"
            ;;
        chain3)
            TASK_MANIFESTS=(
                "47-localization-deployment.yaml"
                "45-planning-deployment.yaml"
                "46-control-deployment.yaml"
            )
            TASK_NAMES=(localization planning control)
            CORE_ASSIGNMENTS["47-localization-deployment.yaml"]="1"
            CORE_ASSIGNMENTS["45-planning-deployment.yaml"]="2"
            CORE_ASSIGNMENTS["46-control-deployment.yaml"]="3"
            ;;
        *)
            log_error "Invalid rtss2021 profile: $TASK_PROFILE (must be full, chain1, chain2, or chain3)"
            return 1
            ;;
    esac
}

configure_phase_file() {
    if [ "$MODE" = "zero-phase" ]; then
        PHASE_PRESET="zero-phase"
        PHASE_CONFIG_FILE="$BASE_DIR/benchmark/config/benchmarks/$BENCHMARK/phases/zero-phase.yaml"
    elif [ -n "$PHASE_FILE" ]; then
        PHASE_CONFIG_FILE="$(realpath -m "$PHASE_FILE")"
        PHASE_PRESET="custom"
    else
        PHASE_CONFIG_FILE="$BASE_DIR/benchmark/config/benchmarks/$BENCHMARK/phases/${PHASE_PRESET}.yaml"
    fi

    if [ ! -f "$PHASE_CONFIG_FILE" ]; then
        log_error "Phase ConfigMap file not found: $PHASE_CONFIG_FILE"
        return 1
    fi

    local phase_tasks=()
    if [ "$BENCHMARK" = "waters2019" ]; then
        phase_tasks=(detection sfm lane lidar-grabber canbus-polling localization ekf planner dasm)
    elif [ "$BENCHMARK" = "autonomous-robot" ]; then
        phase_tasks=(depth-estimation slam tsp path-planning mpc)
    else
        phase_tasks=(2d-perception 3d-perception perception-fusion tracking prediction planning control localization)
    fi

    local task phase_us period_ms expected_period
    for task in "${phase_tasks[@]}"; do
        phase_us="$(sed -nE "s/^[[:space:]]*${task}\\.phase:[[:space:]]*\"?([0-9]+)\"?.*/\\1/p" "$PHASE_CONFIG_FILE" | head -1)"
        period_ms="$(sed -nE "s/^[[:space:]]*${task}\\.period:[[:space:]]*\"?([0-9]+)\"?.*/\\1/p" "$PHASE_CONFIG_FILE" | head -1)"
        if [ "$BENCHMARK" = "rtss2021" ] && [ "$task" = "localization" ]; then
            expected_period="${TASK_PERIODS_MS[rtss2021/localization]}"
        else
            expected_period="${TASK_PERIODS_MS[$task]}"
        fi
        if [ -z "$phase_us" ] || [ -z "$period_ms" ]; then
            log_error "$PHASE_CONFIG_FILE is missing $task.phase or $task.period"
            return 1
        fi
        if [ "$period_ms" -ne "$expected_period" ]; then
            log_error "$task period=$period_ms ms, expected $expected_period ms"
            return 1
        fi
        if [ "$phase_us" -ge $((period_ms * 1000)) ]; then
            log_error "$task phase=$phase_us us must be smaller than its period"
            return 1
        fi
    done
}

# =========================================
# Helper Functions
# =========================================

print_usage() {
    cat << EOF
Usage: $0 --scenario <scenarios> --nums <num_runs> [options]

Arguments:
  --scenario SCENARIOS    Comma-separated scenario numbers (1, 2, or 1,2) [required]
  --nums NUM_RUNS         Number of experiment runs per scenario (default: 10)
  --arch ARCH             Target architecture: x86, agx-orin, or aadp (default: x86)
  --mode MODE             Experiment mode: vanilla, zero-phase, or phase (default: phase)
  --hook-mode HOOK_MODE   Hook mode: oci-hook or ld-preload (default: ld-preload, only for zero-phase/phase)
  --benchmark NAME        waters2019, autonomous-robot, or rtss2021 (default: waters2019)
  --profile PROFILE       Task/core profile (default: full)
  --phase-preset PRESET   Phase preset: zero-phase or optimal (default: optimal)
  --phase-file FILE       Custom phase ConfigMap YAML (overrides preset)
  --duration SECONDS      Measurement duration per run (default: 120)
  --scheduler TYPE        fifo (default) or deadline
  --setup-host-rt         Explicitly run the privileged host RT/CPU setup first
  --reuse-infrastructure  Keep existing rtacc namespace/PVs instead of resetting
  --task-image IMAGE      Task image (default: ghcr.io/snu-rtos/rtacc:<git-hash>)
  --logger-image IMAGE    Logger image (default: ghcr.io/snu-rtos/rtacc:logger-<git-hash>)

Modes:
  vanilla:   NRI plugin disabled, phase daemon disabled
  zero-phase: NRI plugin enabled, phase daemon enabled with zero phases (tests NRI hook)
  phase:     NRI plugin enabled, phase daemon enabled with configured phases (full system)

Hook Modes (only applicable when mode is zero-phase or phase):
  oci-hook:   Legacy container-level comparison (runs BEFORE task startup)
  ld-preload: Uses LD_PRELOAD mechanism (runs AFTER container starts) (default)

Architecture Support:
  - x86:       Local x86 machine (uses local kubectx 'default')
  - agx-orin:  NVIDIA AGX Orin via SSH (uses kubectx 'agx-orin')
  - aadp:      AADP target

Environment Setup:
  - x86:       Runs local realtime setup script
  - agx-orin:  Runs realtime setup via SSH on remote AGX Orin

Examples:
  $0 --scenario 1 --nums 10                           # Default: NRI enabled, configured phases, ld-preload
  $0 --scenario 2 --nums 5 --mode vanilla             # NRI disabled
  $0 --scenario 1,2 --nums 20 --arch agx-orin         # AGX Orin, default mode
  $0 --scenario 1 --nums 10 --mode zero-phase         # Test NRI hook with zero phases, ld-preload
  $0 --scenario 1 --nums 10 --mode phase              # Full phase system (same as default)
  $0 --scenario 1 --nums 10 --mode phase --hook-mode oci-hook   # Full phase system with OCI hook
  $0 --scenario 1 --nums 3 --arch aadp --profile chain3 --duration 20
  $0 --scenario 1 --nums 30 --duration 60 --arch aadp \\
     --benchmark autonomous-robot --profile full --mode phase \\
     --hook-mode ld-preload --phase-preset optimal

Scenarios:
  1: Quick Deployment - Deploy all tasks once per run
  2: K3s Cluster Restart - Full cluster restart between runs

Profiles:
  waters2019:
    full, chain3 (sfm -> planner -> dasm)
  autonomous-robot:
    full, chain1 (depth-estimation -> mpc),
    chain2 (slam -> path-planning -> mpc),
    chain3 (tsp -> path-planning -> mpc)
  rtss2021:
    full,
    chain1 (2d-perception -> perception-fusion -> tracking -> prediction -> planning -> control),
    chain2 (3d-perception -> perception-fusion -> tracking -> prediction -> planning -> control),
    chain3 (localization -> planning -> control)
EOF
}

log_info() {
    echo "[INFO] $@"
}

log_warn() {
    echo "[WARN] $@" >&2
}

log_error() {
    echo "[ERROR] $@" >&2
}

log_success() {
    echo "[✓] $@"
}

# =========================================
# Parse Arguments
# =========================================

while [[ $# -gt 0 ]]; do
    case $1 in
        --scenario)
            SCENARIOS="$2"
            shift 2
            ;;
        --nums)
            NUM_RUNS="$2"
            shift 2
            ;;
        --arch)
            ARCH="$2"
            if [[ "$ARCH" != "x86" && "$ARCH" != "agx-orin" && "$ARCH" != "aadp" ]]; then
                log_error "Invalid architecture: $ARCH (must be x86 or agx-orin or aadp)"
                exit 1
            fi
            shift 2
            ;;
        --mode)
            MODE="$2"
            if [[ "$MODE" != "vanilla" && "$MODE" != "zero-phase" && "$MODE" != "phase" ]]; then
                log_error "Invalid mode: $MODE (must be vanilla, zero-phase, or phase)"
                exit 1
            fi
            shift 2
            ;;
        --hook-mode)
            HOOK_MODE="$2"
            if [[ "$HOOK_MODE" != "oci-hook" && "$HOOK_MODE" != "ld-preload" ]]; then
                log_error "Invalid hook mode: $HOOK_MODE (must be oci-hook or ld-preload)"
                exit 1
            fi
            shift 2
            ;;
        --benchmark)
            BENCHMARK="$2"
            if [[ "$BENCHMARK" != "waters2019" && "$BENCHMARK" != "autonomous-robot" && "$BENCHMARK" != "rtss2021" ]]; then
                log_error "Invalid benchmark: $BENCHMARK (must be waters2019, autonomous-robot, or rtss2021)"
                exit 1
            fi
            shift 2
            ;;
        --profile)
            TASK_PROFILE="$2"
            if [[ "$TASK_PROFILE" != "full" && "$TASK_PROFILE" != "chain1" &&
                  "$TASK_PROFILE" != "chain2" && "$TASK_PROFILE" != "chain3" ]]; then
                log_error "Invalid profile: $TASK_PROFILE"
                exit 1
            fi
            shift 2
            ;;
        --phase-preset)
            PHASE_PRESET="$2"
            if [[ "$PHASE_PRESET" != "zero-phase" && "$PHASE_PRESET" != "optimal" ]]; then
                log_error "Invalid phase preset: $PHASE_PRESET"
                exit 1
            fi
            shift 2
            ;;
        --phase-file)
            PHASE_FILE="$2"
            shift 2
            ;;
        --duration)
            EXEC_TIME="$2"
            if ! [[ "$EXEC_TIME" =~ ^[1-9][0-9]*$ ]]; then
                log_error "Invalid duration: $EXEC_TIME (must be a positive integer in seconds)"
                exit 1
            fi
            shift 2
            ;;
        --scheduler)
            SCHEDULER_TYPE="$2"
            if [[ "$SCHEDULER_TYPE" != "fifo" && "$SCHEDULER_TYPE" != "deadline" ]]; then
                log_error "Invalid scheduler: $SCHEDULER_TYPE (must be fifo or deadline)"
                exit 1
            fi
            shift 2
            ;;
        --setup-host-rt)
            SETUP_HOST_RT=true
            shift
            ;;
        --reuse-infrastructure)
            RESET_INFRASTRUCTURE=false
            shift
            ;;
        --task-image)
            TASK_IMAGE="$2"
            shift 2
            ;;
        --logger-image)
            LOGGER_IMAGE="$2"
            shift 2
            ;;
        --help|-h)
            print_usage
            exit 0
            ;;
        *)
            log_error "Unknown option: $1"
            print_usage
            exit 1
            ;;
    esac
done

if [ -z "$SCENARIOS" ]; then
    log_error "Missing required argument: --scenario"
    print_usage
    exit 1
fi

if [ "$SCHEDULER_TYPE" = "deadline" ] && [ "${RTACC_ENABLE_EXPERIMENTAL_DEADLINE:-0}" != "1" ]; then
    log_error "Deadline prototype is disabled; see docs/benchmark/SCHED_DEADLINE_KO.md"
    exit 1
fi

# Validate scenarios
for scenario in $(echo "$SCENARIOS" | tr ',' ' '); do
    if [[ ! "$scenario" =~ ^[12]$ ]]; then
        log_error "Invalid scenario: $scenario (must be 1 or 2)"
        exit 1
    fi
done

# =========================================
# Architecture Setup Functions
# =========================================

setup_environment() {
    log_info "Setting up environment for architecture: $ARCH"

    if [ "$SCHEDULER_TYPE" = "deadline" ]; then
        if [ ! -d /sys/fs/cgroup/cpuset/rtacc-deadline ]; then
            log_info "Reserving CPUs 1-9 as single-CPU Deadline root-domains..."
            sudo "$BASE_DIR/scripts/setup/rtacc-deadline-cpuset.sh" apply
            DEADLINE_CPUSET_ACTIVE=true
        else
            log_info "Using pre-existing RTACC Deadline CPU reservation"
        fi
        sudo "$BASE_DIR/scripts/setup/rtacc-deadline-cpuset.sh" admission
    elif [ -d /sys/fs/cgroup/cpuset/rtacc-deadline ]; then
        log_info "Removing stale Deadline cpuset layout before FIFO core binding..."
        sudo "$BASE_DIR/scripts/setup/rtacc-deadline-cpuset.sh" rollback
    fi

    if [ "$SETUP_HOST_RT" != true ]; then
        log_info "Skipping host RT/CPU setup (K8s experiment does not require sudo)"
        return 0
    fi

    # Setup realtime environment
    log_info "Running realtime setup for $ARCH..."
    if ! sudo "$BASE_DIR/scripts/setup/rtacc-realtime-setup.sh" --arch "$ARCH"; then
        log_error "Failed to run realtime setup for $ARCH"
        return 1
    fi

    log_success "$ARCH environment setup complete"
    return 0
}

verify_local_images() {
    local image

    for image in "$TASK_IMAGE" "$LOGGER_IMAGE"; do
        if ! sudo k3s ctr images list -q 2>/dev/null | grep -Fx "$image" >/dev/null; then
            log_error "Required image is not present in K3s containerd: $image"
            log_error "Build/import the current commit image or pass --task-image/--logger-image."
            return 1
        fi
    done

    log_success "Using current-commit images: $TASK_IMAGE, $LOGGER_IMAGE"
}

update_configmap_arch() {
    log_info "Updating ConfigMap with ARCH=$ARCH and SCHED_TYPE=$SCHEDULER_TYPE"

    local temp_configmap=$(mktemp)

    # Get current configmap and update ARCH field
    kubectl get configmap global-env -n $NAMESPACE -o yaml | \
        sed -e "s/^  ARCH: .*/  ARCH: \"$ARCH\"/" \
            -e "s/^  SCHED_TYPE: .*/  SCHED_TYPE: \"$SCHEDULER_TYPE\"/" > "$temp_configmap"

    if ! kubectl apply -f "$temp_configmap"; then
        log_error "Failed to update ConfigMap with ARCH: $ARCH"
        rm "$temp_configmap"
        return 1
    fi

    rm "$temp_configmap"
    log_success "ConfigMap updated with ARCH: $ARCH"
    return 0
}


# =========================================
# Cleanup Handler
# =========================================

cleanup() {
    echo ""
    log_info "Cleanup signal received. Cleaning up..."

    # Keep infrastructure intact; remove only experiment Deployments.
    log_info "Deleting experiment deployments..."
    kubectl delete deployment -n "$NAMESPACE" --all --ignore-not-found=true 2>/dev/null || true

    if [ "$DEADLINE_CPUSET_ACTIVE" = true ] && [ -e /run/rtacc-deadline-cpuset/active ]; then
        sudo "$BASE_DIR/scripts/setup/rtacc-deadline-cpuset.sh" rollback || true
    fi

    log_success "Cleanup complete"
    exit 1
}

trap cleanup SIGINT SIGTERM

# =========================================
# Core K8s Operations
# =========================================

setup_infrastructure() {
    log_info "Setting up K8s infrastructure..."

    # 1. Setup environment based on architecture
    log_info "Step 1: Setting up environment for $ARCH..."
    if ! setup_environment; then
        log_error "Failed to setup environment"
        return 1
    fi

    sleep 2

    # 2. Call deploy-setup.sh for base infrastructure
    log_info "Step 2: Calling deploy-setup.sh for base infrastructure (mode: $MODE)..."

    # Build deploy-setup.sh command based on mode
    local deploy_setup_args=("--phase-config" "$PHASE_CONFIG_FILE")
    if [ "$RESET_INFRASTRUCTURE" = true ]; then
        deploy_setup_args+=("--reset")
    fi

    case "$MODE" in
        vanilla)
            log_info "  Mode: vanilla (phase injection disabled; common core binding retained)"
            deploy_setup_args+=("--enable-nri" "--disable-phase-daemon")
            ;;
        zero-phase)
            log_info "  Mode: zero-phase (NRI plugin enabled, phase daemon enabled with zero phases)"
            deploy_setup_args+=("--enable-nri" "--enable-phase-daemon")
            ;;
        phase)
            log_info "  Mode: phase (NRI plugin enabled, phase daemon enabled with configured phases)"
            deploy_setup_args+=("--enable-nri" "--enable-phase-daemon")
            ;;
    esac

    if ! "$K8S_DIR/deploy-setup.sh" "${deploy_setup_args[@]}"; then
        log_error "Infrastructure setup failed"
        return 1
    fi

    # Keep core placement identical in vanilla mode while disabling only the
    # phase injection plugin. The core-binding sidecar remains active.
    if [ "$MODE" = "vanilla" ]; then
        kubectl patch configmap nri-phase-hook-config -n "$NAMESPACE" \
            --type merge -p '{"data":{"TARGET_NAMESPACE":"__disabled__"}}'
        kubectl rollout restart daemonset/nri-phase-hook -n "$NAMESPACE"
        kubectl rollout status daemonset/nri-phase-hook -n "$NAMESPACE" --timeout=60s
    fi

    # 3. Apply benchmark-specific periods and phases. deploy-setup.sh
    # installs this same configuration before the daemon starts; re-applying it
    # here keeps the selected preset explicit in the experiment trace.
    if [ "$MODE" != "vanilla" ]; then
        log_info "Step 3: Applying phase configuration: $PHASE_CONFIG_FILE"
        kubectl apply -f "$PHASE_CONFIG_FILE"
    fi

    # zero-phase is a semantic mode, so it always selects the all-zero preset.
    if [ "$MODE" = "zero-phase" ]; then
        log_info "Step 3.1: Using zero-phase preset (all phases zero)"
    elif [ "$MODE" = "phase" ]; then
        log_info "Step 3.1: Using phase preset '$PHASE_PRESET'"
    else
        log_info "Step 3: Skipping phase configuration (vanilla mode - no phase daemon)"
    fi

    # 3.5. Update hook mode if not vanilla
    if [ "$MODE" != "vanilla" ]; then
        log_info "Step 3.5: Setting hook mode to $HOOK_MODE..."
        local temp_hook_configmap=$(mktemp)
        kubectl get configmap nri-phase-hook-config -n $NAMESPACE -o yaml 2>/dev/null | \
            sed "s/^  PHASE_HOOK_MODE: .*/  PHASE_HOOK_MODE: \"$HOOK_MODE\"/" > "$temp_hook_configmap"
        kubectl apply -f "$temp_hook_configmap" 2>/dev/null || true
        rm "$temp_hook_configmap"
        log_success "Hook mode set to $HOOK_MODE"

        # Restart NRI plugin DaemonSet to apply the new hook mode
        log_info "Restarting NRI plugin DaemonSet..."
        kubectl rollout restart daemonset -n $NAMESPACE nri-phase-hook 2>/dev/null || true
        kubectl rollout status daemonset/nri-phase-hook -n "$NAMESPACE" --timeout=60s
        log_success "NRI plugin DaemonSet restarted"
    else
        log_info "Step 3.5: Skipping hook mode configuration (vanilla phase injection disabled)"
    fi

    # 4. Update ConfigMap with correct ARCH value
    log_info "Step 4: Updating ConfigMap with ARCH value..."
    sleep 2
    if ! update_configmap_arch; then
        log_error "Failed to update ConfigMap with ARCH"
        return 1
    fi

    log_success "Infrastructure setup complete"
}

deploy_logger() {
    log_info "Deploying logger..."

    local logger_core="${CORE_ASSIGNMENTS[logger]}"
    local temp_yaml=$(mktemp)

    # Add core-id annotation to template.metadata using sed
    # Insert annotations after "metadata:" line in template section
    sed -e '/^  template:$/,/^  [^ ]/ {
        /^    metadata:$/ a\      annotations:\n        core-id: "'$logger_core'"
    }' -e "s|image: ghcr.io/snu-rtos/rtacc:logger|image: $LOGGER_IMAGE|" \
        "$K8S_DIR/10-logger-deployment.yaml" > "$temp_yaml"

    kubectl apply -f "$temp_yaml"
    rm "$temp_yaml"

    sleep 2
    log_success "Logger deployed"
}

deploy_tasks() {
    log_info "Deploying ${#TASK_MANIFESTS[@]} task deployments (profile: $TASK_PROFILE)..."

    # Create temporary combined YAML file
    local combined_yaml=$(mktemp)
    > "$combined_yaml"  # Empty the file

    # Process all YAML files and combine them
    for filename in "${TASK_MANIFESTS[@]}"; do
        local yaml_file="$TASK_MANIFEST_DIR/$filename"
        if [ -f "$yaml_file" ]; then
            local core="${CORE_ASSIGNMENTS[$filename]}"
            local annotation_key="core-id"
            if [ "$SCHEDULER_TYPE" = "deadline" ]; then
                annotation_key="scheduling.rtacc.io/deadline-core"
            fi

            log_info "Processing $filename with core $core..."

            if [ -z "$core" ]; then
                log_warn "No core assignment for $filename, using default"
                cat "$yaml_file" >> "$combined_yaml"
            else
                # Add core-id annotation to template.metadata using sed
                sed -e '/^  template:$/,/^  [^ ]/ {
                    /^    metadata:$/ a\      annotations:\n        '"$annotation_key"': "'$core'"
                }' -e "s|image: ghcr.io/snu-rtos/rtacc:latest|image: $TASK_IMAGE|" \
                    "$yaml_file" >> "$combined_yaml"
            fi
            # Add YAML separator between documents
            echo "---" >> "$combined_yaml"
        fi
    done

    # Apply all at once
    log_info "Applying all task deployments at once..."
    kubectl apply -f "$combined_yaml"
    rm "$combined_yaml"

    sleep 2
    log_success "Task deployments applied"
}

delete_task_deployments() {
    log_info "Deleting benchmark task deployments..."

    kubectl delete deployment -n "$NAMESPACE" --all --ignore-not-found=true 2>/dev/null || true

    sleep 2
    log_success "Task deployments deleted"
}

wait_for_deployments() {
    local timeout="$1"
    shift

    for deployment in "$@"; do
        log_info "Waiting for deployment/$deployment..."
        if ! kubectl rollout status "deployment/$deployment" -n "$NAMESPACE" \
            --timeout="${timeout}s"; then
            log_error "deployment/$deployment did not become Available"
            kubectl get pods -n "$NAMESPACE" -l "app=$deployment" -o wide || true
            return 1
        fi
    done
}

collect_logs() {
    local run_number=$1
    local scenario=$2
    local result_dir="$EXPERIMENTS_DIR/scenario${scenario}_run_${run_number}"

    log_info "Collecting logs for scenario $scenario, run $run_number..."
    mkdir -p "$result_dir"

    {
        echo "benchmark=$BENCHMARK"
        echo "profile=$TASK_PROFILE"
        echo "mode=$MODE"
        echo "hook_mode=$HOOK_MODE"
        echo "phase_preset=$PHASE_PRESET"
        echo "phase_config_file=$PHASE_CONFIG_FILE"
        echo "architecture=$ARCH"
        echo "task_image=$TASK_IMAGE"
        echo "logger_image=$LOGGER_IMAGE"
        echo "nri_image=${NRI_IMAGE:-ghcr.io/snu-rtos/rtacc:nri}"
        echo "phase_daemon_image=${PHASE_DAEMON_IMAGE:-ghcr.io/snu-rtos/rtacc:phase-daemon}"
        echo "duration_seconds=$EXEC_TIME"
        echo "run_start_time=$RUN_START_TIME"
    } > "$result_dir/run.env"

    if [ "$MODE" != "vanilla" ]; then
        kubectl get configmap task-phases -n "$NAMESPACE" -o yaml \
            > "$result_dir/task-phases.yaml" 2>&1 || true
    fi

    # Copy logs
    if [ -d "$HOST_LOGS_DIR" ] && [ -n "$(ls -A "$HOST_LOGS_DIR" 2>/dev/null)" ]; then
        cp -r "$HOST_LOGS_DIR"/* "$result_dir/" 2>/dev/null || true
        local copied_count=$(find "$result_dir" -type f 2>/dev/null | wc -l)
        log_success "Copied $copied_count files to $result_dir"
    else
        log_warn "No logs found in $HOST_LOGS_DIR"
    fi

    # Save pod status
    kubectl get pods -n $NAMESPACE -o wide > "$result_dir/pod_status.txt" 2>&1 || true
    kubectl get pods -n "$NAMESPACE" \
        -o jsonpath='{range .items[*]}{.metadata.name}{"\t"}{range .spec.initContainers[*]}{.name}{"="}{.image}{" "}{end}{range .spec.containers[*]}{.name}{"="}{.image}{" "}{end}{"\n"}{end}' \
        > "$result_dir/pod_images.txt" 2>&1 || true

    # Save events
    kubectl get events -n $NAMESPACE --sort-by='.lastTimestamp' > "$result_dir/k8s_events.txt" 2>&1 || true

    # Preserve phase-system evidence alongside the CSVs. These files make it
    # possible to verify hook injection and daemon T0 responses for a run
    # without relying on the current cluster log buffer.
    if kubectl get daemonset nri-phase-hook -n $NAMESPACE >/dev/null 2>&1; then
        kubectl logs -n $NAMESPACE daemonset/nri-phase-hook -c nri-phase-hook \
            --since-time="$RUN_START_TIME" \
            > "$result_dir/nri-phase-hook.log" 2>&1 || true
        kubectl logs -n $NAMESPACE daemonset/nri-phase-hook -c nri-core-binding \
            --since-time="$RUN_START_TIME" \
            > "$result_dir/nri-core-binding.log" 2>&1 || true
    fi

    if kubectl get daemonset phase-daemon -n $NAMESPACE >/dev/null 2>&1; then
        kubectl logs -n $NAMESPACE daemonset/phase-daemon \
            --since-time="$RUN_START_TIME" \
            > "$result_dir/phase-daemon.log" 2>&1 || true
    fi
}

clear_logs() {
    log_info "Clearing logs directory..."
    rm -rf "$HOST_LOGS_DIR"/* 2>/dev/null || true

    # Clear /dev/shm/rtacc/* but preserve phase-daemon.sock
    find /dev/shm/rtacc -mindepth 1 -maxdepth 1 ! -name 'phase-daemon.sock' -exec rm -rf {} + 2>/dev/null || true

    log_success "Logs cleared (phase-daemon.sock preserved)"
}

# =========================================
# Scenario 1: Quick Deployment
# =========================================

run_scenario_1() {
    log_info "========================================"
    log_info "Scenario 1: Quick Deployment"
    log_info "========================================"

    # Setup infrastructure (includes phase-daemon deployment)
    setup_infrastructure

    local success_count=0
    local failed_count=0

    for run in $(seq 1 $NUM_RUNS); do
        log_info "========================================"
        log_info "Scenario 1 - Run $run/$NUM_RUNS"
        log_info "========================================"

        clear_logs
        RUN_START_TIME="$(date -u +%Y-%m-%dT%H:%M:%SZ)"

        # Deploy logger first
        log_info "Deploying logger..."
        deploy_logger

        # Wait for logger to be ready
        if ! wait_for_deployments 60 logger; then
            log_error "Logger failed to start"
            failed_count=$((failed_count + 1))
            continue
        fi

        # Deploy tasks
        deploy_tasks

        # Wait for logger plus the tasks selected by the profile.
        if ! wait_for_deployments 120 "${TASK_NAMES[@]}"; then
            log_error "Failed to start pods in run $run"
            failed_count=$((failed_count + 1))
            continue
        fi

        # Show deployed pods
        log_info "Currently running pods:"
        kubectl get pods -n $NAMESPACE -o wide

        # Run experiment
        log_info "Running experiment for ${EXEC_TIME}s..."
        sleep "$EXEC_TIME"

        # Collect logs
        collect_logs "$run" "1"

        # A run is successful only when live RT/core state and every expected
        # E2E chain file pass verification.
        local result_dir="$EXPERIMENTS_DIR/scenario1_run_${run}"
        if ! bash "$BASE_DIR/experiments/k8s/verify_k8s_run.sh" \
            --result-dir "$result_dir" --benchmark "$BENCHMARK" --profile "$TASK_PROFILE" \
            --mode "$MODE" --hook-mode "$HOOK_MODE" --scheduler "$SCHEDULER_TYPE"; then
            log_error "Verification failed in run $run (see $result_dir/verification.txt)"
            failed_count=$((failed_count + 1))
            kubectl delete deployment -n $NAMESPACE --all --ignore-not-found=true 2>/dev/null || true
            continue
        fi

        # Delete all deployments (including logger) for clean slate next run
        log_info "Cleaning up all deployments for next run..."
        kubectl delete deployment -n $NAMESPACE --all --ignore-not-found=true 2>/dev/null || true
        sleep 2

        success_count=$((success_count + 1))
        log_success "Run $run/$NUM_RUNS completed"
    done

    # Summary
    log_info "========================================"
    log_info "Scenario 1 Summary"
    log_info "========================================"
    log_info "Total runs: $NUM_RUNS"
    log_info "Successful: $success_count"
    log_info "Failed: $failed_count"
    log_info "Results in: $EXPERIMENTS_DIR/scenario1_run_*"

    [ "$failed_count" -eq 0 ]
}

# =========================================
# Scenario 2: K3s Cluster Restart
# =========================================

restart_k3s_cluster() {
    log_info "Restarting K3s cluster..."

    # Kill cluster
    if [ -f "/usr/local/bin/k3s-killall.sh" ]; then
        /usr/local/bin/k3s-killall.sh
        log_success "K3s processes killed"
    else
        log_error "/usr/local/bin/k3s-killall.sh not found"
        return 1
    fi

    sleep 5

    # Start service
    log_info "Starting K3s service..."
    sudo systemctl start k3s

    # Wait for K3s to be ready
    local max_wait=120
    local elapsed=0

    while [ $elapsed -lt $max_wait ]; do
        if systemctl is-active --quiet k3s && kubectl cluster-info &>/dev/null; then
            log_success "K3s is ready"
            sleep 10  # Additional stabilization
            return 0
        fi

        sleep 2
        elapsed=$((elapsed + 2))
        echo -n "."
    done

    echo ""
    log_error "Timeout waiting for K3s to be ready"
    return 1
}

run_scenario_2() {
    log_info "========================================"
    log_info "Scenario 2: K3s Cluster Restart"
    log_info "========================================"

    # Setup infrastructure (will be preserved across cluster restarts)
    setup_infrastructure

    # Warmup: Deploy everything once
    log_info "Warmup: Initial deployment..."
    deploy_logger

    # Wait for logger to be ready
    if ! wait_for_deployments 60 logger; then
        log_error "Logger failed to start during warmup"
        return 1
    fi

    deploy_tasks

    if ! wait_for_deployments 120 "${TASK_NAMES[@]}"; then
        log_error "Warmup failed"
        return 1
    fi

    log_success "Warmup complete - pod placement verified"
    log_info "Currently deployed pods:"
    kubectl get pods -n $NAMESPACE -o wide

    local success_count=0
    local failed_count=0

    for run in $(seq 1 $NUM_RUNS); do
        log_info "========================================"
        log_info "Scenario 2 - Run $run/$NUM_RUNS"
        log_info "========================================"

        # Restart cluster
        if ! restart_k3s_cluster; then
            log_error "Cluster restart failed in run $run"
            failed_count=$((failed_count + 1))
            continue
        fi

        # Clear logs after cluster restart (before pod recovery)
        log_info "Clearing logs after cluster restart..."
        clear_logs
        RUN_START_TIME="$(date -u +%Y-%m-%dT%H:%M:%SZ)"

        # Wait for pods to recover (K8s auto-redeploys)
        if ! wait_for_deployments 120 logger "${TASK_NAMES[@]}"; then
            log_error "Pods failed to recover in run $run"
            failed_count=$((failed_count + 1))
            continue
        fi

        # Delete logger deployment and redeploy it with fresh volume mounts
        log_info "Redeploying logger for fresh volume mounts..."
        kubectl delete deployment logger -n $NAMESPACE --ignore-not-found=true 2>/dev/null || true
        sleep 2

        # Redeploy logger
        deploy_logger

        # Wait for logger to be ready
        if ! wait_for_deployments 60 logger; then
            log_error "Logger failed to restart in run $run"
            failed_count=$((failed_count + 1))
            continue
        fi

        # Show deployed pods
        log_info "All pods ready after logger redeploy:"
        kubectl get pods -n $NAMESPACE -o wide

        # Run experiment
        log_info "Running experiment for ${EXEC_TIME}s..."
        sleep "$EXEC_TIME"

        # Collect logs
        collect_logs "$run" "2"

        local result_dir="$EXPERIMENTS_DIR/scenario2_run_${run}"
        if ! bash "$BASE_DIR/experiments/k8s/verify_k8s_run.sh" \
            --result-dir "$result_dir" --benchmark "$BENCHMARK" --profile "$TASK_PROFILE" \
            --mode "$MODE" --hook-mode "$HOOK_MODE" --scheduler "$SCHEDULER_TYPE"; then
            log_error "Verification failed in run $run (see $result_dir/verification.txt)"
            failed_count=$((failed_count + 1))
            continue
        fi

        success_count=$((success_count + 1))
        log_success "Run $run/$NUM_RUNS completed"
    done

    # Summary
    log_info "========================================"
    log_info "Scenario 2 Summary"
    log_info "========================================"
    log_info "Total runs: $NUM_RUNS"
    log_info "Successful: $success_count"
    log_info "Failed: $failed_count"
    log_info "Results in: $EXPERIMENTS_DIR/scenario2_run_*"

    [ "$failed_count" -eq 0 ]
}

# =========================================
# Main Execution
# =========================================

main() {
    configure_task_profile
    if [ "$SCHEDULER_TYPE" = "deadline" ]; then
        local deadline_index=1
        local deadline_manifest
        for deadline_manifest in "${TASK_MANIFESTS[@]}"; do
            CORE_ASSIGNMENTS["$deadline_manifest"]="$deadline_index"
            deadline_index=$((deadline_index + 1))
        done
        if [ "$deadline_index" -gt 10 ]; then
            log_error "Deadline mode supports at most 9 task CPUs"
            return 1
        fi
    fi
    configure_phase_file

    # Create experiment-specific directory with timestamp
    local timestamp=$(date +"%Y%m%d_%H%M%S")
    local experiment_name="experiment_${timestamp}"

    # Add suffix based on mode, hook mode (if applicable), and architecture
    if [ "$MODE" != "vanilla" ]; then
        experiment_name="${experiment_name}_${BENCHMARK}_${MODE}_${HOOK_MODE}_${PHASE_PRESET}_${ARCH}_${TASK_PROFILE}"
    else
        experiment_name="${experiment_name}_${BENCHMARK}_${MODE}_${ARCH}_${TASK_PROFILE}"
    fi

    EXPERIMENTS_DIR="$EXPERIMENTS_BASE_DIR/$experiment_name"

    log_info "========================================"
    log_info "K8s Experiment Runner"
    log_info "========================================"
    log_info "Benchmark: $BENCHMARK"
    log_info "Mode: $MODE"
    log_info "Hook Mode: $HOOK_MODE"
    log_info "Architecture: $ARCH"
    log_info "Task profile: $TASK_PROFILE"
    log_info "Scheduler: $SCHEDULER_TYPE"
    log_info "Phase preset: $PHASE_PRESET"
    log_info "Phase config: $PHASE_CONFIG_FILE"
    log_info "Scenarios: $SCENARIOS"
    log_info "Runs per scenario: $NUM_RUNS"
    log_info "Execution time per run: ${EXEC_TIME}s"
    log_info "Task image: $TASK_IMAGE"
    log_info "Logger image: $LOGGER_IMAGE"
    log_info ""
    log_info "Configuration:"
    case "$MODE" in
        vanilla)
            log_info "  - Phase Injection: Disabled"
            log_info "  - NRI Core Binding: Enabled (common to all modes)"
            log_info "  - Phase Daemon: Disabled"
            log_info "  - Hook Mode: N/A (vanilla mode)"
            ;;
        zero-phase)
            log_info "  - NRI Plugin: Enabled"
            log_info "  - Phase Daemon: Enabled"
            log_info "  - Phases: 0 (zero-phase test)"
            log_info "  - Hook Mode: $HOOK_MODE"
            ;;
        phase)
            log_info "  - NRI Plugin: Enabled"
            log_info "  - Phase Daemon: Enabled"
            log_info "  - Phases: $PHASE_PRESET ($PHASE_CONFIG_FILE)"
            log_info "  - Hook Mode: $HOOK_MODE"
            ;;
    esac
    log_info "Results directory: $EXPERIMENTS_DIR"
    log_info "========================================"
    echo ""

    # Prepare directories
    mkdir -p "$EXPERIMENTS_DIR"
    mkdir -p "$HOST_LOGS_DIR"

    verify_local_images

    local overall_success=0
    local overall_failed=0

    # Run scenarios
    for scenario in $(echo "$SCENARIOS" | tr ',' ' '); do
        case $scenario in
            1)
                if run_scenario_1; then
                    overall_success=$((overall_success + 1))
                else
                    overall_failed=$((overall_failed + 1))
                fi
                echo ""
                ;;
            2)
                if run_scenario_2; then
                    overall_success=$((overall_success + 1))
                else
                    overall_failed=$((overall_failed + 1))
                fi
                echo ""
                ;;
        esac
    done

    # Final cleanup (only experiment deployments, keep infrastructure)
    log_info "========================================"
    log_info "Final Cleanup (Experiment Resources Only)"
    log_info "========================================"

    # Delete only task deployments and logger
    delete_task_deployments
    kubectl delete deployment logger -n $NAMESPACE --ignore-not-found=true 2>/dev/null || true

    if [ "$DEADLINE_CPUSET_ACTIVE" = true ] && [ -e /run/rtacc-deadline-cpuset/active ]; then
        sudo "$BASE_DIR/scripts/setup/rtacc-deadline-cpuset.sh" rollback
        DEADLINE_CPUSET_ACTIVE=false
    fi

    log_info "Note: Infrastructure resources (PV, PVC, Phase Daemon, namespace) are preserved"
    log_info "To clean up infrastructure, use: $K8S_DIR/undeploy.sh"

    log_success "Experiment resources cleaned up"

    # Final summary
    echo ""
    log_info "========================================"
    log_info "All Experiments Completed"
    log_info "========================================"
    log_info "Results directory: $EXPERIMENTS_DIR"
    echo ""

    # List result directories
    log_info "Result directories:"
    find "$EXPERIMENTS_DIR" -maxdepth 1 -type d -name "scenario*_run_*" | sort | head -20

    if [ $(find "$EXPERIMENTS_DIR" -maxdepth 1 -type d -name "scenario*_run_*" | wc -l) -gt 20 ]; then
        log_info "... and more (total $(find "$EXPERIMENTS_DIR" -maxdepth 1 -type d -name "scenario*_run_*" | wc -l) runs)"
    fi

    echo ""
    log_info "========================================"
    log_info "Experiment Summary"
    log_info "========================================"
    log_info "Experiment directory: $EXPERIMENTS_DIR"
    log_info "Total scenario runs: $(find "$EXPERIMENTS_DIR" -maxdepth 1 -type d -name "scenario*_run_*" 2>/dev/null | wc -l)"
    echo ""
    log_success "Experiment execution completed"

    [ "$overall_failed" -eq 0 ]
}

main "$@"
