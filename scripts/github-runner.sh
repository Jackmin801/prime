#!/bin/bash
#
# GitHub Actions Self-Hosted Runner Manager
# Uses Prime CLI to spin up and manage GPU-enabled GitHub Actions runners
#
# Usage:
#   ./github-runner.sh create --repo owner/repo --token <runner-token> [options]
#   ./github-runner.sh terminate --pod-id <pod-id>
#   ./github-runner.sh list
#
# Examples:
#   # Create a runner for a repository
#   ./github-runner.sh create --repo myorg/myrepo --token AXXXXXX... --gpu-type A100 --gpu-count 1
#
#   # Create a runner for an organization
#   ./github-runner.sh create --org myorg --token AXXXXXX... --gpu-type H100_SXM --gpu-count 8
#
#   # List running pods
#   ./github-runner.sh list
#
#   # Terminate a runner
#   ./github-runner.sh terminate --pod-id abc123
#

set -e

# Colors for output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m' # No Color

# Default values
DEFAULT_GPU_TYPE="A100"
DEFAULT_GPU_COUNT=1
DEFAULT_DISK_SIZE=100
DEFAULT_RUNNER_VERSION="2.321.0"
DEFAULT_LABELS="self-hosted,gpu,prime"

# Script directory
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

print_usage() {
    cat << EOF
GitHub Actions Self-Hosted Runner Manager

USAGE:
    $(basename "$0") <command> [options]

COMMANDS:
    create      Create a new GPU-enabled runner
    terminate   Terminate a running pod
    list        List running pods

CREATE OPTIONS:
    --repo <owner/repo>     GitHub repository (e.g., myorg/myrepo)
    --org <organization>    GitHub organization (alternative to --repo)
    --token <token>         Runner registration token from GitHub
    --name <name>           Runner name (default: auto-generated)
    --gpu-type <type>       GPU type (default: ${DEFAULT_GPU_TYPE})
    --gpu-count <count>     Number of GPUs (default: ${DEFAULT_GPU_COUNT})
    --disk-size <gb>        Disk size in GB (default: ${DEFAULT_DISK_SIZE})
    --labels <labels>       Comma-separated labels (default: ${DEFAULT_LABELS})
    --runner-version <ver>  Runner version (default: ${DEFAULT_RUNNER_VERSION})
    --ephemeral             Runner will exit after one job
    --no-wait               Don't wait for runner to be ready
    --team-id <id>          Team ID for the pod

TERMINATE OPTIONS:
    --pod-id <id>           Pod ID to terminate
    -y, --yes               Skip confirmation

LIST OPTIONS:
    --output <format>       Output format: table or json (default: table)

EXAMPLES:
    # Create a runner for a repository
    $(basename "$0") create --repo myorg/myrepo --token AXXXXXX...

    # Create an 8xH100 runner for an organization
    $(basename "$0") create --org myorg --token AXXXXXX... --gpu-type H100_SXM --gpu-count 8

    # Create ephemeral runner that exits after one job
    $(basename "$0") create --repo myorg/myrepo --token AXXXXXX... --ephemeral

    # Terminate a runner
    $(basename "$0") terminate --pod-id abc123

HOW TO GET A RUNNER TOKEN:
    Repository: Settings > Actions > Runners > New self-hosted runner
    Organization: Settings > Actions > Runners > New runner

    Or use the GitHub CLI:
    gh api repos/{owner}/{repo}/actions/runners/registration-token -X POST --jq '.token'
    gh api orgs/{org}/actions/runners/registration-token -X POST --jq '.token'

EOF
}

log_info() {
    echo -e "${BLUE}[INFO]${NC} $1"
}

log_success() {
    echo -e "${GREEN}[SUCCESS]${NC} $1"
}

log_warn() {
    echo -e "${YELLOW}[WARN]${NC} $1"
}

log_error() {
    echo -e "${RED}[ERROR]${NC} $1" >&2
}

check_dependencies() {
    local missing=()

    if ! command -v prime &> /dev/null; then
        missing+=("prime")
    fi

    if ! command -v jq &> /dev/null; then
        missing+=("jq")
    fi

    if [ ${#missing[@]} -ne 0 ]; then
        log_error "Missing required dependencies: ${missing[*]}"
        log_info "Install prime CLI: pip install prime-cli"
        log_info "Install jq: apt-get install jq (or brew install jq on macOS)"
        exit 1
    fi
}

wait_for_pod_ready() {
    local pod_id="$1"
    local max_attempts=60
    local attempt=0

    log_info "Waiting for pod ${pod_id} to be ready..."

    while [ $attempt -lt $max_attempts ]; do
        local status_json
        status_json=$(prime pods status "$pod_id" --output json 2>/dev/null || echo "{}")

        local status
        status=$(echo "$status_json" | jq -r '.status // "UNKNOWN"')
        local ssh_connection
        ssh_connection=$(echo "$status_json" | jq -r '.ssh // ""')
        local installation_progress
        installation_progress=$(echo "$status_json" | jq -r '.installation_progress // 0')

        if [ "$status" = "ACTIVE" ] && [ -n "$ssh_connection" ] && [ "$ssh_connection" != "null" ]; then
            if [ "$installation_progress" = "100" ] || [ "$installation_progress" = "null" ]; then
                log_success "Pod is ready!"
                echo "$status_json"
                return 0
            fi
            log_info "Installation progress: ${installation_progress}%"
        else
            log_info "Pod status: ${status}, waiting..."
        fi

        attempt=$((attempt + 1))
        sleep 10
    done

    log_error "Timeout waiting for pod to be ready"
    return 1
}

get_ssh_connection() {
    local pod_id="$1"
    local status_json
    status_json=$(prime pods status "$pod_id" --output json 2>/dev/null)
    echo "$status_json" | jq -r '.ssh // ""'
}

# Generate the runner setup script
generate_runner_script() {
    local runner_url="$1"
    local runner_token="$2"
    local runner_name="$3"
    local runner_labels="$4"
    local runner_version="$5"
    local ephemeral="$6"

    local ephemeral_flag=""
    if [ "$ephemeral" = "true" ]; then
        ephemeral_flag="--ephemeral"
    fi

    cat << SCRIPT
#!/bin/bash
set -e

echo "=== Setting up GitHub Actions Runner ==="

# Install dependencies
apt-get update
apt-get install -y curl jq

# Create runner user and directory
useradd -m -s /bin/bash runner || true
mkdir -p /home/runner/actions-runner
cd /home/runner/actions-runner

# Download runner
RUNNER_VERSION="${runner_version}"
curl -o actions-runner-linux-x64-\${RUNNER_VERSION}.tar.gz -L "https://github.com/actions/runner/releases/download/v\${RUNNER_VERSION}/actions-runner-linux-x64-\${RUNNER_VERSION}.tar.gz"
tar xzf actions-runner-linux-x64-\${RUNNER_VERSION}.tar.gz

# Install dependencies
./bin/installdependencies.sh

# Configure runner
chown -R runner:runner /home/runner/actions-runner

sudo -u runner ./config.sh --url "${runner_url}" --token "${runner_token}" --name "${runner_name}" --labels "${runner_labels}" --unattended --replace ${ephemeral_flag}

echo "=== Starting runner ==="
sudo -u runner ./run.sh &

echo "=== Runner started successfully ==="
echo "Runner Name: ${runner_name}"
echo "Runner URL: ${runner_url}"
echo "Labels: ${runner_labels}"
SCRIPT
}

cmd_create() {
    local repo=""
    local org=""
    local token=""
    local name=""
    local gpu_type="$DEFAULT_GPU_TYPE"
    local gpu_count="$DEFAULT_GPU_COUNT"
    local disk_size="$DEFAULT_DISK_SIZE"
    local labels="$DEFAULT_LABELS"
    local runner_version="$DEFAULT_RUNNER_VERSION"
    local ephemeral="false"
    local no_wait="false"
    local team_id=""

    # Parse arguments
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --repo)
                repo="$2"
                shift 2
                ;;
            --org)
                org="$2"
                shift 2
                ;;
            --token)
                token="$2"
                shift 2
                ;;
            --name)
                name="$2"
                shift 2
                ;;
            --gpu-type)
                gpu_type="$2"
                shift 2
                ;;
            --gpu-count)
                gpu_count="$2"
                shift 2
                ;;
            --disk-size)
                disk_size="$2"
                shift 2
                ;;
            --labels)
                labels="$2"
                shift 2
                ;;
            --runner-version)
                runner_version="$2"
                shift 2
                ;;
            --ephemeral)
                ephemeral="true"
                shift
                ;;
            --no-wait)
                no_wait="true"
                shift
                ;;
            --team-id)
                team_id="$2"
                shift 2
                ;;
            *)
                log_error "Unknown option: $1"
                print_usage
                exit 1
                ;;
        esac
    done

    # Validate required arguments
    if [ -z "$token" ]; then
        log_error "Runner token is required (--token)"
        exit 1
    fi

    if [ -z "$repo" ] && [ -z "$org" ]; then
        log_error "Either --repo or --org is required"
        exit 1
    fi

    if [ -n "$repo" ] && [ -n "$org" ]; then
        log_error "Cannot specify both --repo and --org"
        exit 1
    fi

    # Determine runner URL
    local runner_url
    if [ -n "$repo" ]; then
        runner_url="https://github.com/${repo}"
    else
        runner_url="https://github.com/${org}"
    fi

    # Generate runner name if not provided
    if [ -z "$name" ]; then
        name="prime-runner-$(date +%s)"
    fi

    log_info "Creating GitHub Actions runner..."
    log_info "  URL: ${runner_url}"
    log_info "  Name: ${name}"
    log_info "  GPU: ${gpu_count}x ${gpu_type}"
    log_info "  Labels: ${labels}"
    log_info "  Ephemeral: ${ephemeral}"

    # Build prime pod create command
    local create_cmd="prime pods create"
    create_cmd+=" --gpu-type ${gpu_type}"
    create_cmd+=" --gpu-count ${gpu_count}"
    create_cmd+=" --disk-size ${disk_size}"
    create_cmd+=" --name ${name}"
    create_cmd+=" --yes"

    if [ -n "$team_id" ]; then
        create_cmd+=" --team-id ${team_id}"
    fi

    # Create the pod
    log_info "Creating pod with: ${create_cmd}"
    local create_output
    create_output=$(eval "$create_cmd" 2>&1)
    echo "$create_output"

    # Extract pod ID from output
    local pod_id
    pod_id=$(echo "$create_output" | grep -oP 'pod \K[a-zA-Z0-9-]+' | head -1)

    if [ -z "$pod_id" ]; then
        log_error "Failed to extract pod ID from output"
        exit 1
    fi

    log_success "Pod created: ${pod_id}"

    if [ "$no_wait" = "true" ]; then
        log_info "Skipping wait (--no-wait specified)"
        log_info "Pod ID: ${pod_id}"
        log_info "Check status with: prime pods status ${pod_id}"
        echo ""
        echo "Once the pod is ready, SSH in and run the following to configure the runner:"
        echo ""
        generate_runner_script "$runner_url" "$token" "$name" "$labels" "$runner_version" "$ephemeral"
        return 0
    fi

    # Wait for pod to be ready
    local status_json
    if ! status_json=$(wait_for_pod_ready "$pod_id"); then
        log_error "Pod failed to become ready"
        log_info "You can check the status with: prime pods status ${pod_id}"
        exit 1
    fi

    local ssh_connection
    ssh_connection=$(echo "$status_json" | jq -r '.ssh // ""')

    if [ -z "$ssh_connection" ] || [ "$ssh_connection" = "null" ]; then
        log_error "Could not get SSH connection string"
        exit 1
    fi

    log_info "SSH Connection: ${ssh_connection}"

    # Generate and execute runner setup script
    log_info "Setting up GitHub Actions runner on the pod..."

    local setup_script
    setup_script=$(generate_runner_script "$runner_url" "$token" "$name" "$labels" "$runner_version" "$ephemeral")

    # Parse SSH connection (format: ssh user@host -p port or user@host:port)
    local ssh_cmd
    if [[ "$ssh_connection" =~ ^ssh\ (.+)$ ]]; then
        ssh_cmd="$ssh_connection"
    else
        ssh_cmd="ssh $ssh_connection"
    fi

    log_info "Executing setup script on remote pod..."
    echo "$setup_script" | $ssh_cmd 'bash -s'

    log_success "GitHub Actions runner is now running!"
    echo ""
    echo "=========================================="
    echo "Runner Details:"
    echo "  Pod ID: ${pod_id}"
    echo "  Runner Name: ${name}"
    echo "  Runner URL: ${runner_url}"
    echo "  Labels: ${labels}"
    echo "  SSH: ${ssh_connection}"
    echo ""
    echo "Commands:"
    echo "  Check status:  prime pods status ${pod_id}"
    echo "  SSH to pod:    ${ssh_cmd}"
    echo "  Terminate:     $(basename "$0") terminate --pod-id ${pod_id}"
    echo "=========================================="
}

cmd_terminate() {
    local pod_id=""
    local yes="false"

    # Parse arguments
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --pod-id)
                pod_id="$2"
                shift 2
                ;;
            -y|--yes)
                yes="true"
                shift
                ;;
            *)
                log_error "Unknown option: $1"
                print_usage
                exit 1
                ;;
        esac
    done

    if [ -z "$pod_id" ]; then
        log_error "Pod ID is required (--pod-id)"
        exit 1
    fi

    log_info "Terminating pod: ${pod_id}"

    local terminate_cmd="prime pods terminate ${pod_id}"
    if [ "$yes" = "true" ]; then
        terminate_cmd+=" --yes"
    fi

    eval "$terminate_cmd"

    log_success "Pod terminated: ${pod_id}"
}

cmd_list() {
    local output="table"

    # Parse arguments
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --output)
                output="$2"
                shift 2
                ;;
            *)
                log_error "Unknown option: $1"
                print_usage
                exit 1
                ;;
        esac
    done

    prime pods list --output "$output"
}

# Main entry point
main() {
    if [ $# -eq 0 ]; then
        print_usage
        exit 1
    fi

    local command="$1"
    shift

    check_dependencies

    case "$command" in
        create)
            cmd_create "$@"
            ;;
        terminate)
            cmd_terminate "$@"
            ;;
        list)
            cmd_list "$@"
            ;;
        help|--help|-h)
            print_usage
            exit 0
            ;;
        *)
            log_error "Unknown command: $command"
            print_usage
            exit 1
            ;;
    esac
}

main "$@"
