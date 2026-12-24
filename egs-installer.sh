#!/bin/bash

# Define the script version
SCRIPT_VERSION="1.19.0"

# Check if the script is running in Bash
if [ -z "$BASH_VERSION" ]; then
    echo "❌ Error: This script must be run in a Bash shell."
    echo "Please run the script using: bash script_name.sh"
    exit 1
else
    echo "✅ Bash shell detected. Version: $BASH_VERSION"
fi

# Extract major and minor version numbers
BASH_MAJOR_VERSION=$(echo "$BASH_VERSION" | cut -d'.' -f1)
BASH_MINOR_VERSION=$(echo "$BASH_VERSION" | cut -d'.' -f2)

# Check if Bash version is at least 5.0.0
if [ "$BASH_MAJOR_VERSION" -lt 5 ] || { [ "$BASH_MAJOR_VERSION" -eq 5 ] && [ "$BASH_MINOR_VERSION" -lt 0 ]; }; then
    echo "❌ Error: Bash version 5.0.0 or higher is required."
    echo "You are using Bash $BASH_VERSION"
    echo "Please install a newer version of Bash."
    exit 1
else
    echo "✅ Bash version is sufficient: $BASH_VERSION"
fi

# Specify the output file
output_file="egs-installer-output.log"
exec > >(tee -a "$output_file") 2>&1

echo "=====================================EGS Installer Script execution started at: $(date)===================================" >> "$output_file"

# Exit immediately if a command exits with a non-zero status
set -e

# Each cluster connectivity check is a single request (GET /version) that gives up after this long,
# so a cluster that does not answer is reported after about 10 seconds instead of the check
# waiting forever. Set EGS_CONNECT_TIMEOUT (for example 30s) for slow links.
EGS_CONNECT_TIMEOUT="${EGS_CONNECT_TIMEOUT:-10s}"

# ── One run at a time per cluster ───────────────────────────────────────────────────────────
# Two runs on the same cluster break each other (Helm: "another operation is in progress"), and
# two runs in the same directory overwrite each other's files. So before it changes anything, a
# run takes a lock for each cluster it works on (by the API server URL in the kubeconfig) and one
# for its directory: a symbolic link in EGS_LOCK_DIR (default ${TMPDIR:-/tmp}) whose target is the
# PID of the run, created in one step. Runs on other clusters from other directories go ahead.
# install-egs.sh takes the locks, and the scripts it starts share them.
EGS_LOCK_DIR="${EGS_LOCK_DIR:-${TMPDIR:-/tmp}}"
EGS_LOCKS_HELD=()

egs_pid_running() {
    kill -0 "$1" 2>/dev/null || [ -d "/proc/$1" ]
}

# Prints the lock key of the cluster a context points at, "cluster <API server URL>", read from
# the kubeconfig without a request to the cluster. An empty kubeconfig or context means kubectl's
# default. Prints nothing when the context is not there.
egs_cluster_lock_key() {
    local args=() server
    if [ -n "$1" ]; then
        args+=(--kubeconfig "$1")
    fi
    if [ -n "$2" ]; then
        args+=(--context "$2")
    fi
    server=$(kubectl config view "${args[@]}" --minify -o jsonpath='{.clusters[0].cluster.server}' 2>/dev/null) || true
    if [ -n "$server" ]; then
        echo "cluster $server"
    fi
}

# Prints the lock file of a key.
egs_lock_path() {
    local name
    name=$(printf '%s' "$1" | tr -c 'A-Za-z0-9.-' '_')
    if [ "${#name}" -gt 120 ]; then
        name="${name:0:100}_$(printf '%s' "$1" | cksum | cut -d' ' -f1)"
    fi
    echo "$EGS_LOCK_DIR/egs-$name.lock"
}

# Takes the lock of each key given ("cluster <URL>", "directory <path>", "kubeconfig <path>"), or
# stops the run when another run holds one. A lock held by the install-egs.sh run that started
# this script is shared with it.
egs_lock_acquire() {
    local key file holder taken command_line
    while IFS= read -r key; do
        [ -n "$key" ] || continue
        file=$(egs_lock_path "$key")
        holder=$(readlink "$file" 2>/dev/null || true)
        if [ "$holder" = "$$" ] ||
            { [ -n "$holder" ] && [ "$holder" = "${EGS_LOCK_HOLDER:-}" ] && egs_pid_running "$holder"; }; then
            continue
        fi
        taken="false"
        for _ in 1 2; do
            if ln -s "$$" "$file" 2>/dev/null; then
                EGS_LOCKS_HELD+=("$file")
                taken="true"
                break
            fi
            holder=$(readlink "$file" 2>/dev/null || true)
            if [ -n "$holder" ] && egs_pid_running "$holder"; then
                command_line=$(ps -p "$holder" -o args= 2>/dev/null | cut -c1-100) || true
                echo "❌ Another EGS run is using $key (PID $holder${command_line:+: $command_line})."
                case "$key" in
                cluster*) echo "   Two runs on the same cluster break each other." ;;
                directory*) echo "   Two runs in the same directory overwrite each other's files." ;;
                kubeconfig*) echo "   install-egs.sh switches the current context of this kubeconfig while it runs." ;;
                esac
                echo "   Wait for it to finish, then run this again. If no EGS run is going on, remove the lock: rm $file"
                exit 1
            fi
            # The run that took the lock ended without removing it.
            echo "ℹ️  Removing a lock left by an earlier run (PID ${holder:-unknown}): $file"
            rm -f "$file" 2>/dev/null || true
        done
        if [ "$taken" != "true" ]; then
            echo "❌ Could not take the lock $file. If no EGS run is going on, remove it and run again."
            exit 1
        fi
    done < <(printf '%s\n' "$@" | sort -u)
    if [ -z "${EGS_LOCK_HOLDER:-}" ] || ! egs_pid_running "$EGS_LOCK_HOLDER"; then
        export EGS_LOCK_HOLDER="$$"
    fi
}

# shellcheck disable=SC2329 # called from the EXIT trap
egs_lock_release() {
    local file
    for file in "${EGS_LOCKS_HELD[@]}"; do
        if [ "$(readlink "$file" 2>/dev/null)" = "$$" ]; then
            rm -f "$file" 2>/dev/null || true
        fi
    done
    EGS_LOCKS_HELD=()
}

# Print introductory statement
echo "========================================="
echo "           EGS Installer Script          "
echo "========================================="
echo ""


# Function to show a waiting indicator with a timeout
wait_with_dots() {
    local duration=${1:-30}
    local message="$2"
    echo -n "$message"
    trap "exit" INT
    for ((i = 0; i < $duration; i++)); do
        echo -n "."
        sleep 1
    done
    echo ""
    trap - INT
}

prerequisite_check() {
    echo "🚀 Starting prerequisite check..."
    echo "Checking prerequisites..."
    local prerequisites_met=true

    # Minimum required versions
    local MIN_YQ_VERSION="4.44.2"
    local MIN_HELM_VERSION="3.15.0"
    local MIN_JQ_VERSION="1.6"
    local MIN_KUBECTL_VERSION="1.23.6"

    # Check yq
    if ! command -v yq &>/dev/null; then
        echo -e "\n❌ Error: yq is not installed or not available in PATH."
        prerequisites_met=false
    else
        echo "✔️ yq is installed."
        installed_version=$(yq --version | awk '{print $NF}')
        if [[ $(echo -e "$MIN_YQ_VERSION\n$installed_version" | sort -V | head -n1) != "$MIN_YQ_VERSION" ]]; then
            echo -e "\n❌ Error: yq version $installed_version is below the minimum required version $MIN_YQ_VERSION."
            prerequisites_met=false
        else
            echo "✔️ yq version $installed_version meets or exceeds the requirement."
        fi
    fi

    # Check helm
    if ! command -v helm &>/dev/null; then
        echo -e "\n❌ Error: helm is not installed or not available in PATH."
        prerequisites_met=false
    else
        echo "✔️ helm is installed."
        installed_version=$(helm version --short | grep -oE 'v[0-9]+\.[0-9]+\.[0-9]+' | tr -d 'v')
        if [[ $(echo -e "$MIN_HELM_VERSION\n$installed_version" | sort -V | head -n1) != "$MIN_HELM_VERSION" ]]; then
            echo -e "\n❌ Error: helm version $installed_version is below the minimum required version $MIN_HELM_VERSION."
            prerequisites_met=false
        else
            echo "✔️ helm version $installed_version meets or exceeds the requirement."
        fi
    fi

    # Check jq
    if ! command -v jq &>/dev/null; then
        echo -e "\n❌ Error: jq is not installed or not available in PATH."
        prerequisites_met=false
    else
        echo "✔️ jq is installed."
        installed_version=$(jq --version | grep -oE '[0-9]+\.[0-9]+(\.[0-9]+)?')
        if [[ $(echo -e "$MIN_JQ_VERSION\n$installed_version" | sort -V | head -n1) != "$MIN_JQ_VERSION" ]]; then
            echo -e "\n❌ Error: jq version $installed_version is below the minimum required version $MIN_JQ_VERSION."
            prerequisites_met=false
        else
            echo "✔️ jq version $installed_version meets or exceeds the requirement."
        fi
    fi

    # Check kubectl
    if ! command -v kubectl &>/dev/null; then
        echo -e "\n❌ Error: kubectl is not installed or not available in PATH."
        prerequisites_met=false
    else
        echo "✔️ kubectl is installed."
        installed_version=$(kubectl version --client --output=json | jq -r .clientVersion.gitVersion | tr -d 'v')
        if [[ $(echo -e "$MIN_KUBECTL_VERSION\n$installed_version" | sort -V | head -n1) != "$MIN_KUBECTL_VERSION" ]]; then
            echo -e "\n❌ Error: kubectl version $installed_version is below the minimum required version $MIN_KUBECTL_VERSION."
            prerequisites_met=false
        else
            echo "✔️ kubectl version $installed_version meets or exceeds the requirement."
        fi
    fi

    if [ "$prerequisites_met" = false ]; then
        echo "❌ Please install the missing prerequisites or update to the required versions and try again."
        exit 1
    fi

    echo "✔️ All prerequisites are met."
    echo "✔️ Prerequisite check complete."
    echo ""
}

# Function to check if a context exists in the kubeconfig
context_exists_in_kubeconfig() {
    local kubeconfig="$1"
    local kubecontext="$2"

    # Print the input values (redirected to stderr)
    echo "🔧 context_exists_in_kubeconfig:" >&2
    echo "  🗂️  Kubeconfig: $kubeconfig" >&2
    echo "  🌐 Kubecontext: $kubecontext" >&2

    kubectl config --kubeconfig="$kubeconfig" get-contexts -o name | grep -qw "$kubecontext"
}

# Function to retrieve the API server URL for the provided kubeconfig and context
get_api_server_url() {
    local kubeconfig="$1"
    local kubecontext="$2"

    # Print the input values (redirected to stderr)
    echo "🔧 get_api_server_url:" >&2
    echo "  🗂️  Kubeconfig: $kubeconfig" >&2
    echo "  🌐 Kubecontext: $kubecontext" >&2

    kubectl config --kubeconfig="$kubeconfig" view -o jsonpath="{.clusters[?(@.name == \"$(kubectl config --kubeconfig="$kubeconfig" view -o jsonpath="{.contexts[?(@.name == \"$kubecontext\")].context.cluster}")\")].cluster.server}"
}

get_lb_external_ip() {
    local kubeconfig="$1"
    local kubecontext="$2"
    local namespace="$3"
    local service_name="$4"

    # Print the input values (redirected to stderr)
    echo "🔧 get_lb_external_ip:" >&2
    echo "  🗂️  Kubeconfig: $kubeconfig" >&2
    echo "  🌐 Kubecontext: $kubecontext" >&2
    echo "  📦 Namespace: $namespace" >&2
    echo "  🛠️  Service: $service_name" >&2

    service_type=$(kubectl --kubeconfig "$kubeconfig" --context "$kubecontext" get svc -n "$namespace" "$service_name" -o jsonpath='{.spec.type}')

    if [ "$service_type" = "LoadBalancer" ]; then
        # Try to get IP first
        ip=$(kubectl --kubeconfig "$kubeconfig" --context "$kubecontext" get svc -n "$namespace" "$service_name" -o jsonpath='{.status.loadBalancer.ingress[0].ip}')
        
        # If IP is empty, try to get hostname (common for AWS ELB)
        if [ -z "$ip" ]; then
            ip=$(kubectl --kubeconfig "$kubeconfig" --context "$kubecontext" get svc -n "$namespace" "$service_name" -o jsonpath='{.status.loadBalancer.ingress[0].hostname}')
        fi
        
        # Check if we got either IP or hostname
        if [ -z "$ip" ]; then
            echo "Error: LoadBalancer has no external IP or hostname assigned yet" >&2
            return 1
        fi
        
        echo "$ip"
    elif [ "$service_type" = "NodePort" ]; then
        node_port=$(kubectl --kubeconfig "$kubeconfig" --context "$kubecontext" get svc -n "$namespace" "$service_name" -o jsonpath='{.spec.ports[0].nodePort}')
        
        # Try to get ExternalIP first (IPv4 only)
        node_ip=$(kubectl --kubeconfig "$kubeconfig" --context "$kubecontext" get nodes -o json | jq -r '.items[0].status.addresses[] | select(.type=="ExternalIP") | .address' | grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' | head -n 1)
        
        # If ExternalIP is empty, fall back to InternalIP (IPv4 only)
        if [ -z "$node_ip" ]; then
            node_ip=$(kubectl --kubeconfig "$kubeconfig" --context "$kubecontext" get nodes -o json | jq -r '.items[0].status.addresses[] | select(.type=="InternalIP") | .address' | grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' | head -n 1)
        fi
        
        echo "$node_ip:$node_port"
    elif [ "$service_type" = "ClusterIP" ]; then
        cluster_ip=$(kubectl --kubeconfig "$kubeconfig" --context "$kubecontext" get svc -n "$namespace" "$service_name" -o jsonpath='{.spec.clusterIP}')
        service_port=$(kubectl --kubeconfig "$kubeconfig" --context "$kubecontext" get svc -n "$namespace" "$service_name" -o jsonpath='{.spec.ports[0].port}')
        echo "$cluster_ip:$service_port"
    else
        echo "Unknown service type: $service_type" >&2
        return 1
    fi
}

kubeaccess_precheck() {
    local component_name="$1"
    local use_global_config="$2"
    local global_kubeconfig="$3"
    local global_kubecontext="$4"
    local component_kubeconfig="$5"
    local component_kubecontext="$6"
    local verbose="${7:-true}"
    local dry_run="${8:-false}"

    local kubeaccess_kubeconfig=""
    local kubeaccess_context=""

    # Treat "null" as an empty value
    if [ "$component_kubecontext" = "null" ]; then
        component_kubecontext=""
    fi
    if [ "$component_kubeconfig" = "null" ]; then
        component_kubeconfig=""
    fi

    if [ "$verbose" = "true" ]; then
        echo "🚀 Starting precheck for deployment of component: $component_name" >&2
        echo "🔧 Initial Variables:" >&2
        echo "  🗂️  component_kubeconfig=${component_kubeconfig:-"(not provided)"}" >&2
        echo "  🌐 component_kubecontext=${component_kubecontext:-"(not provided)"}" >&2
        echo "  🌐 use_global_config=$use_global_config" >&2
        echo "  🗂️  global_kubeconfig=$global_kubeconfig" >&2
        echo "  🌐 global_kubecontext=$global_kubecontext" >&2
        echo "-----------------------------------------" >&2
    fi

    # Priority is given to component-specific settings
    if [ -n "$component_kubeconfig" ] && [ -n "$component_kubecontext" ]; then
        if context_exists_in_kubeconfig "$component_kubeconfig" "$component_kubecontext"; then
            kubeaccess_kubeconfig="$component_kubeconfig"
            kubeaccess_context="$component_kubecontext"
            echo "✅ Component level config is used for deployment of $component_name." >&2
            api_server_url=$(get_api_server_url "$kubeaccess_kubeconfig" "$kubeaccess_context")
            echo "🌐 API Server URL for context '$kubeaccess_context': $api_server_url" >&2
        else
            echo "❌ Error: Component kubecontext '$component_kubecontext' not found in the specified component kubeconfig." >&2
            exit 1
        fi
    elif [ -z "$component_kubeconfig" ] && [ -n "$component_kubecontext" ]; then
        # Use global config with component context
        if context_exists_in_kubeconfig "$global_kubeconfig" "$component_kubecontext"; then
            kubeaccess_kubeconfig="$global_kubeconfig"
            kubeaccess_context="$component_kubecontext"
            echo "ℹ️  Component kubeconfig is empty, using global kubeconfig with component context for deployment of $component_name." >&2
            api_server_url=$(get_api_server_url "$kubeaccess_kubeconfig" "$kubeaccess_context")
            echo "🌐 API Server URL for context '$kubeaccess_context': $api_server_url" >&2
        else
            echo "❌ Error: Component kubecontext '$component_kubecontext' not found in global kubeconfig." >&2
            exit 1
        fi
    elif [ "$use_global_config" = "true" ]; then
        # Fallback to global config and context if component-specific config is not provided
        if [ -n "$global_kubeconfig" ] && [ -n "$global_kubecontext" ]; then
            if context_exists_in_kubeconfig "$global_kubeconfig" "$global_kubecontext"; then
                kubeaccess_kubeconfig="$global_kubeconfig"
                kubeaccess_context="$global_kubecontext"
                echo "ℹ️  Falling back to global config for deployment of $component_name." >&2
                api_server_url=$(get_api_server_url "$kubeaccess_kubeconfig" "$kubeaccess_context")
                echo "🌐 API Server URL for context '$kubeaccess_context': $api_server_url" >&2
            else
                echo "❌ Error: Global kubecontext '$global_kubecontext' not found in the specified global kubeconfig." >&2
                exit 1
            fi
        else
            echo "❌ Error: Global kubeconfig or kubecontext is not defined correctly." >&2
            exit 1
        fi
    else
        echo "❌ Error: Component and global configurations are either not provided or invalid." >&2
        exit 1
    fi

    if [ "$dry_run" = "false" ]; then
        echo "$kubeaccess_kubeconfig $kubeaccess_context"
    fi
}

# Function to validate if a given kubecontext is valid
validate_kubecontext() {
    local kubeconfig_path=$1
    local kubecontext=$2

    # Print the input variables (redirected to stderr)
    echo "🔧 validate_kubecontext - Input Variables:" >&2
    echo "  🗂️  Kubeconfig Path: $kubeconfig_path" >&2
    echo "  🌐 Kubecontext: $kubecontext" >&2

    # Check if the context exists in the kubeconfig file
    if ! kubectl config get-contexts --kubeconfig "$kubeconfig_path" -o name | grep -q "^$kubecontext$"; then
        echo "❌ Error: Kubecontext '$kubecontext' does not exist in the kubeconfig file '$kubeconfig_path'." >&2
        exit 1
    fi

    # Try to use the context to connect to the cluster
    echo "🔌 Connecting to the cluster of context '$kubecontext' (gives up after $EGS_CONNECT_TIMEOUT if it does not answer)..." >&2
    local cluster_info
    # "if !" keeps set -e from ending the run before the error is printed.
    if ! cluster_info=$(kubectl get --raw /version --kubeconfig "$kubeconfig_path" --context "$kubecontext" --request-timeout="$EGS_CONNECT_TIMEOUT" 2>&1); then
        echo "❌ Error: Kubecontext '$kubecontext' is invalid or cannot connect to the cluster." >&2
        echo "Details: $cluster_info" >&2
        exit 1
    fi

    # Print the successful validation message (redirected to stderr)
    echo "✔️ Kubecontext '$kubecontext' is valid and can connect to the cluster." >&2

    # Return success without using echo in stdout
    return 0
}

# Kubeslice pre-checks function with context validation
kubeslice_pre_check() {
    echo "🚀 Starting Kubeslice pre-checks..."

    # Validate access to the kubeslice-controller cluster if installation is not skipped
    if [[ "$ENABLE_INSTALL_CONTROLLER" == "true" && "$KUBESLICE_CONTROLLER_SKIP_INSTALLATION" == "false" ]]; then

        # Print the input values to kubeaccess_precheck
        echo "🔧 Input Values to kubeaccess_precheck:"
        echo "  📛 Component Name: kubeslice-controller"
        echo "  🌐 Use Global Kubeconfig: $KUBESLICE_CONTROLLER_USE_GLOBAL_KUBECONFIG"
        echo "  🗂️  Global Kubeconfig: $GLOBAL_KUBECONFIG"
        echo "  🌐 Global Kubecontext: $GLOBAL_KUBECONTEXT"
        echo "  🗂️  Component Kubeconfig: $KUBESLICE_CONTROLLER_KUBECONFIG"
        echo "  🌐 Component Kubecontext: $KUBESLICE_CONTROLLER_KUBECONTEXT"
        echo "-----------------------------------------"

        # Using the kubeaccess_precheck function to determine kubeconfig and kubecontext
        read -r kubeconfig_path kubecontext < <(kubeaccess_precheck \
            "kubeslice-controller" \
            "$KUBESLICE_CONTROLLER_USE_GLOBAL_KUBECONFIG" \
            "$GLOBAL_KUBECONFIG" \
            "$GLOBAL_KUBECONTEXT" \
            "$KUBESLICE_CONTROLLER_KUBECONFIG" \
            "$KUBESLICE_CONTROLLER_KUBECONTEXT")

        # Print the return values with icons
        echo "🔧 Return Values from kubeaccess_precheck:"
        echo "  🗂️  kubeconfig_path=$kubeconfig_path"
        echo "  🌐 kubecontext=$kubecontext"

        # Validate the kubecontext if both kubeconfig_path and kubecontext are set and not null
        if [[ -n "$kubeconfig_path" && "$kubeconfig_path" != "null" && -n "$kubecontext" && "$kubecontext" != "null" ]]; then
            echo "🔍 Validating Kubecontext:"
            echo "  🗂️  Kubeconfig Path: $kubeconfig_path"
            echo "  🌐 Kubecontext: $kubecontext"

            validate_kubecontext "$kubeconfig_path" "$kubecontext"
        else
            echo "⚠️ Warning: Either kubeconfig_path or kubecontext is not set or is null."
            echo "  🗂️  Kubeconfig Path: $kubeconfig_path"
            echo "  🌐 Kubecontext: $kubecontext"
            exit 1
        fi

        # Prepare the context argument if the context is available
        local context_arg=""
        if [[ -n "$kubecontext" && "$kubecontext" != "null" ]]; then
            context_arg="--context $kubecontext"
        fi

        echo "-----------------------------------------"
        echo "🔍 Validating access to the kubeslice-controller cluster using kubeconfig '$kubeconfig_path'..."
        echo "🔧 Variables:"
        echo "  ENABLE_INSTALL_CONTROLLER=$ENABLE_INSTALL_CONTROLLER"
        echo "  KUBESLICE_CONTROLLER_SKIP_INSTALLATION=$KUBESLICE_CONTROLLER_SKIP_INSTALLATION"
        echo "  kubeconfig_path=$kubeconfig_path"
        echo "  kubecontext=$kubecontext"
        echo "  KUBESLICE_CONTROLLER_USE_GLOBAL_KUBECONFIG=$KUBESLICE_CONTROLLER_USE_GLOBAL_KUBECONFIG"
        echo "  GLOBAL_KUBECONFIG=$GLOBAL_KUBECONFIG"
        echo "  GLOBAL_KUBECONTEXT=$GLOBAL_KUBECONTEXT"
        echo "  context_arg=$context_arg"
        echo "-----------------------------------------"

        # "if !" keeps set -e from ending the run before the error is printed.
        if ! cluster_info=$(kubectl get --raw /version --kubeconfig "$kubeconfig_path" $context_arg --request-timeout="$EGS_CONNECT_TIMEOUT" 2>&1); then
            echo "❌ Error: Unable to access the kubeslice-controller cluster using kubeconfig '$kubeconfig_path'."
            echo "Details: $cluster_info"
            exit 1
        fi

        controller_cluster_endpoint=$(get_api_server_url "$kubeconfig_path" "$kubecontext")

        echo "✔️  Successfully accessed kubeslice-controller cluster. Kubernetes endpoint: $controller_cluster_endpoint"
        echo "-----------------------------------------"
    else
        echo "⏩ Skipping kubeslice-controller cluster validation as installation is skipped or not enabled."
    fi
    # Validate access to the kubeslice-ui cluster if installation is not skipped
    if [[ "$ENABLE_INSTALL_UI" == "true" && "$KUBESLICE_UI_SKIP_INSTALLATION" == "false" ]]; then

        # Print the input variables
        echo "🔧 kubeaccess_precheck - Input Variables:"
        echo "  📛 Component Name: kubeslice-ui"
        echo "  🌐 Use Global Kubeconfig: $KUBESLICE_UI_USE_GLOBAL_KUBECONFIG"
        echo "  🗂️  Global Kubeconfig: $GLOBAL_KUBECONFIG"
        echo "  🌐 Global Kubecontext: $GLOBAL_KUBECONTEXT"
        echo "  🗂️  Component Kubeconfig: $KUBESLICE_UI_KUBECONFIG"
        echo "  🌐 Component Kubecontext: $KUBESLICE_UI_KUBECONTEXT"
        echo "-----------------------------------------"

        # Using the kubeaccess_precheck function to determine kubeconfig and kubecontext
        read -r kubeconfig_path kubecontext < <(kubeaccess_precheck \
            "kubeslice-ui" \
            "$KUBESLICE_UI_USE_GLOBAL_KUBECONFIG" \
            "$GLOBAL_KUBECONFIG" \
            "$GLOBAL_KUBECONTEXT" \
            "$KUBESLICE_UI_KUBECONFIG" \
            "$KUBESLICE_UI_KUBECONTEXT")

        # Print the output variables
        echo "🔧 kubeaccess_precheck - Output Variables:"
        echo "  🗂️  Kubeconfig Path: $kubeconfig_path"
        echo "  🌐 Kubecontext: $kubecontext"
        echo "-----------------------------------------"

        # Validate the kubecontext if both kubeconfig_path and kubecontext are set and not null
        if [[ -n "$kubeconfig_path" && "$kubeconfig_path" != "null" && -n "$kubecontext" && "$kubecontext" != "null" ]]; then
            echo "🔍 Validating Kubecontext:"
            echo "  🗂️   Kubeconfig Path: $kubeconfig_path"
            echo "  🌐 Kubecontext: $kubecontext"

            validate_kubecontext "$kubeconfig_path" "$kubecontext"
        else
            echo "⚠️ Warning: Either kubeconfig_path or kubecontext is not set or is null."
            echo "  🗂️   Kubeconfig Path: $kubeconfig_path"
            echo "  🌐 Kubecontext: $kubecontext"
            exit 1
        fi

        # Prepare the context argument if the context is available
        local context_arg=""
        if [[ -n "$kubecontext" && "$kubecontext" != "null" ]]; then
            context_arg="--context $kubecontext"
        fi
        echo "-----------------------------------------"
        echo "🔍 Validating access to the kubeslice-ui cluster using kubeconfig '$kubeconfig_path'..."
        echo "🔧 Variables:"
        echo "  ENABLE_INSTALL_UI=$ENABLE_INSTALL_UI"
        echo "  KUBESLICE_UI_SKIP_INSTALLATION=$KUBESLICE_UI_SKIP_INSTALLATION"
        echo "  kubeconfig_path=$kubeconfig_path"
        echo "  kubecontext=$kubecontext"
        echo "  KUBESLICE_UI_USE_GLOBAL_KUBECONFIG=$KUBESLICE_UI_USE_GLOBAL_KUBECONFIG"
        echo "  GLOBAL_KUBECONFIG=$GLOBAL_KUBECONFIG"
        echo "  GLOBAL_KUBECONTEXT=$GLOBAL_KUBECONTEXT"
        echo "-----------------------------------------"

        # "if !" keeps set -e from ending the run before the error is printed.
        if ! cluster_info=$(kubectl get --raw /version --kubeconfig "$kubeconfig_path" $context_arg --request-timeout="$EGS_CONNECT_TIMEOUT" 2>&1); then
            echo "❌ Error: Unable to access the kubeslice-ui cluster using kubeconfig '$kubeconfig_path'."
            echo "Details: $cluster_info"
            exit 1
        fi

        ui_cluster_endpoint=$(get_api_server_url "$kubeconfig_path" "$kubecontext")

        echo "✔️  Successfully accessed kubeslice-ui cluster. Kubernetes endpoint: $ui_cluster_endpoint"
        echo "-----------------------------------------"
    else
        echo "⏩ Skipping kubeslice-ui cluster validation as installation is skipped or not enabled."
    fi

    # Iterate through each worker configuration and validate access if installation is not skipped
    for worker in "${KUBESLICE_WORKERS[@]}"; do
        IFS="|" read -r worker_name skip_installation use_global_kubeconfig kubeconfig kubecontext namespace release_name chart_name repo_url username password values_file inline_values image_pull_secret_repo image_pull_secret_username image_pull_secret_password image_pull_secret_email helm_flags verify_install verify_install_timeout skip_on_verify_fail <<<"$worker"

        if [[ "$skip_installation" == "false" ]]; then
            # Print the input variables for the kubeaccess_precheck function
            echo "🔧 Input Variables for kubeaccess_precheck:"
            echo "  📛 Component Name: $worker_name"
            echo "  🌐 Use Global Kubeconfig: $use_global_kubeconfig"
            echo "  🗂️  Global Kubeconfig: $GLOBAL_KUBECONFIG"
            echo "  🌐 Global Kubecontext: $GLOBAL_KUBECONTEXT"
            echo "  🗂️  Component Kubeconfig: $kubeconfig"
            echo "  🌐 Component Kubecontext: $kubecontext"
            echo "-----------------------------------------"

            # Print input variables before calling kubeaccess_precheck
            echo "🔧 kubeaccess_precheck - Input Variables:"
            echo "  📛 Worker Name: $worker_name"
            echo "  🌐 Use Global Kubeconfig: $use_global_kubeconfig"
            echo "  🗂️  Global Kubeconfig: $GLOBAL_KUBECONFIG"
            echo "  🌐 Global Kubecontext: $GLOBAL_KUBECONTEXT"
            echo "  🗂️  Component Kubeconfig: $kubeconfig"
            echo "  🌐 Component Kubecontext: $kubecontext"
            echo "-----------------------------------------"

            # Call the kubeaccess_precheck function and capture output
            read -r kubeconfig_path kubecontext < <(kubeaccess_precheck \
                "$worker_name" \
                "$use_global_kubeconfig" \
                "$GLOBAL_KUBECONFIG" \
                "$GLOBAL_KUBECONTEXT" \
                "$kubeconfig" \
                "$kubecontext")

            # Print output variables after calling kubeaccess_precheck
            echo "🔧 kubeaccess_precheck - Output Variables:"
            echo "  🗂️  Kubeconfig Path: $kubeconfig_path"
            echo "  🌐 Kubecontext: $kubecontext"
            echo "-----------------------------------------"

            # Validate the kubecontext if both kubeconfig_path and kubecontext are set and not null
            if [[ -n "$kubeconfig_path" && "$kubeconfig_path" != "null" && -n "$kubecontext" && "$kubecontext" != "null" ]]; then
                echo "🔍 Validating Kubecontext:"
                echo "  🗂️   Kubeconfig Path: $kubeconfig_path"
                echo "  🌐 Kubecontext: $kubecontext"

                validate_kubecontext "$kubeconfig_path" "$kubecontext"
            else
                echo "⚠️ Warning: Either kubeconfig_path or kubecontext is not set or is null."
                echo "  🗂️   Kubeconfig Path: $kubeconfig_path"
                echo "  🌐 Kubecontext: $kubecontext"
                exit 1
            fi

            # Prepare the context argument if the context is available
            local context_arg=""
            if [[ -n "$kubecontext" && "$kubecontext" != "null" ]]; then
                context_arg="--context $kubecontext"
            fi

            echo "-----------------------------------------"
            echo "🔍 Validating access to the worker cluster '$worker_name' using kubeconfig '$kubeconfig_path'..."
            echo "🔧 Variables:"
            echo "  worker_name=$worker_name"
            echo "  skip_installation=$skip_installation"
            echo "  use_global_kubeconfig=$use_global_kubeconfig"
            echo "  kubeconfig=$kubeconfig_path"
            echo "  kubecontext=$kubecontext"
            echo "  context_arg=$context_arg"
            echo "  namespace=$namespace"
            echo "  release_name=$release_name"
            echo "  chart_name=$chart_name"
            echo "  repo_url=$repo_url"
            echo "  username=$username"
            echo "  password=$password"
            echo "-----------------------------------------"

            # "if !" keeps set -e from ending the run before the error is printed.
            if ! cluster_info=$(kubectl get --raw /version --kubeconfig "$kubeconfig_path" $context_arg --request-timeout="$EGS_CONNECT_TIMEOUT" 2>&1); then
                echo "❌ Error: Unable to access the worker cluster '$worker_name' using kubeconfig '$kubeconfig_path'."
                echo "Details: $cluster_info"
                exit 1
            fi

            worker_cluster_endpoint=$(get_api_server_url "$kubeconfig_path" "$kubecontext")
            echo "✔️  Successfully accessed worker cluster '$worker_name'. Kubernetes endpoint: $worker_cluster_endpoint"

            # Check for nodes labeled with 'kubeslice.io/node-type=gateway'
            echo "🔍 Checking for nodes labeled 'kubeslice.io/node-type=gateway' in worker cluster '$worker_name'..."
            gateway_node_count=$(kubectl get nodes --kubeconfig $kubeconfig_path $context_arg -l kubeslice.io/node-type=gateway --no-headers | wc -l)

            if [ "$gateway_node_count" -lt 1 ]; then
                if [ "$ADD_NODE_LABEL" = "true" ]; then
                    echo "⚠️  No nodes labeled with 'kubeslice.io/node-type=gateway' found. Attempting to label nodes..."

                    # Attempt to label nodes with external IPs first
                    nodes_with_external_ips=$(kubectl get nodes --kubeconfig $kubeconfig_path $context_arg -o jsonpath='{range .items[*]}{@.metadata.name} {@.status.addresses[?(@.type=="ExternalIP")].address}{"\n"}{end}' | grep -v '^\s*$' | awk '{print $1}' | head -n 2)

                    if [ -n "$nodes_with_external_ips" ]; then
                        echo "✔️  Nodes with external IPs found: $nodes_with_external_ips"
                        nodes_to_label=$nodes_with_external_ips
                    else
                        echo "⚠️  No nodes with external IPs found. Falling back to any available nodes."
                        nodes_to_label=$(kubectl get nodes --kubeconfig $kubeconfig_path $context_arg --no-headers | awk '{print $1}' | head -n 2)
                    fi

                    if [ -z "$nodes_to_label" ]; then
                        echo "❌ Error: No nodes available to label."
                        exit 1
                    fi

                    for node in $nodes_to_label; do
                        echo "🔧 Labeling node '$node' with 'kubeslice.io/node-type=gateway'..."
                        kubectl label node "$node" kubeslice.io/node-type=gateway --kubeconfig $kubeconfig_path $context_arg --overwrite
                    done
                    echo "✔️  Nodes labeled successfully."
                else
                    echo "❌ Error: ADD_NODE_LABEL is not enabled, and no nodes are labeled with 'kubeslice.io/node-type=gateway'."
                    exit 1
                fi
            else
                echo "✔️  Worker cluster '$worker_name' has at least one node labeled with 'kubeslice.io/node-type=gateway'."
            fi
            echo "-----------------------------------------"
        else
            echo "⏩ Skipping validation for worker cluster '$worker_name' as installation is skipped."
        fi
    done

    echo "✔️ Kubeslice pre-checks completed successfully."
    echo ""
}

validate_paths() {
    echo "🚀 Validating paths..."
    local error_found=false

    # Check BASE_PATH
    if [ ! -d "$BASE_PATH" ]; then
        echo "❌ Error: BASE_PATH '$BASE_PATH' does not exist or is not a directory."
        error_found=true
    fi

    # Check GLOBAL_KUBECONFIG
    if [ ! -f "$GLOBAL_KUBECONFIG" ]; then
        echo "⚠️  GLOBAL_KUBECONFIG '$GLOBAL_KUBECONFIG' does not exist or is not a file."
    fi

    # Check GLOBAL_KUBECONTEXT
    if [ ! -f "$GLOBAL_KUBECONTEXT" ]; then
        echo "⚠️  GLOBAL_KUBECONTEXT '$GLOBAL_KUBECONTEXT' does not exist or is not a file."
    fi

    # Check KUBESLICE_CONTROLLER_KUBECONFIG if controller installation is enabled and global config is not being used
    if [ "$ENABLE_INSTALL_CONTROLLER" = "true" ] && [ "$KUBESLICE_CONTROLLER_USE_GLOBAL_KUBECONFIG" != "true" ]; then
        if [ -z "$KUBESLICE_CONTROLLER_KUBECONFIG" ] || [ "$KUBESLICE_CONTROLLER_KUBECONFIG" = "null" ] || [ ! -f "$KUBESLICE_CONTROLLER_KUBECONFIG" ]; then
            echo "❌ Error: KUBESLICE_CONTROLLER_KUBECONFIG '$KUBESLICE_CONTROLLER_KUBECONFIG' does not exist or is not a file."
            error_found=true
        fi

        if [ -z "$KUBESLICE_CONTROLLER_KUBECONTEXT" ] || [ "$KUBESLICE_CONTROLLER_KUBECONTEXT" = "null" ]; then
            echo "❌ Error: KUBESLICE_CONTROLLER_KUBECONTEXT is not defined."
            error_found=true
        fi
    fi

    # Check KUBESLICE_UI_KUBECONFIG if UI installation is enabled and global config is not being used
    if [ "$ENABLE_INSTALL_UI" = "true" ] && [ "$KUBESLICE_UI_USE_GLOBAL_KUBECONFIG" != "true" ]; then
        if [ -z "$KUBESLICE_UI_KUBECONFIG" ] || [ "$KUBESLICE_UI_KUBECONFIG" = "null" ] || [ ! -f "$KUBESLICE_UI_KUBECONFIG" ]; then
            echo "❌ Error: KUBESLICE_UI_KUBECONFIG '$KUBESLICE_UI_KUBECONFIG' does not exist or is not a file."
            error_found=true
        fi

        if [ -z "$KUBESLICE_UI_KUBECONTEXT" ] || [ "$KUBESLICE_UI_KUBECONTEXT" = "null" ]; then
            echo "❌ Error: KUBESLICE_UI_KUBECONTEXT is not defined."
            error_found=true
        fi
    fi

    # Check LOCAL_CHARTS_PATH if local charts are used
    if [ "$USE_LOCAL_CHARTS" = "true" ]; then
        if [ ! -d "$LOCAL_CHARTS_PATH" ]; then
            echo "❌ Error: LOCAL_CHARTS_PATH '$LOCAL_CHARTS_PATH' does not exist or is not a directory."
            error_found=true
        fi
    fi


    # If any errors were found, exit the script
    if [ "$error_found" = "true" ]; then
        echo "❌ One or more critical errors were found in the paths or required commands. Please correct them and try again."
        exit 1
    else
        echo "✔️ All required paths and commands are valid."
    fi
}

# Function to parse YAML using yq

parse_yaml() {
    local yaml_file=$1

    echo "🚀 Parsing input YAML file '$yaml_file'..."
    wait_with_dots 5 " "



    INPUT_VERSION=$(yq '.version' "$yaml_file" 2>/dev/null)

    if [[ -z "$INPUT_VERSION" ]]; then
        echo -e "❌ \033[31mError:\033[0m Could not find 'version' field in the input YAML file."
        exit 1
    fi

    # Print script and input versions
    echo -e "ℹ️  \033[34mScript Version:\033[0m $SCRIPT_VERSION"
    echo -e "ℹ️  \033[34mInput File Version:\033[0m $INPUT_VERSION"

    # Validate if versions match
    if [[ "$SCRIPT_VERSION" != "$INPUT_VERSION" ]]; then
        echo -e "❌ \033[31mError:\033[0m Script version ($SCRIPT_VERSION) does not match the input file version ($INPUT_VERSION)."
        echo -e "Please use a compatible input file version."
        exit 1
    fi

    # Print input file content if versions match
    echo "Versions match! Displaying input file content:"
    echo "------------------------------------------------------------"

    # Print YAML file content without duplicates
    cat "$yaml_file"

    echo "------------------------------------------------------------"

    # Extract BASE_PATH
    BASE_PATH=$(yq e '.base_path' "$yaml_file")
    if [ -z "$BASE_PATH" ] || [ "$BASE_PATH" = "null" ]; then
        echo "⚠️  BASE_PATH not specified. Defaulting to script directory."
        BASE_PATH=$(dirname "$(realpath "$0")") # Default to the script's directory
    fi

    # Ensure BASE_PATH is absolute
    BASE_PATH=$(realpath "$BASE_PATH")

    # Create installation-files directory if not exists
    INSTALLATION_FILES_PATH="$BASE_PATH/installation-files"
    mkdir -p "$INSTALLATION_FILES_PATH"

    # Extract precheck flag
    PRECHECK=$(yq e '.precheck' "$yaml_file")
    if [ -z "$PRECHECK" ] || [ "$PRECHECK" = "null" ]; then
        PRECHECK="true" # Default to true if not specified
    fi

    # Extract Kubeslice pre-check flag
    KUBESLICE_PRECHECK=$(yq e '.kubeslice_precheck' "$yaml_file")
    if [ -z "$KUBESLICE_PRECHECK" ] || [ "$KUBESLICE_PRECHECK" = "null" ]; then
        KUBESLICE_PRECHECK="false" # Default to false if not specified
    fi

    # Extract the add_node_label setting
    ADD_NODE_LABEL=$(yq e '.add_node_label' "$yaml_file")
    if [ -z "$ADD_NODE_LABEL" ] || [ "$ADD_NODE_LABEL" = "null" ]; then
        ADD_NODE_LABEL="false" # Default to false if not specified
    fi


    # Extract global Helm repo settings
    GLOBAL_HELM_REPO_URL=$(yq e '.global_helm_repo_url' "$yaml_file")
    GLOBAL_HELM_USERNAME=$(yq e '.global_helm_username' "$yaml_file")
    GLOBAL_HELM_PASSWORD=$(yq e '.global_helm_password' "$yaml_file")
    READD_HELM_REPOS=$(yq e '.readd_helm_repos' "$yaml_file")

    # Extract global imagePullSecrets settings
    GLOBAL_IMAGE_PULL_SECRET_REPO=$(yq e '.global_image_pull_secret.registry' "$yaml_file")
    GLOBAL_IMAGE_PULL_SECRET_USERNAME=$(yq e '.global_image_pull_secret.username' "$yaml_file")
    GLOBAL_IMAGE_PULL_SECRET_PASSWORD=$(yq e '.global_image_pull_secret.password' "$yaml_file")
    GLOBAL_IMAGE_PULL_SECRET_EMAIL=$(yq e '.global_image_pull_secret.email' "$yaml_file")

    # Verify install settings
    GLOBAL_VERIFY_INSTALL=$(yq e '.verify_install' "$yaml_file")
    if [ -z "$GLOBAL_VERIFY_INSTALL" ] || [ "$GLOBAL_VERIFY_INSTALL" = "null" ]; then
        GLOBAL_VERIFY_INSTALL="true" # Default to true if not specified
    fi

    GLOBAL_VERIFY_INSTALL_TIMEOUT=$(yq e '.verify_install_timeout' "$yaml_file")
    if [ -z "$GLOBAL_VERIFY_INSTALL_TIMEOUT" ] || [ "$GLOBAL_VERIFY_INSTALL_TIMEOUT" = "null" ]; then
        GLOBAL_VERIFY_INSTALL_TIMEOUT="600" # Default to 10 minutes if not specified
    fi

    GLOBAL_SKIP_ON_VERIFY_FAIL=$(yq e '.skip_on_verify_fail' "$yaml_file")
    if [ -z "$GLOBAL_SKIP_ON_VERIFY_FAIL" ] || [ "$GLOBAL_SKIP_ON_VERIFY_FAIL" = "null" ]; then
        GLOBAL_SKIP_ON_VERIFY_FAIL="false" # Default to error out if not specified
    fi

    # Extract the list of required binaries
    REQUIRED_BINARIES=($(yq e '.required_binaries[]' "$yaml_file"))
    if [ ${#REQUIRED_BINARIES[@]} -eq 0 ]; then
        REQUIRED_BINARIES=("yq" "helm" "kubectl" "kubectx") # Default list if none specified
    fi

    # Extract global settings with defaults
    GLOBAL_KUBECONFIG=$(yq e '.global_kubeconfig' "$yaml_file")
    if [ -z "$GLOBAL_KUBECONFIG" ] || [ "$GLOBAL_KUBECONFIG" = "null" ]; then
        echo -e "\n❌ Error: global_kubeconfig is not specified in the YAML file."
        exit 1
    fi
    GLOBAL_KUBECONFIG="$BASE_PATH/$GLOBAL_KUBECONFIG"

    GLOBAL_KUBECONTEXT=$(yq e '.global_kubecontext' "$yaml_file")
    if [ -z "$GLOBAL_KUBECONTEXT" ] || [ "$GLOBAL_KUBECONTEXT" = "null" ]; then
        echo -e "\n❌ Error: global_kubecontext is not specified in the YAML file."
        exit 1
    fi

    USE_LOCAL_CHARTS=$(yq e '.use_local_charts' "$yaml_file")
    if [ -z "$USE_LOCAL_CHARTS" ] || [ "$USE_LOCAL_CHARTS" = "null" ]; then
        USE_LOCAL_CHARTS="false"
    fi

    LOCAL_CHARTS_PATH=$(yq e '.local_charts_path' "$yaml_file")
    if [ -z "$LOCAL_CHARTS_PATH" ] || [ "$LOCAL_CHARTS_PATH" = "null" ]; then
        LOCAL_CHARTS_PATH="./charts"
    fi
    LOCAL_CHARTS_PATH="$BASE_PATH/$LOCAL_CHARTS_PATH"

    echo " BASE_PATH=$BASE_PATH"
    echo " LOCAL_CHARTS_PATH=$LOCAL_CHARTS_PATH"

    # Global enable/disable flags for different stages

    ENABLE_PREPARE_WORKER_VALUES_FILE=$(yq e '.enable_prepare_worker_values_file' "$yaml_file")
    if [ -z "$ENABLE_PREPARE_WORKER_VALUES_FILE" ] || [ "$ENABLE_PREPARE_WORKER_VALUES_FILE" = "null" ]; then
        ENABLE_PREPARE_WORKER_VALUES_FILE="true"
    fi

    ENABLE_INSTALL_CONTROLLER=$(yq e '.enable_install_controller' "$yaml_file")
    if [ -z "$ENABLE_INSTALL_CONTROLLER" ] || [ "$ENABLE_INSTALL_CONTROLLER" = "null" ]; then
        ENABLE_INSTALL_CONTROLLER="true"
    fi

    ENABLE_INSTALL_UI=$(yq e '.enable_install_ui' "$yaml_file")
    if [ -z "$ENABLE_INSTALL_UI" ] || [ "$ENABLE_INSTALL_UI" = "null" ]; then
        ENABLE_INSTALL_UI="true"
    fi

    ENABLE_INSTALL_WORKER=$(yq e '.enable_install_worker' "$yaml_file")
    if [ -z "$ENABLE_INSTALL_WORKER" ] || [ "$ENABLE_INSTALL_WORKER" = "null" ]; then
        ENABLE_INSTALL_WORKER="true"
    fi

    # Extract values for kubeslice-controller-egs
    KUBESLICE_CONTROLLER_SKIP_INSTALLATION=$(yq e '.kubeslice_controller_egs.skip_installation' "$yaml_file")
    if [ -z "$KUBESLICE_CONTROLLER_SKIP_INSTALLATION" ] || [ "$KUBESLICE_CONTROLLER_SKIP_INSTALLATION" = "null" ]; then
        KUBESLICE_CONTROLLER_SKIP_INSTALLATION="false"
    fi

    KUBESLICE_CONTROLLER_USE_GLOBAL_KUBECONFIG=$(yq e '.kubeslice_controller_egs.use_global_kubeconfig' "$yaml_file")
    if [ -z "$KUBESLICE_CONTROLLER_USE_GLOBAL_KUBECONFIG" ] || [ "$KUBESLICE_CONTROLLER_USE_GLOBAL_KUBECONFIG" = "null" ]; then
        KUBESLICE_CONTROLLER_USE_GLOBAL_KUBECONFIG="true"
    fi

    KUBESLICE_CONTROLLER_KUBECONFIG=$(yq e '.kubeslice_controller_egs.kubeconfig' "$yaml_file")
    KUBESLICE_CONTROLLER_KUBECONFIG="${KUBESLICE_CONTROLLER_KUBECONFIG:-$GLOBAL_KUBECONFIG}"

    KUBESLICE_CONTROLLER_KUBECONTEXT=$(yq e '.kubeslice_controller_egs.kubecontext' "$yaml_file")
    if [ -z "$KUBESLICE_CONTROLLER_KUBECONTEXT" ] || [ "$KUBESLICE_CONTROLLER_KUBECONTEXT" = "null" ]; then
        KUBESLICE_CONTROLLER_KUBECONTEXT="$GLOBAL_KUBECONTEXT"
    fi

    KUBESLICE_CONTROLLER_NAMESPACE=$(yq e '.kubeslice_controller_egs.namespace' "$yaml_file")
    if [ -z "$KUBESLICE_CONTROLLER_NAMESPACE" ] || [ "$KUBESLICE_CONTROLLER_NAMESPACE" = "null" ]; then
        KUBESLICE_CONTROLLER_NAMESPACE="kubeslice-controller"
    fi

    KUBESLICE_CONTROLLER_RELEASE_NAME=$(yq e '.kubeslice_controller_egs.release' "$yaml_file")
    if [ -z "$KUBESLICE_CONTROLLER_RELEASE_NAME" ] || [ "$KUBESLICE_CONTROLLER_RELEASE_NAME" = "null" ]; then
        KUBESLICE_CONTROLLER_RELEASE_NAME="$KUBESLICE_CONTROLLER_NAMESPACE-release"
    fi

    KUBESLICE_CONTROLLER_CHART_NAME=$(yq e '.kubeslice_controller_egs.chart' "$yaml_file")
    if [ -z "$KUBESLICE_CONTROLLER_CHART_NAME" ] || [ "$KUBESLICE_CONTROLLER_CHART_NAME" = "null" ]; then
        KUBESLICE_CONTROLLER_CHART_NAME="kubeslice-controller"
    fi

    KUBESLICE_CONTROLLER_REPO_URL=$(yq e '.kubeslice_controller_egs.repo_url' "$yaml_file")
    if [ -z "$KUBESLICE_CONTROLLER_REPO_URL" ] || [ "$KUBESLICE_CONTROLLER_REPO_URL" = "null" ]; then
        KUBESLICE_CONTROLLER_REPO_URL="$GLOBAL_HELM_REPO_URL"
    fi

    KUBESLICE_CONTROLLER_USERNAME=$(yq e '.kubeslice_controller_egs.username' "$yaml_file")
    if [ -z "$KUBESLICE_CONTROLLER_USERNAME" ] || [ "$KUBESLICE_CONTROLLER_USERNAME" = "null" ]; then
        KUBESLICE_CONTROLLER_USERNAME="$GLOBAL_HELM_USERNAME"
    fi

    KUBESLICE_CONTROLLER_PASSWORD=$(yq e '.kubeslice_controller_egs.password' "$yaml_file")
    if [ -z "$KUBESLICE_CONTROLLER_PASSWORD" ] || [ "$KUBESLICE_CONTROLLER_PASSWORD" = "null" ]; then
        KUBESLICE_CONTROLLER_PASSWORD="$GLOBAL_HELM_PASSWORD"
    fi

    KUBESLICE_CONTROLLER_VALUES_FILE=$(yq e '.kubeslice_controller_egs.values_file' "$yaml_file")
    KUBESLICE_CONTROLLER_VALUES_FILE="$BASE_PATH/$KUBESLICE_CONTROLLER_VALUES_FILE"

    KUBESLICE_CONTROLLER_INLINE_VALUES=$(yq e '.kubeslice_controller_egs.inline_values // {}' "$yaml_file")

    KUBESLICE_CONTROLLER_IMAGE_PULL_SECRET_REPO=$(yq e '.kubeslice_controller_egs.imagePullSecrets.registry' "$yaml_file")
    if [ -z "$KUBESLICE_CONTROLLER_IMAGE_PULL_SECRET_REPO" ] || [ "$KUBESLICE_CONTROLLER_IMAGE_PULL_SECRET_REPO" = "null" ]; then
        KUBESLICE_CONTROLLER_IMAGE_PULL_SECRET_REPO="$GLOBAL_IMAGE_PULL_SECRET_REPO"
    fi

    KUBESLICE_CONTROLLER_IMAGE_PULL_SECRET_USERNAME=$(yq e '.kubeslice_controller_egs.imagePullSecrets.username' "$yaml_file")
    if [ -z "$KUBESLICE_CONTROLLER_IMAGE_PULL_SECRET_USERNAME" ] || [ "$KUBESLICE_CONTROLLER_IMAGE_PULL_SECRET_USERNAME" = "null" ]; then
        KUBESLICE_CONTROLLER_IMAGE_PULL_SECRET_USERNAME="$GLOBAL_IMAGE_PULL_SECRET_USERNAME"
    fi

    KUBESLICE_CONTROLLER_IMAGE_PULL_SECRET_PASSWORD=$(yq e '.kubeslice_controller_egs.imagePullSecrets.password' "$yaml_file")
    if [ -z "$KUBESLICE_CONTROLLER_IMAGE_PULL_SECRET_PASSWORD" ] || [ "$KUBESLICE_CONTROLLER_IMAGE_PULL_SECRET_PASSWORD" = "null" ]; then
        KUBESLICE_CONTROLLER_IMAGE_PULL_SECRET_PASSWORD="$GLOBAL_IMAGE_PULL_SECRET_PASSWORD"
    fi

    KUBESLICE_CONTROLLER_IMAGE_PULL_SECRET_EMAIL=$(yq e '.kubeslice_controller_egs.imagePullSecrets.email' "$yaml_file")
    if [ -z "$KUBESLICE_CONTROLLER_IMAGE_PULL_SECRET_EMAIL" ] || [ "$KUBESLICE_CONTROLLER_IMAGE_PULL_SECRET_EMAIL" = "null" ]; then
        KUBESLICE_CONTROLLER_IMAGE_PULL_SECRET_EMAIL="$GLOBAL_IMAGE_PULL_SECRET_EMAIL"
    fi

    KUBESLICE_CONTROLLER_HELM_FLAGS=$(yq e '.kubeslice_controller_egs.helm_flags' "$yaml_file")

    KUBESLICE_CONTROLLER_VERIFY_INSTALL=$(yq e '.kubeslice_controller_egs.verify_install' "$yaml_file")
    if [ -z "$KUBESLICE_CONTROLLER_VERIFY_INSTALL" ] || [ "$KUBESLICE_CONTROLLER_VERIFY_INSTALL" = "null" ]; then
        KUBESLICE_CONTROLLER_VERIFY_INSTALL="$GLOBAL_VERIFY_INSTALL"
    fi

    KUBESLICE_CONTROLLER_VERIFY_INSTALL_TIMEOUT=$(yq e '.kubeslice_controller_egs.verify_install_timeout' "$yaml_file")
    if [ -z "$KUBESLICE_CONTROLLER_VERIFY_INSTALL_TIMEOUT" ] || [ "$KUBESLICE_CONTROLLER_VERIFY_INSTALL_TIMEOUT" = "null" ]; then
        KUBESLICE_CONTROLLER_VERIFY_INSTALL_TIMEOUT="$GLOBAL_VERIFY_INSTALL_TIMEOUT"
    fi

    KUBESLICE_CONTROLLER_SKIP_ON_VERIFY_FAIL=$(yq e '.kubeslice_controller_egs.skip_on_verify_fail' "$yaml_file")
    if [ -z "$KUBESLICE_CONTROLLER_SKIP_ON_VERIFY_FAIL" ] || [ "$KUBESLICE_CONTROLLER_SKIP_ON_VERIFY_FAIL" = "null" ]; then
        KUBESLICE_CONTROLLER_SKIP_ON_VERIFY_FAIL="$GLOBAL_SKIP_ON_VERIFY_FAIL"
    fi

    # Extract values for kubeslice-ui-egs
    KUBESLICE_UI_SKIP_INSTALLATION=$(yq e '.kubeslice_ui_egs.skip_installation' "$yaml_file")
    if [ -z "$KUBESLICE_UI_SKIP_INSTALLATION" ] || [ "$KUBESLICE_UI_SKIP_INSTALLATION" = "null" ]; then
        KUBESLICE_UI_SKIP_INSTALLATION="false"
    fi

    KUBESLICE_UI_USE_GLOBAL_KUBECONFIG=$(yq e '.kubeslice_ui_egs.use_global_kubeconfig' "$yaml_file")
    if [ -z "$KUBESLICE_UI_USE_GLOBAL_KUBECONFIG" ] || [ "$KUBESLICE_UI_USE_GLOBAL_KUBECONFIG" = "null" ]; then
        KUBESLICE_UI_USE_GLOBAL_KUBECONFIG="true"
    fi

    KUBESLICE_UI_KUBECONFIG=$(yq e '.kubeslice_ui_egs.kubeconfig' "$yaml_file")
    KUBESLICE_UI_KUBECONFIG="${KUBESLICE_UI_KUBECONFIG:-$GLOBAL_KUBECONFIG}"

    KUBESLICE_UI_KUBECONTEXT=$(yq e '.kubeslice_ui_egs.kubecontext' "$yaml_file")
    if [ -z "$KUBESLICE_UI_KUBECONTEXT" ] || [ "$KUBESLICE_UI_KUBECONTEXT" = "null" ]; then
        KUBESLICE_UI_KUBECONTEXT="$GLOBAL_KUBECONTEXT"
    fi

    KUBESLICE_UI_NAMESPACE=$(yq e '.kubeslice_ui_egs.namespace' "$yaml_file")
    if [ -z "$KUBESLICE_UI_NAMESPACE" ] || [ "$KUBESLICE_UI_NAMESPACE" = "null" ]; then
        KUBESLICE_UI_NAMESPACE="kubeslice-ui"
    fi

    KUBESLICE_UI_RELEASE_NAME=$(yq e '.kubeslice_ui_egs.release' "$yaml_file")
    if [ -z "$KUBESLICE_UI_RELEASE_NAME" ] || [ "$KUBESLICE_UI_RELEASE_NAME" = "null" ]; then
        KUBESLICE_UI_RELEASE_NAME="$KUBESLICE_UI_NAMESPACE-release"
    fi

    KUBESLICE_UI_CHART_NAME=$(yq e '.kubeslice_ui_egs.chart' "$yaml_file")
    if [ -z "$KUBESLICE_UI_CHART_NAME" ] || [ "$KUBESLICE_UI_CHART_NAME" = "null" ]; then
        KUBESLICE_UI_CHART_NAME="kubeslice-ui"
    fi

    KUBESLICE_UI_REPO_URL=$(yq e '.kubeslice_ui_egs.repo_url' "$yaml_file")
    if [ -z "$KUBESLICE_UI_REPO_URL" ] || [ "$KUBESLICE_UI_REPO_URL" = "null" ]; then
        KUBESLICE_UI_REPO_URL="$GLOBAL_HELM_REPO_URL"
    fi

    KUBESLICE_UI_USERNAME=$(yq e '.kubeslice_ui_egs.username' "$yaml_file")
    if [ -z "$KUBESLICE_UI_USERNAME" ] || [ "$KUBESLICE_UI_USERNAME" = "null" ]; then
        KUBESLICE_UI_USERNAME="$GLOBAL_HELM_USERNAME"
    fi

    KUBESLICE_UI_PASSWORD=$(yq e '.kubeslice_ui_egs.password' "$yaml_file")
    if [ -z "$KUBESLICE_UI_PASSWORD" ] || [ "$KUBESLICE_UI_PASSWORD" = "null" ]; then
        KUBESLICE_UI_PASSWORD="$GLOBAL_HELM_PASSWORD"
    fi

    KUBESLICE_UI_VALUES_FILE=$(yq e '.kubeslice_ui_egs.values_file' "$yaml_file")
    KUBESLICE_UI_VALUES_FILE="$BASE_PATH/$KUBESLICE_UI_VALUES_FILE"

    KUBESLICE_UI_INLINE_VALUES=$(yq e '.kubeslice_ui_egs.inline_values // {}' "$yaml_file")

    # Parse UI proxy service type and ingress settings
    KUBESLICE_UI_PROXY_SERVICE_TYPE=$(yq e '.kubeslice_ui_egs.inline_values.kubeslice.uiproxy.service.type // "ClusterIP"' "$yaml_file")
    KUBESLICE_UI_PROXY_SERVICE_PORT=$(yq e '.kubeslice_ui_egs.inline_values.kubeslice.uiproxy.service.port // 443' "$yaml_file")
    KUBESLICE_UI_PROXY_SERVICE_NODEPORT=$(yq e '.kubeslice_ui_egs.inline_values.kubeslice.uiproxy.service.nodePort // null' "$yaml_file")
    KUBESLICE_UI_INGRESS_ENABLED=$(yq e '.kubeslice_ui_egs.inline_values.kubeslice.uiproxy.ingress.enabled // false' "$yaml_file")
    KUBESLICE_UI_INGRESS_HOST=$(yq e '.kubeslice_ui_egs.inline_values.kubeslice.uiproxy.ingress.hosts[0].host // "ui.kubeslice.com"' "$yaml_file")

    KUBESLICE_UI_IMAGE_PULL_SECRET_REPO=$(yq e '.kubeslice_ui_egs.imagePullSecrets.registry' "$yaml_file")
    if [ -z "$KUBESLICE_UI_IMAGE_PULL_SECRET_REPO" ] || [ "$KUBESLICE_UI_IMAGE_PULL_SECRET_REPO" = "null" ]; then
        KUBESLICE_UI_IMAGE_PULL_SECRET_REPO="$GLOBAL_IMAGE_PULL_SECRET_REPO"
    fi

    KUBESLICE_UI_IMAGE_PULL_SECRET_USERNAME=$(yq e '.kubeslice_ui_egs.imagePullSecrets.username' "$yaml_file")
    if [ -z "$KUBESLICE_UI_IMAGE_PULL_SECRET_USERNAME" ] || [ "$KUBESLICE_UI_IMAGE_PULL_SECRET_USERNAME" = "null" ]; then
        KUBESLICE_UI_IMAGE_PULL_SECRET_USERNAME="$GLOBAL_IMAGE_PULL_SECRET_USERNAME"
    fi

    KUBESLICE_UI_IMAGE_PULL_SECRET_PASSWORD=$(yq e '.kubeslice_ui_egs.imagePullSecrets.password' "$yaml_file")
    if [ -z "$KUBESLICE_UI_IMAGE_PULL_SECRET_PASSWORD" ] || [ "$KUBESLICE_UI_IMAGE_PULL_SECRET_PASSWORD" = "null" ]; then
        KUBESLICE_UI_IMAGE_PULL_SECRET_PASSWORD="$GLOBAL_IMAGE_PULL_SECRET_PASSWORD"
    fi

    KUBESLICE_UI_IMAGE_PULL_SECRET_EMAIL=$(yq e '.kubeslice_ui_egs.imagePullSecrets.email' "$yaml_file")
    if [ -z "$KUBESLICE_UI_IMAGE_PULL_SECRET_EMAIL" ] || [ "$KUBESLICE_UI_IMAGE_PULL_SECRET_EMAIL" = "null" ]; then
        KUBESLICE_UI_IMAGE_PULL_SECRET_EMAIL="$GLOBAL_IMAGE_PULL_SECRET_EMAIL"
    fi

    KUBESLICE_UI_HELM_FLAGS=$(yq e '.kubeslice_ui_egs.helm_flags' "$yaml_file")

    KUBESLICE_UI_VERIFY_INSTALL=$(yq e '.kubeslice_ui_egs.verify_install' "$yaml_file")
    if [ -z "$KUBESLICE_UI_VERIFY_INSTALL" ] || [ "$KUBESLICE_UI_VERIFY_INSTALL" = "null" ]; then
        KUBESLICE_UI_VERIFY_INSTALL="$GLOBAL_VERIFY_INSTALL"
    fi

    KUBESLICE_UI_VERIFY_INSTALL_TIMEOUT=$(yq e '.kubeslice_ui_egs.verify_install_timeout' "$yaml_file")
    if [ -z "$KUBESLICE_UI_VERIFY_INSTALL_TIMEOUT" ] || [ "$KUBESLICE_UI_VERIFY_INSTALL_TIMEOUT" = "null" ]; then
        KUBESLICE_UI_VERIFY_INSTALL_TIMEOUT="$GLOBAL_VERIFY_INSTALL_TIMEOUT"
    fi

    KUBESLICE_UI_SKIP_ON_VERIFY_FAIL=$(yq e '.kubeslice_ui_egs.skip_on_verify_fail' "$yaml_file")
    if [ -z "$KUBESLICE_UI_SKIP_ON_VERIFY_FAIL" ] || [ "$KUBESLICE_UI_SKIP_ON_VERIFY_FAIL" = "null" ]; then
        KUBESLICE_UI_SKIP_ON_VERIFY_FAIL="$GLOBAL_SKIP_ON_VERIFY_FAIL"
    fi

    # Extract values for kubeslice-worker-egs
    WORKERS_COUNT=$(yq e '.kubeslice_worker_egs | length' "$yaml_file")

    KUBESLICE_WORKERS=()
    for ((i = 0; i < WORKERS_COUNT; i++)); do
        WORKER_NAME=$(yq e ".kubeslice_worker_egs[$i].name" "$yaml_file")
        WORKER_SKIP_INSTALLATION=$(yq e ".kubeslice_worker_egs[$i].skip_installation" "$yaml_file")
        WORKER_USE_GLOBAL_KUBECONFIG=$(yq e ".kubeslice_worker_egs[$i].use_global_kubeconfig" "$yaml_file")
        if [ -z "$WORKER_USE_GLOBAL_KUBECONFIG" ] || [ "$WORKER_USE_GLOBAL_KUBECONFIG" = "null" ]; then
            WORKER_USE_GLOBAL_KUBECONFIG="true"
        fi
        WORKER_KUBECONFIG=$(yq e ".kubeslice_worker_egs[$i].kubeconfig" "$yaml_file")
        WORKER_KUBECONFIG="${WORKER_KUBECONFIG:-$GLOBAL_KUBECONFIG}"

        WORKER_KUBECONTEXT=$(yq e ".kubeslice_worker_egs[$i].kubecontext" "$yaml_file")
        if [ -z "$WORKER_KUBECONTEXT" ] || [ "$WORKER_KUBECONTEXT" = "null" ]; then
            WORKER_KUBECONTEXT="$GLOBAL_KUBECONTEXT"
        fi

        WORKER_NAMESPACE=$(yq e ".kubeslice_worker_egs[$i].namespace" "$yaml_file")
        WORKER_RELEASE_NAME=$(yq e ".kubeslice_worker_egs[$i].release" "$yaml_file")
        WORKER_CHART_NAME=$(yq e ".kubeslice_worker_egs[$i].chart" "$yaml_file")
        WORKER_REPO_URL=$(yq e ".kubeslice_worker_egs[$i].repo_url" "$yaml_file")
        if [ -z "$WORKER_REPO_URL" ] || [ "$WORKER_REPO_URL" = "null" ]; then
            WORKER_REPO_URL="$GLOBAL_HELM_REPO_URL"
        fi

        WORKER_USERNAME=$(yq e ".kubeslice_worker_egs[$i].username" "$yaml_file")
        if [ -z "$WORKER_USERNAME" ] || [ "$WORKER_USERNAME" = "null" ]; then
            WORKER_USERNAME="$GLOBAL_HELM_USERNAME"
        fi

        WORKER_PASSWORD=$(yq e ".kubeslice_worker_egs[$i].password" "$yaml_file")
        if [ -z "$WORKER_PASSWORD" ] || [ "$WORKER_PASSWORD" = "null" ]; then
            WORKER_PASSWORD="$GLOBAL_HELM_PASSWORD"
        fi

        WORKER_VALUES_FILE=$(yq e ".kubeslice_worker_egs[$i].values_file" "$yaml_file")
        WORKER_VALUES_FILE="$BASE_PATH/$WORKER_VALUES_FILE"

        WORKER_INLINE_VALUES=$(yq e ".kubeslice_worker_egs[$i].inline_values // {}" "$yaml_file")

        WORKER_IMAGE_PULL_SECRET_REPO=$(yq e ".kubeslice_worker_egs[$i].imagePullSecrets.registry" "$yaml_file")
        if [ -z "$WORKER_IMAGE_PULL_SECRET_REPO" ] || [ "$WORKER_IMAGE_PULL_SECRET_REPO" = "null" ]; then
            WORKER_IMAGE_PULL_SECRET_REPO="$GLOBAL_IMAGE_PULL_SECRET_REPO"
        fi

        WORKER_IMAGE_PULL_SECRET_USERNAME=$(yq e ".kubeslice_worker_egs[$i].imagePullSecrets.username" "$yaml_file")
        if [ -z "$WORKER_IMAGE_PULL_SECRET_USERNAME" ] || [ "$WORKER_IMAGE_PULL_SECRET_USERNAME" = "null" ]; then
            WORKER_IMAGE_PULL_SECRET_USERNAME="$GLOBAL_IMAGE_PULL_SECRET_USERNAME"
        fi

        WORKER_IMAGE_PULL_SECRET_PASSWORD=$(yq e ".kubeslice_worker_egs[$i].imagePullSecrets.password" "$yaml_file")
        if [ -z "$WORKER_IMAGE_PULL_SECRET_PASSWORD" ] || [ "$WORKER_IMAGE_PULL_SECRET_PASSWORD" = "null" ]; then
            WORKER_IMAGE_PULL_SECRET_PASSWORD="$GLOBAL_IMAGE_PULL_SECRET_PASSWORD"
        fi

        WORKER_IMAGE_PULL_SECRET_EMAIL=$(yq e ".kubeslice_worker_egs[$i].imagePullSecrets.email" "$yaml_file")
        if [ -z "$WORKER_IMAGE_PULL_SECRET_EMAIL" ] || [ "$WORKER_IMAGE_PULL_SECRET_EMAIL" = "null" ]; then
            WORKER_IMAGE_PULL_SECRET_EMAIL="$GLOBAL_IMAGE_PULL_SECRET_EMAIL"
        fi

        WORKER_HELM_FLAGS=$(yq e ".kubeslice_worker_egs[$i].helm_flags" "$yaml_file")

        WORKER_VERIFY_INSTALL=$(yq e ".kubeslice_worker_egs[$i].verify_install" "$yaml_file")
        if [ -z "$WORKER_VERIFY_INSTALL" ] || [ "$WORKER_VERIFY_INSTALL" = "null" ]; then
            WORKER_VERIFY_INSTALL="$GLOBAL_VERIFY_INSTALL"
        fi

        WORKER_VERIFY_INSTALL_TIMEOUT=$(yq e ".kubeslice_worker_egs[$i].verify_install_timeout" "$yaml_file")
        if [ -z "$WORKER_VERIFY_INSTALL_TIMEOUT" ] || [ "$WORKER_VERIFY_INSTALL_TIMEOUT" = "null" ]; then
            WORKER_VERIFY_INSTALL_TIMEOUT="$GLOBAL_VERIFY_INSTALL_TIMEOUT"
        fi

        if [ -z "$WORKER_SKIP_INSTALLATION" ] || [ "$WORKER_SKIP_INSTALLATION" = "null" ]; then
            WORKER_SKIP_INSTALLATION="false"
        fi

        WORKER_SKIP_ON_VERIFY_FAIL=$(yq e ".kubeslice_worker_egs[$i].skip_on_verify_fail" "$yaml_file")
        if [ -z "$WORKER_SKIP_ON_VERIFY_FAIL" ] || [ "$WORKER_SKIP_ON_VERIFY_FAIL" = "null" ]; then
            WORKER_SKIP_ON_VERIFY_FAIL="$GLOBAL_SKIP_ON_VERIFY_FAIL"
        fi

        KUBESLICE_WORKERS+=("$WORKER_NAME|$WORKER_SKIP_INSTALLATION|$WORKER_USE_GLOBAL_KUBECONFIG|$WORKER_KUBECONFIG|$WORKER_KUBECONTEXT|$WORKER_NAMESPACE|$WORKER_RELEASE_NAME|$WORKER_CHART_NAME|$WORKER_REPO_URL|$WORKER_USERNAME|$WORKER_PASSWORD|$WORKER_VALUES_FILE|$WORKER_INLINE_VALUES|$WORKER_IMAGE_PULL_SECRET_REPO|$WORKER_IMAGE_PULL_SECRET_USERNAME|$WORKER_IMAGE_PULL_SECRET_PASSWORD|$WORKER_IMAGE_PULL_SECRET_EMAIL|$WORKER_HELM_FLAGS|$WORKER_VERIFY_INSTALL|$WORKER_VERIFY_INSTALL_TIMEOUT|$WORKER_SKIP_ON_VERIFY_FAIL")
    done

    # Extract values for projects
    ENABLE_PROJECT_CREATION=$(yq e '.enable_project_creation' "$yaml_file")
    if [ -z "$ENABLE_PROJECT_CREATION" ] || [ "$ENABLE_PROJECT_CREATION" = "null" ]; then
        ENABLE_PROJECT_CREATION="false"
    fi

    PROJECTS_COUNT=$(yq e '.projects | length' "$yaml_file")

    KUBESLICE_PROJECTS=()
    for ((i = 0; i < PROJECTS_COUNT; i++)); do
        PROJECT_NAME=$(yq e ".projects[$i].name" "$yaml_file")
        PROJECT_USERNAME=$(yq e ".projects[$i].username" "$yaml_file")
        KUBESLICE_PROJECTS+=("$PROJECT_NAME|$PROJECT_USERNAME")
    done

    # Extract values for cluster registration
    ENABLE_CLUSTER_REGISTRATION=$(yq e '.enable_cluster_registration' "$yaml_file")
    if [ -z "$ENABLE_CLUSTER_REGISTRATION" ] || [ "$ENABLE_CLUSTER_REGISTRATION" = "null" ]; then
        ENABLE_CLUSTER_REGISTRATION="false"
    fi

    CLUSTER_REGISTRATION_COUNT=$(yq e '.cluster_registration | length' "$yaml_file")

    KUBESLICE_CLUSTER_REGISTRATIONS=()
    for ((i = 0; i < CLUSTER_REGISTRATION_COUNT; i++)); do
        CLUSTER_NAME=$(yq e ".cluster_registration[$i].cluster_name" "$yaml_file")
        # Skip malformed/sparse cluster_registration entries that have no cluster_name.
        # Such entries can be produced by legacy index-based writes (e.g. a telemetry-only
        # entry). Registering them would create an invalid Cluster with metadata.name=null
        # and fail with "resource name may not be empty".
        if [ -z "$CLUSTER_NAME" ] || [ "$CLUSTER_NAME" = "null" ]; then
            echo "⚠️  Skipping cluster_registration[$i]: missing cluster_name (malformed/sparse entry)"
            continue
        fi
        PROJECT_NAME=$(yq e ".cluster_registration[$i].project_name" "$yaml_file")
        TELEMETRY_ENABLED=$(yq e ".cluster_registration[$i].telemetry.enabled" "$yaml_file")
        TELEMETRY_ENDPOINT=$(yq e ".cluster_registration[$i].telemetry.endpoint" "$yaml_file")
        TELEMETRY_PROVIDER=$(yq e ".cluster_registration[$i].telemetry.telemetryProvider" "$yaml_file")
        GEO_LOCATION_PROVIDER=$(normalize_cloud_provider "$(yq e ".cluster_registration[$i].geoLocation.cloudProvider" "$yaml_file")")
        GEO_LOCATION_REGION=$(yq e ".cluster_registration[$i].geoLocation.cloudRegion // \"\"" "$yaml_file")
        KUBESLICE_CLUSTER_REGISTRATIONS+=("$CLUSTER_NAME|$PROJECT_NAME|$TELEMETRY_ENABLED|$TELEMETRY_ENDPOINT|$TELEMETRY_PROVIDER|$GEO_LOCATION_PROVIDER|$GEO_LOCATION_REGION")
    done

    echo "✔️ Parsing completed."
}

# Function to verify all pods in a namespace are running
verify_pods_running() {
    local namespace=$1
    local kubeconfig_path=$2
    local kubecontext=$3
    local pod_check_timeout=$4
    local skip_on_fail=$5

    echo "🚀 Starting verification of resources in namespace '$namespace'..."
    echo "🔧 Variables:"
    echo "  namespace=$namespace"
    echo "  kubeconfig_path=$kubeconfig_path"
    echo "  kubecontext=$kubecontext"
    echo "  pod_check_timeout=$pod_check_timeout seconds"
    echo "  skip_on_fail=$skip_on_fail"
    echo "-----------------------------------------"

    # Print all resources in the namespace
    echo "📋 Listing all resources in namespace '$namespace'..."
    kubectl get all -n $namespace --kubeconfig $kubeconfig_path --context $kubecontext
    echo "-----------------------------------------"

    echo "Verifying all pods are running in namespace '$namespace' with a timeout of $((pod_check_timeout / 60)) minutes..."
    local end_time=$((SECONDS + pod_check_timeout))

    while [ $SECONDS -lt $end_time ]; do
        non_running_pods=$(kubectl get pods -n $namespace --kubeconfig $kubeconfig_path --context $kubecontext --no-headers | awk '{print $3}' | grep -vE 'Running|Completed' | wc -l)

        if [ $non_running_pods -eq 0 ]; then
            echo "✔️ All pods are running in namespace '$namespace'."
            echo "✔️ Verification of pods in namespace '$namespace' complete."
            return 0
        else
            echo -n "⏳ Waiting for all pods to be running in namespace '$namespace'..."
            wait_with_dots 5 " "
        fi
    done

    if [ "$skip_on_fail" = "true" ]; then
        echo "⚠️  Warning: Timed out waiting for all pods to be running in namespace '$namespace'. Skipping to the next chart."
    else
        echo "❌ Error: Timed out waiting for all pods to be running in namespace '$namespace'."
        exit 1
    fi
}

# Simulated wait_with_dots function for demonstration purposes
wait_with_dots() {
    local seconds=$1
    local message=$2
    for ((i = 0; i < seconds; i++)); do
        echo -n "⏳"
        sleep 1
    done
    echo " $message"
}

manage_helm_repo() {
    echo "🚀 Starting Helm repository management..."
    local repo_name="temp-repo"
    local repo_url=$1
    local username=$2
    local password=$3

    echo "🔧 Variables:"
    echo "  repo_name=$repo_name"
    echo "  repo_url=$repo_url"
    echo "  username=$username"
    echo "-----------------------------------------"

    # Function to handle retries
    retry() {
        local n=1
        local max=3
        local delay=5
        while true; do
            "$@" && break || {
                if [[ $n -lt $max ]]; then
                    ((n++))
                    echo "⚠️  Command failed. Attempt $n/$max:"
                    sleep $delay
                else
                    echo "❌ Command failed after $n attempts."
                    return 1
                fi
            }
        done
    }

# Check if repo already exists
if helm repo list | grep -q "$repo_name"; then
    echo "🔍 Helm repository '$repo_name' already exists."
    if [ "$READD_HELM_REPOS" = "true" ]; then
        echo "♻️  Removing and re-adding Helm repository '$repo_name'..."
        retry helm repo remove "$repo_name" || {
            echo "❌ Failed to remove existing Helm repo '$repo_name'. Exiting."
            exit 1
        }

        if [ -n "$username" ] && [ -n "$password" ]; then
            retry helm repo add "$repo_name" "$repo_url" --username "$username" --password "$password" || {
                echo "❌ Failed to re-add Helm repo '$repo_name' with authentication. Exiting."
                exit 1
            }
        else
            retry helm repo add "$repo_name" "$repo_url" || {
                echo "❌ Failed to re-add Helm repo '$repo_name' without authentication. Exiting."
                exit 1
            }
        fi
    fi
else
    echo "➕ Adding Helm repository '$repo_name'..."
    if [ -n "$username" ] && [ -n "$password" ]; then
        retry helm repo add "$repo_name" "$repo_url" --username "$username" --password "$password" || {
            echo "❌ Failed to add Helm repo '$repo_name' with authentication. Exiting."
            exit 1
        }
    else
        retry helm repo add "$repo_name" "$repo_url" || {
            echo "❌ Failed to add Helm repo '$repo_name' without authentication. Exiting."
            exit 1
        }
    fi
fi

    echo "✔️ Helm repository management complete."
}

# Function to fetch and display summary information
display_summary() {
    echo "========================================="
    echo "           📋 Summary - Installations    "
    echo "========================================="

    # Summary of all Helm chart installations (including controller, UI, workers)
    echo "🛠️ **Application Installations Summary**:"

    # Helper function to check Helm release status and list Helm releases
    check_helm_release_status() {
        local release_name=$1
        local namespace=$2
        local kubeconfig_path=$3
        local kubecontext=$4

        echo "-----------------------------------------"
        echo "🚀 **Helm Release: $release_name**"
        if helm status "$release_name" --namespace "$namespace" --kubeconfig "$kubeconfig_path" --kube-context "$kubecontext" >/dev/null 2>&1; then
            echo "✔️ Release '$release_name' in namespace '$namespace' is successfully installed."
            echo "🔍 **Helm List Output**:"
            helm list --namespace "$namespace" --kubeconfig "$kubeconfig_path" --kube-context "$kubecontext" || echo "⚠️ Warning: Failed to list Helm releases in namespace '$namespace'."
        else
            echo "⚠️ Warning: Release '$release_name' in namespace '$namespace' encountered an issue."
        fi
        echo "-----------------------------------------"
    }

    # Kubeslice Controller Installation
    if [ "$ENABLE_INSTALL_CONTROLLER" = "true" ] && [ "$KUBESLICE_CONTROLLER_SKIP_INSTALLATION" = "false" ]; then
        read -r kubeconfig_path kubecontext < <(kubeaccess_precheck \
            "Kubeslice Controller" \
            "$KUBESLICE_CONTROLLER_USE_GLOBAL_KUBECONFIG" \
            "$GLOBAL_KUBECONFIG" \
            "$GLOBAL_KUBECONTEXT" \
            "$KUBESLICE_CONTROLLER_KUBECONFIG" \
            "$KUBESLICE_CONTROLLER_KUBECONTEXT")
        check_helm_release_status "$KUBESLICE_CONTROLLER_RELEASE_NAME" "$KUBESLICE_CONTROLLER_NAMESPACE" "$kubeconfig_path" "$kubecontext"
    else
        echo "⏩ **Kubeslice Controller** installation was skipped or disabled."
    fi

    # Worker Cluster Installations
    if [ "$ENABLE_INSTALL_WORKER" = "true" ]; then
        for ((i = 0; i < ${#KUBESLICE_WORKERS[@]}; i++)); do
            worker_name=$(yq e ".kubeslice_worker_egs[$i].name" "$EGS_INPUT_YAML")
            skip_installation=$(yq e ".kubeslice_worker_egs[$i].skip_installation" "$EGS_INPUT_YAML")
            kubeconfig=$(yq e ".kubeslice_worker_egs[$i].kubeconfig" "$EGS_INPUT_YAML")
            kubecontext=$(yq e ".kubeslice_worker_egs[$i].kubecontext" "$EGS_INPUT_YAML")
            use_global_kubeconfig=$(yq e ".kubeslice_worker_egs[$i].use_global_kubeconfig" "$EGS_INPUT_YAML")
            namespace=$(yq e ".kubeslice_worker_egs[$i].namespace" "$EGS_INPUT_YAML")
            release_name=$(yq e ".kubeslice_worker_egs[$i].release" "$EGS_INPUT_YAML")

            if [ "$skip_installation" = "false" ]; then
                read -r kubeconfig_path kubecontext < <(kubeaccess_precheck \
                    "$worker_name" \
                    "$use_global_kubeconfig" \
                    "$GLOBAL_KUBECONFIG" \
                    "$GLOBAL_KUBECONTEXT" \
                    "$kubeconfig" \
                    "$kubecontext")
                check_helm_release_status "$release_name" "$namespace" "$kubeconfig_path" "$kubecontext"
            else
                echo "⏩ **Worker Cluster '$worker_name'** installation was skipped."
            fi
        done
    else
        echo "⏩ **Worker installation was skipped or disabled.**"
    fi

    echo ""
    echo "╔═════════════════════════════════════════════════════════════════════════════════════╗"
    echo "║                          📋 INSTALLATION SUMMARY & ACCESS DETAILS                 ║"
    echo "╚═════════════════════════════════════════════════════════════════════════════════════╝"
    echo ""

    # Fetch the kubeslice-ui-proxy service information based on service type configuration
    if [ "$ENABLE_INSTALL_UI" = "true" ] && [ "$KUBESLICE_UI_SKIP_INSTALLATION" = "false" ]; then
        echo "🔍 **Service Information for Kubeslice UI**:"
        read -r kubeconfig_path kubecontext < <(kubeaccess_precheck \
            "Kubeslice UI" \
            "$KUBESLICE_UI_USE_GLOBAL_KUBECONFIG" \
            "$GLOBAL_KUBECONFIG" \
            "$GLOBAL_KUBECONTEXT" \
            "$KUBESLICE_CONTROLLER_KUBECONFIG" \
            "$KUBESLICE_CONTROLLER_KUBECONTEXT")

        kubectl get svc kubeslice-ui-proxy -n "$KUBESLICE_UI_NAMESPACE" --kubeconfig "$kubeconfig_path" --context "$kubecontext" || echo "⚠️ Warning: Failed to get services in namespace '$KUBESLICE_UI_NAMESPACE'."

        # Dynamic service type handling based on configuration
        echo ""
        echo "┌─────────────────────────────────────────────────────────────────────────────────────┐"
        echo "│                           🌐 KUBESLICE UI ACCESS INFORMATION                        │"
        echo "├─────────────────────────────────────────────────────────────────────────────────────┤"
        
        if [ "$KUBESLICE_UI_INGRESS_ENABLED" = "true" ]; then
            echo "│ Service Type: 🔀 Ingress                                                            │"
            echo "│ Access URL  : 🔗 https://$KUBESLICE_UI_INGRESS_HOST" | awk '{printf "%-84s│\n", $0}'
            echo "│ Status      : ✅ Ready for external access via Ingress                             │"
        elif [ "$KUBESLICE_UI_PROXY_SERVICE_TYPE" = "LoadBalancer" ]; then
            ui_proxy_url=$(kubectl get svc kubeslice-ui-proxy -n "$KUBESLICE_UI_NAMESPACE" --kubeconfig "$kubeconfig_path" --context "$kubecontext" -o jsonpath='{.status.loadBalancer.ingress[0].hostname}' 2>/dev/null || echo "")
            if [ -z "$ui_proxy_url" ]; then
                ui_proxy_url=$(kubectl get svc kubeslice-ui-proxy -n "$KUBESLICE_UI_NAMESPACE" --kubeconfig "$kubeconfig_path" --context "$kubecontext" -o jsonpath='{.status.loadBalancer.ingress[0].ip}' 2>/dev/null || echo "")
            fi
            echo "│ Service Type: ⚖️  LoadBalancer                                                      │"
            if [ -n "$ui_proxy_url" ]; then
                echo "│ Access URL  : 🔗 https://$ui_proxy_url" | awk '{printf "%-84s│\n", $0}'
                echo "│ Status      : ✅ Ready for external access via LoadBalancer                        │"
            else
                echo "│ Access URL  : ⚠️  LoadBalancer IP/Hostname not yet available                       │"
                echo "│ Status      : ⏳ Waiting for LoadBalancer provisioning...                          │"
            fi
        elif [ "$KUBESLICE_UI_PROXY_SERVICE_TYPE" = "NodePort" ]; then
            # Get external IP addresses and filter for IPv4 only
            node_ip=$(kubectl get nodes --kubeconfig "$kubeconfig_path" --context "$kubecontext" -o jsonpath='{.items[0].status.addresses[?(@.type=="ExternalIP")].address}' 2>/dev/null | tr ' ' '\n' | grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' | head -n1 || echo "")
            if [ -z "$node_ip" ]; then
                # Get internal IP addresses and filter for IPv4 only
                node_ip=$(kubectl get nodes --kubeconfig "$kubeconfig_path" --context "$kubecontext" -o jsonpath='{.items[0].status.addresses[?(@.type=="InternalIP")].address}' 2>/dev/null | tr ' ' '\n' | grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' | head -n1 || echo "")
            fi
            if [ "$KUBESLICE_UI_PROXY_SERVICE_NODEPORT" != "null" ] && [ -n "$KUBESLICE_UI_PROXY_SERVICE_NODEPORT" ]; then
                node_port="$KUBESLICE_UI_PROXY_SERVICE_NODEPORT"
            else
                node_port=$(kubectl get svc kubeslice-ui-proxy -n "$KUBESLICE_UI_NAMESPACE" --kubeconfig "$kubeconfig_path" --context "$kubecontext" -o jsonpath='{.spec.ports[0].nodePort}' 2>/dev/null || echo "")
            fi
            echo "│ Service Type: 🚪 NodePort                                                           │"
            if [ -n "$node_ip" ] && [ -n "$node_port" ]; then
                echo "│ Access URL  : 🔗 https://$node_ip:$node_port" | awk '{printf "%-84s│\n", $0}'
                echo "│ Node IP     : 🖥️  $node_ip" | awk '{printf "%-84s│\n", $0}'
                echo "│ Node Port   : 🔢 $node_port" | awk '{printf "%-84s│\n", $0}'
                echo "│ Status      : ✅ Ready for external access via NodePort                            │"
            else
                echo "│ Access URL  : ⚠️  NodePort access information not available                        │"
                echo "│ Node IP     : 🖥️  ${node_ip:-'Not available'}" | awk '{printf "%-84s│\n", $0}'
                echo "│ Node Port   : 🔢 ${node_port:-'Not available'}" | awk '{printf "%-84s│\n", $0}'
                echo "│ Status      : ❌ NodePort configuration incomplete                                  │"
            fi
        elif [ "$KUBESLICE_UI_PROXY_SERVICE_TYPE" = "ClusterIP" ]; then
            cluster_ip=$(kubectl get svc kubeslice-ui-proxy -n "$KUBESLICE_UI_NAMESPACE" --kubeconfig "$kubeconfig_path" --context "$kubecontext" -o jsonpath='{.spec.clusterIP}' 2>/dev/null || echo "")
            echo "│ Service Type: 🏠 ClusterIP (Internal Only)                                         │"
            if [ -n "$cluster_ip" ]; then
                echo "│ Cluster IP  : 🔗 $cluster_ip:$KUBESLICE_UI_PROXY_SERVICE_PORT" | awk '{printf "%-84s│\n", $0}'
                echo "│ Status      : ✅ Internal cluster access available                                 │"
                echo "├─────────────────────────────────────────────────────────────────────────────────────┤"
            else
                echo "│ Cluster IP  : ⚠️  ClusterIP not available                                          │"
                echo "│ Status      : ❌ Service not accessible                                            │"
            fi
        else
            echo "│ Service Type: ❓ Unknown ($KUBESLICE_UI_PROXY_SERVICE_TYPE)                        │"
            echo "│ Status      : ⚠️  Unsupported service type configuration                           │"
        fi
        
        echo "└─────────────────────────────────────────────────────────────────────────────────────┘"
        echo ""
    else
        echo "⏩ **Kubeslice UI installation was skipped or disabled.**"
    fi

    # Fetch the token for each project provided in the input YAML
    if [ "$ENABLE_PROJECT_CREATION" = "true" ]; then
        echo "┌─────────────────────────────────────────────────────────────────────────────────────┐"
        echo "│                         🔐 KUBESLICE PROJECT ACCESS TOKENS                         │"
        echo "├─────────────────────────────────────────────────────────────────────────────────────┤"
        
        project_count=0
        for project in "${KUBESLICE_PROJECTS[@]}"; do
            IFS="|" read -r project_name project_username <<<"$project"
            token=$(kubectl get secret "kubeslice-rbac-rw-$project_username" -o jsonpath="{.data.token}" -n "kubeslice-$project_name" --kubeconfig "$kubeconfig_path" --context "$kubecontext" 2>/dev/null | base64 --decode || echo "")
            
            if [ $project_count -gt 0 ]; then
                echo "├─────────────────────────────────────────────────────────────────────────────────────┤"
            fi
            
            if [ -n "$token" ]; then
                echo "│ 🔑 TOKEN: ✅ Available                                                              │"
                echo "│                                                                                     │"
                echo "│                                                                                     │"
                echo "├─────────────────────────────────────────────────────────────────────────────────────┤"
                echo "$token"
                echo "├─────────────────────────────────────────────────────────────────────────────────────┤"
                echo "│                                                                                     │"
                echo "│ 💡 USAGE: 📋 COPY THE ABOVE TOKEN AND PASTE IT ON PLACE OF ENTER SERVICE ACCOUNT    |"
                echo "|              TOKEN IN BROWSER :                                                     │"
            else
                echo "│ 🔑 TOKEN: ❌ Not Available                                                          │"
                echo "│ ⚠️  STATUS: Token generation failed or service not ready                            │"
            fi
            
            project_count=$((project_count + 1))
        done
        
        echo "└─────────────────────────────────────────────────────────────────────────────────────┘"
        echo ""
    else
        echo "┌─────────────────────────────────────────────────────────────────────────────────────┐"
        echo "│                         🔐 KUBESLICE PROJECT ACCESS TOKENS                          │"
        echo "├─────────────────────────────────────────────────────────────────────────────────────┤"
        echo "│ ⏩ TOKEN GENERATION: Disabled                                                       │"
        echo "│ 📝 NOTE: Token generation was skipped as project creation is disabled               │"
        echo "└─────────────────────────────────────────────────────────────────────────────────────┘"
        echo ""
    fi

    echo "┌─────────────────────────────────────────────────────────────────────────────────────┐"
    echo "│                            🏁 INSTALLATION SUMMARY COMPLETE                         │"
    echo "├─────────────────────────────────────────────────────────────────────────────────────┤"
    echo "│ ✅ All configured components have been processed.                                   │"
    echo "│ 📋 Access information displayed above for quick reference.                          │"
    echo "│ 🔧 For troubleshooting, check logs in file egs-installer-output.log in current      |"
    echo "|    installation directory and verify service status.                                │"
    echo "│ 📚 Refer to documentation https://docs.avesha.io/documentation/enterprise-egs for   |" 
    echo "|    additional configuration options.                                                │"
    echo "└─────────────────────────────────────────────────────────────────────────────────────┘"
    print_endpoint_setup_notes
}

install_or_upgrade_helm_chart() {
    local skip_installation=$1
    local release_name=$2
    local chart_name=$3
    local namespace=$4
    local specific_use_global_kubeconfig=$5
    local specific_kubeconfig_path=$6
    local specific_kubecontext=$7
    local repo_url=$8
    local username=$9
    local password=${10}
    local values_file=${11}
    local inline_values=${12}
    local image_pull_secret_repo=${13}
    local image_pull_secret_username=${14}
    local image_pull_secret_password=${15}
    local image_pull_secret_email=${16}
    local helm_flags=${17}
    local specific_use_local_charts=${18}
    local local_charts_path=${19}
    local version=${20}
    local verify_install=${21}
    local verify_install_timeout=${22}
    local skip_on_verify_fail=${23}

    echo "-----------------------------------------"
    echo "🚀 Processing Helm chart installation"
    echo "Release Name: $release_name"
    echo "Chart Name: $chart_name"
    echo "Namespace: $namespace"
    echo "-----------------------------------------"

    # Get the directory where the script is located
    local script_dir=$(dirname "$(realpath "$0")")

    # Use kubeaccess_precheck to determine kubeconfig path and context
    read -r kubeconfig_path kubecontext < <(kubeaccess_precheck \
        "$release_name" \
        "$specific_use_global_kubeconfig" \
        "$GLOBAL_KUBECONFIG" \
        "$GLOBAL_KUBECONTEXT" \
        "$specific_kubeconfig_path" \
        "$specific_kubecontext")

    # Print output variables after calling kubeaccess_precheck
    echo "🔧 kubeaccess_precheck - Output Variables: $release_name"
    echo "  🗂️   Kubeconfig Path: $kubeconfig_path"
    echo "  🌐 Kubecontext: $kubecontext"
    echo "-----------------------------------------"

    # Validate the kubecontext if both kubeconfig_path and kubecontext are set and not null
    if [[ -n "$kubeconfig_path" && "$kubeconfig_path" != "null" && -n "$kubecontext" && "$kubecontext" != "null" ]]; then
        echo "🔍 Validating Kubecontext:"
        echo "  🗂️   Kubeconfig Path: $kubeconfig_path"
        echo "  🌐 Kubecontext: $kubecontext"

        validate_kubecontext "$kubeconfig_path" "$kubecontext"
    else
        echo "⚠️ Warning: Either kubeconfig_path or kubecontext is not set or is null."
        echo "  🗂️   Kubeconfig Path: $kubeconfig_path"
        echo "  🌐 Kubecontext: $kubecontext"
        exit 1
    fi

    local context_arg=""
    if [ -n "$kubecontext" ] && [ "$kubecontext" != "null" ]; then
        context_arg="--kube-context $kubecontext"
    fi

    # Create a unique directory for this run relative to the script's directory
    local run_dir="$script_dir/installation-files/run/helm_run_$(date +%Y%m%d_%H%M%S)_${release_name}"
    mkdir -p "$run_dir"
    echo "🗂️  Created run directory: $run_dir"

    echo "🔧 Variables:"
    echo "  skip_installation=$skip_installation"
    echo "  release_name=$release_name"
    echo "  chart_name=$chart_name"
    echo "  namespace=$namespace"
    echo "  specific_use_global_kubeconfig=$specific_use_global_kubeconfig"
    echo "  kubeconfig_path=$kubeconfig_path"
    echo "  kubecontext=$kubecontext"
    echo "  repo_url=$repo_url"
    echo "  username=$username"
    echo "  password=$password"
    echo "  values_file=$values_file"
    echo "  inline_values=$inline_values"
    echo "  image_pull_secret_repo=$image_pull_secret_repo"
    echo "  image_pull_secret_username=$image_pull_secret_username"
    echo "  image_pull_secret_password=$image_pull_secret_password"
    echo "  image_pull_secret_email=$image_pull_secret_email"
    echo "  helm_flags=$helm_flags"
    echo "  specific_use_local_charts=$specific_use_local_charts"
    echo "  local_charts_path=$local_charts_path"
    echo "  version=$version"
    echo "  verify_install=$verify_install"
    echo "  verify_install_timeout=$verify_install_timeout"
    echo "  skip_on_verify_fail=$skip_on_verify_fail"
    echo "-----------------------------------------"

    # Check if installation should be skipped
    if [ "$skip_installation" = "true" ]; then
        echo "⏩ Skipping installation of Helm chart '$chart_name' in namespace '$namespace' as per configuration."
        return
    fi

    # Determine the chart path based on whether local charts are used
    local use_local_charts_effective="${specific_use_local_charts:-$USE_LOCAL_CHARTS}"
    if [ "$use_local_charts_effective" = "true" ]; then
        chart_name="$local_charts_path/$chart_name"
        echo "🗂️  Using local chart at path '$chart_name'..."
    elif [ -n "$repo_url" ]; then
        manage_helm_repo "$repo_url" "$username" "$password"
        chart_name="temp-repo/$chart_name"
    fi

    # Create the namespace if it doesn't exist
    echo "🔍 Checking if namespace '$namespace' exists..."
    kubectl get namespace $namespace --kubeconfig $kubeconfig_path --context $kubecontext || kubectl create namespace $namespace --kubeconfig $kubeconfig_path --context $kubecontext
    echo "✔️ Namespace '$namespace' is ready."

    # Determine if the current release is the KubeSlice controller
    if [[ "$release_name" == *"controller"* ]]; then
        if [ -z "$inline_values" ] || [ "$inline_values" = "{}" ]; then
            echo "⚠️ Warning: Inline values are empty or not provided."
            echo "🔍 Attempting to fetch the cluster endpoint..."

            local cluster_endpoint
            cluster_endpoint=$(get_api_server_url "$kubeconfig_path" "$kubecontext")

            if [ -z "$cluster_endpoint" ]; then
                echo "⚠️ Warning: Failed to fetch cluster endpoint. Proceeding without setting the controller endpoint."
            else
                # Clean and sanitize the endpoint
                cluster_endpoint=$(get_api_server_url "$kubeconfig_path" "$kubecontext")
                # Initialize inline_values with the fetched endpoint
                inline_values=$(echo "{}" | yq e ".kubeslice.controller.endpoint = \"$cluster_endpoint\"" -)
                echo "✔️ Inline values created with fetched cluster endpoint: $cluster_endpoint"
            fi
        elif [ -z "$(echo "$inline_values" | yq e '.kubeslice.controller.endpoint' -)" ]; then
            echo "🔍 No endpoint found in inline values. Attempting to fetch the cluster endpoint..."

            local cluster_endpoint
            cluster_endpoint=$(get_api_server_url "$kubeconfig_path" "$kubecontext")

            if [ -z "$cluster_endpoint" ]; then
                echo "⚠️ Warning: Failed to fetch cluster endpoint. Proceeding without setting the controller endpoint, Manually Pass the value"
                exit 1
            else
                # Clean and sanitize the endpoint
                cluster_endpoint=$(get_api_server_url "$kubeconfig_path" "$kubecontext")
                # Merge the fetched endpoint into the existing inline_values
                inline_values=$(echo "$inline_values" | yq e ".kubeslice.controller.endpoint = \"$cluster_endpoint\"" -)
                echo "✔️ Inline values updated with fetched cluster endpoint: $cluster_endpoint"
            fi
        else
            # Double-check the endpoint actually exists
            local existing_endpoint=$(echo "$inline_values" | yq e '.kubeslice.controller.endpoint' -)
            if [ -z "$existing_endpoint" ]; then
                echo "⚠️ Warning: Detected an empty endpoint in inline values, fetching again."
                local cluster_endpoint
                cluster_endpoint=$(get_api_server_url "$kubeconfig_path" "$kubecontext")

                if [ -z "$cluster_endpoint" ]; then
                    echo "⚠️ Warning: Failed to fetch cluster endpoint. Proceeding without setting the controller endpoint. Manually pass the value in inline values file "
                    exit 1
                else
                    # Clean and sanitize the endpoint
                    cluster_endpoint=$(get_api_server_url "$kubeconfig_path" "$kubecontext")
                    inline_values=$(echo "$inline_values" | yq e ".kubeslice.controller.endpoint = \"$cluster_endpoint\"" -)
                    echo "✔️ Inline values updated with fetched cluster endpoint: $cluster_endpoint"
                fi
            else
                echo "✔️ Endpoint is already provided in inline values. No need to override."
            fi
        fi

        # Final sanity check to ensure inline_values is correctly formed
        echo "🛠 Final inline_values:"
        echo "$inline_values" | yq e
    fi

    # Function to create a values file from inline values, ensuring uniqueness
    create_values_file() {
        local inline_values=$1
        local base_name=$2
        local values_file_path="$run_dir/${base_name}.yaml"
        local counter=1

        # Ensure the file name is unique by appending an incremental number if needed
        while [ -f "$values_file_path" ]; do
            values_file_path="$run_dir/${base_name}_$counter.yaml"
            counter=$((counter + 1))
        done

        # Use yq to parse and create a valid YAML file
        echo "$inline_values" | yq eval -P - >"$values_file_path"

        # Return only the file path
        echo "$values_file_path"
    }

    # Print the entire inline_values for debugging
    echo "🔍 Debugging: Full inline_values content"
    echo "$inline_values"

    # Extract the values from inline_values using yq
    image_pull_secret_repo=$(echo "$inline_values" | yq e '.imagePullSecrets.registry' -)
    image_pull_secret_username=$(echo "$inline_values" | yq e '.imagePullSecrets.username' -)
    image_pull_secret_password=$(echo "$inline_values" | yq e '.imagePullSecrets.password' -)

    # Handle cases where yq might return 'null' or an empty value
    if [ "$image_pull_secret_repo" = "null" ] || [ -z "$image_pull_secret_repo" ]; then
        image_pull_secret_repo=""
    fi

    if [ "$image_pull_secret_username" = "null" ] || [ -z "$image_pull_secret_username" ]; then
        image_pull_secret_username=""
    fi

    if [ "$image_pull_secret_password" = "null" ] || [ -z "$image_pull_secret_password" ]; then
        image_pull_secret_password=""
    fi

    # Debugging print to confirm parsed inline values
    echo "🔍 Debugging: Parsed inline chart values"
    echo "   Parsed Repository: $image_pull_secret_repo"
    echo "   Parsed Username: $image_pull_secret_username"
    echo "   Parsed Password: [Hidden for security]"

    # Determine which image pull secrets to use (global or chart-level)
    # If the inline values exist and are non-empty, use them; otherwise, fall back to global values

    # Check and assign the repository URL
    if [ -n "$image_pull_secret_repo" ]; then
        image_pull_secret_repo_used=$image_pull_secret_repo
        echo "✔️ Using inline repository URL: $image_pull_secret_repo_used"
    else
        image_pull_secret_repo_used=$GLOBAL_IMAGE_PULL_SECRET_REPO
        if [ -n "$image_pull_secret_repo_used" ]; then
            echo "✔️ Using global repository URL: $image_pull_secret_repo_used"
        else
            echo "❌ Error: Repository URL is missing!"
            echo "🔗 You can generate the required image pull secrets using the following URL:"
            echo "   https://avesha.io/kubeslice-registration"
            exit 1
        fi
    fi

    # Check and assign the username
    if [ -n "$image_pull_secret_username" ]; then
        image_pull_secret_username_used=$image_pull_secret_username
        echo "✔️ Using inline username: $image_pull_secret_username_used"
    else
        image_pull_secret_username_used=$GLOBAL_IMAGE_PULL_SECRET_USERNAME
        if [ -n "$image_pull_secret_username_used" ]; then
            echo "✔️ Using global username: $image_pull_secret_username_used"
        else
            echo "ℹ️ No username provided - suitable for public repositories"
            image_pull_secret_username_used=""
        fi
    fi

    # Check and assign the password
    if [ -n "$image_pull_secret_password" ]; then
        image_pull_secret_password_used=$image_pull_secret_password
        echo "✔️ Using inline password: [Hidden for security]"
    else
        image_pull_secret_password_used=$GLOBAL_IMAGE_PULL_SECRET_PASSWORD
        if [ -n "$image_pull_secret_password_used" ]; then
            echo "✔️ Using global password: [Hidden for security]"
        else
            echo "ℹ️ No password provided - suitable for public repositories"
            image_pull_secret_password_used=""
        fi
    fi

    # Final debugging print to confirm values used
    echo "📋 Final values being used:"
    echo "   Repository: $image_pull_secret_repo_used"
    echo "   Username: $image_pull_secret_username_used"
    echo "   Password: [Hidden for security]"

    # Create inline values for imagePullSecrets
    if [ -n "$image_pull_secret_username_used" ] && [ -n "$image_pull_secret_password_used" ]; then
        # Get email from inline values, passed parameter, or global values, default to empty if not provided
        image_pull_secret_email_used=""
        if [ -n "$image_pull_secret_email_inline" ] && [ "$image_pull_secret_email_inline" != "null" ]; then
            image_pull_secret_email_used=$image_pull_secret_email_inline
        elif [ -n "$image_pull_secret_email" ] && [ "$image_pull_secret_email" != "null" ]; then
            image_pull_secret_email_used=$image_pull_secret_email
        elif [ -n "$GLOBAL_IMAGE_PULL_SECRET_EMAIL" ] && [ "$GLOBAL_IMAGE_PULL_SECRET_EMAIL" != "null" ]; then
            image_pull_secret_email_used=$GLOBAL_IMAGE_PULL_SECRET_EMAIL
        fi
        
        image_pull_secrets_inline=$(
            cat <<EOF
global:
  imagePullSecrets:
    create: true
    registry: $image_pull_secret_repo_used
    username: $image_pull_secret_username_used
    password: $image_pull_secret_password_used
    email: "$image_pull_secret_email_used"
EOF
        )
        echo "✅ Image pull secrets configured successfully with credentials."
    else
        image_pull_secrets_inline=""
        echo "ℹ️ No image pull secrets created - suitable for public repositories."
    fi


    # Define the base Helm command
    helm_cmd="helm --namespace $namespace --kubeconfig $kubeconfig_path $context_arg"

    # Determine whether to install or upgrade
    if helm status $release_name --namespace $namespace --kubeconfig $kubeconfig_path $context_arg >/dev/null 2>&1; then
        operation="upgrade"
        echo "🔄 Helm release '$release_name' already exists. Preparing to upgrade..."
    else
        operation="install"
        echo "📦 Helm release '$release_name' does not exist. Preparing to install..."
    fi

    # Construct the Helm command
    helm_cmd="$helm_cmd $operation $release_name $chart_name"

    # Add chart version if specified
    if [ -n "$version" ] && [ "$version" != "null" ]; then
        helm_cmd="$helm_cmd --version $version"
        echo "🗂️  Using chart version: $version"
    fi

    # Add the primary values file if specified and valid
    if [ -n "$values_file" ] && [ "$values_file" != "null" ] && [ -f "$values_file" ]; then
        helm_cmd="$helm_cmd -f $values_file"
        echo "🗂  Using primary values file: $values_file"
    else
        echo "⚠️  Skipping primary values file as it is not valid: $values_file"
    fi

    # Add the imagePullSecrets inline values if they exist
    if [ -n "$image_pull_secrets_inline" ]; then
        image_pull_secrets_file=$(create_values_file "$image_pull_secrets_inline" "generated-imagepullsecret-values")
        helm_cmd="$helm_cmd -f $image_pull_secrets_file"
        echo "🔐 Using imagePullSecrets from $image_pull_secret_repo_used"
    fi

    # Prepare and add inline values if provided (these should be last)
    if [ -n "$inline_values" ] && [ "$inline_values" != "null" ]; then
        inline_values_file=$(create_values_file "$inline_values" "generated-inline-values")
        helm_cmd="$helm_cmd -f $inline_values_file"
        echo "🗂  Using inline values file: $inline_values_file"
    fi

    # Use the merged values file
    if [ -n "$values_file" ] && [ "$values_file" != "null" ] && [ -f "$values_file" ]; then
        helm_cmd="$helm_cmd -f $values_file"
        echo "Using merged values file: $values_file"
    else
        echo "Skipping values file as it is not valid: $values_file"
    fi

    # Append additional Helm flags
    if [ -n "$helm_flags" ] && [ "$helm_flags" != "null" ]; then
        helm_cmd="$helm_cmd $helm_flags"
        echo "🔧 Additional Helm flags: $helm_flags"
    fi

    # Print the final Helm command to be executed
    echo "🔧 Final Helm command: $helm_cmd"

    # Execute the Helm command
    eval $helm_cmd

    # Verify that all pods are running if the flag is enabled
    if [ "$verify_install" = "true" ]; then
        verify_pods_running $namespace $kubeconfig_path $kubecontext $verify_install_timeout $skip_on_verify_fail
    fi

    echo "✅ Helm chart '$release_name' processed successfully in namespace '$namespace'."
    echo ""

    # Remove the temporary Helm repository if added
    if [ "$use_local_charts_effective" != "true" ] && [ -n "$repo_url" ]; then
        helm repo remove temp-repo
    fi

    # Save the values file used in the installation
    if [ -n "$values_file" ] && [ "$values_file" != "null" ] && [ -f "$values_file" ]; then
        cp "$values_file" "$INSTALLATION_FILES_PATH/${release_name}_values.yaml"
    fi

    echo "-----------------------------------------"
    echo "✔️  Completed processing for release: $release_name"
    echo "-----------------------------------------"
    echo "✔️ Helm chart installation or upgrade complete."
}

create_projects_in_controller() {
    echo "🚀 Starting project creation in controller cluster..."

    # Use kubeaccess_precheck to determine kubeconfig path and context
    read -r kubeconfig_path kubecontext < <(kubeaccess_precheck \
        "Kubeslice Controller Project Creation" \
        "$KUBESLICE_CONTROLLER_USE_GLOBAL_KUBECONFIG" \
        "$GLOBAL_KUBECONFIG" \
        "$GLOBAL_KUBECONTEXT" \
        "$KUBESLICE_CONTROLLER_KUBECONFIG" \
        "$KUBESLICE_CONTROLLER_KUBECONTEXT")

    # Print output variables after calling kubeaccess_precheck
    echo "🔧 kubeaccess_precheck - Output Variables: Kubeslice Controller Project Creation "
    echo "  🗂️    Kubeconfig Path: $kubeconfig_path"
    echo "  🌐 Kubecontext: $kubecontext"
    echo "-----------------------------------------"

    # Validate the kubecontext if both kubeconfig_path and kubecontext are set and not null
    if [[ -n "$kubeconfig_path" && "$kubeconfig_path" != "null" && -n "$kubecontext" && "$kubecontext" != "null" ]]; then
        echo "🔍 Validating Kubecontext:"
        echo "  🗂️    Kubeconfig Path: $kubeconfig_path"
        echo "  🌐 Kubecontext: $kubecontext"

        validate_kubecontext "$kubeconfig_path" "$kubecontext"
    else
        echo "⚠️ Warning: Either kubeconfig_path or kubecontext is not set or is null."
        echo "  🗂️    Kubeconfig Path: $kubeconfig_path"
        echo "  🌐 Kubecontext: $kubecontext"
        exit 1
    fi

    local context_arg=""
    if [ -n "$kubecontext" ] && [ "$kubecontext" != "null" ]; then
        context_arg="--context $kubecontext"
    fi

    local namespace="$KUBESLICE_CONTROLLER_NAMESPACE"

    echo "🔧 Variables:"
    echo "  kubeconfig_path=$kubeconfig_path"
    echo "  context_arg=$context_arg"
    echo "  namespace=$namespace"
    echo "-----------------------------------------"

    for project in "${KUBESLICE_PROJECTS[@]}"; do
        IFS="|" read -r project_name project_username <<<"$project"

        echo "-----------------------------------------"
        echo "🚀 Creating project '$project_name' in namespace '$namespace'"
        echo "-----------------------------------------"

        cat <<EOF >"$INSTALLATION_FILES_PATH/${project_name}_project.yaml"
apiVersion: controller.kubeslice.io/v1alpha1
kind: Project
metadata:
  name: $project_name
  namespace: $namespace
spec:
  serviceAccount:
    readWrite:
      - $project_username
EOF

        kubectl apply -f "$INSTALLATION_FILES_PATH/${project_name}_project.yaml" --kubeconfig $kubeconfig_path $context_arg -n $namespace
        echo "🔍 Verifying project '$project_name' creation..."
        kubectl get project.controller.kubeslice.io -n $namespace --kubeconfig $kubeconfig_path $context_arg | grep $project_name

        echo "-----------------------------------------"
        echo "✔️  Project '$project_name' created successfully in namespace '$namespace'."
        echo "-----------------------------------------"
    done
    echo "✔️ Project creation in controller cluster complete."
}

# Function to register clusters in the controller namespace
register_clusters_in_controller() {
    echo "🚀 Starting cluster registration in controller cluster..."

    # Use kubeaccess_precheck to determine kubeconfig path and context
    read -r kubeconfig_path kubecontext < <(kubeaccess_precheck \
        "Kubeslice Controller Cluster Registration" \
        "$KUBESLICE_CONTROLLER_USE_GLOBAL_KUBECONFIG" \
        "$GLOBAL_KUBECONFIG" \
        "$GLOBAL_KUBECONTEXT" \
        "$KUBESLICE_CONTROLLER_KUBECONFIG" \
        "$KUBESLICE_CONTROLLER_KUBECONTEXT")

    # Print output variables after calling kubeaccess_precheck
    echo "🔧 kubeaccess_precheck - Output Variables: Kubeslice Controller Cluster Registration "
    echo "  🗂️     Kubeconfig Path: $kubeconfig_path"
    echo "  🌐 Kubecontext: $kubecontext"
    echo "-----------------------------------------"

    # Validate the kubecontext if both kubeconfig_path and kubecontext are set and not null
    if [[ -n "$kubeconfig_path" && "$kubeconfig_path" != "null" && -n "$kubecontext" && "$kubecontext" != "null" ]]; then
        echo "🔍 Validating Kubecontext:"
        echo "  🗂️     Kubeconfig Path: $kubeconfig_path"
        echo "  🌐 Kubecontext: $kubecontext"

        validate_kubecontext "$kubeconfig_path" "$kubecontext"
    else
        echo "⚠️ Warning: Either kubeconfig_path or kubecontext is not set or is null."
        echo "  🗂️     Kubeconfig Path: $kubeconfig_path"
        echo "  🌐 Kubecontext: $kubecontext"
        exit 1
    fi

    local context_arg=""
    if [ -n "$kubecontext" ] && [ "$kubecontext" != "null" ]; then
        context_arg="--context $kubecontext"
    fi

    local namespace="$KUBESLICE_CONTROLLER_NAMESPACE"

    echo "🔧 Variables:"
    echo "  kubeconfig_path=$kubeconfig_path"
    echo "  context_arg=$context_arg"
    echo "  namespace=$namespace"
    echo "-----------------------------------------"

    for registration in "${KUBESLICE_CLUSTER_REGISTRATIONS[@]}"; do
        IFS="|" read -r cluster_name project_name telemetry_enabled telemetry_endpoint telemetry_provider geo_location_provider geo_location_region <<<"$registration"

        echo "-----------------------------------------"
        echo "🚀 Registering cluster '$cluster_name' in project '$project_name' within namespace '$namespace'"
        echo "-----------------------------------------"

        cat <<EOF >"$INSTALLATION_FILES_PATH/${cluster_name}_cluster.yaml"
apiVersion: controller.kubeslice.io/v1alpha1
kind: Cluster
metadata:
  name: $cluster_name
  namespace: kubeslice-$project_name
spec:
  clusterProperty:
    telemetry:
      enabled: $telemetry_enabled
      endpoint: $telemetry_endpoint
      telemetryProvider: $telemetry_provider
    geoLocation:
      cloudProvider: "$geo_location_provider"
      cloudRegion: "$geo_location_region"
EOF
        set_optional_cluster_properties "$cluster_name" "$INSTALLATION_FILES_PATH/${cluster_name}_cluster.yaml"

        kubectl apply -f "$INSTALLATION_FILES_PATH/${cluster_name}_cluster.yaml" --kubeconfig $kubeconfig_path $context_arg -n kubeslice-$project_name
        echo "🔍 Verifying cluster registration for '$cluster_name'..."
        kubectl get cluster.controller.kubeslice.io -n kubeslice-$project_name --kubeconfig $kubeconfig_path $context_arg | grep $cluster_name

        echo "-----------------------------------------"
        echo "✔️  Cluster '$cluster_name' registered successfully in project '$project_name'."
        echo "-----------------------------------------"
    done
    echo "✔️ Cluster registration in controller cluster complete."
}

# Map cluster_registration[].geoLocation.cloudProvider to a cloud type the EGS UI knows. Edit Cluster only offers
# AWS, GCP, AZURE, ORACLE, AKAMAI (linode), DATACENTER, EDGE, RANCHER, OPENSHIFT, KIND and OTHER; any other value
# (e.g. "k3s") shows as a blank, required field there. Known values pass through unchanged.
normalize_cloud_provider() {
    local provider="$1"
    if [ -z "$provider" ] || [ "$provider" = "null" ]; then
        echo ""
        return
    fi
    case "$(echo "$provider" | tr '[:lower:]' '[:upper:]')" in
        AWS|GCP|AZURE|ORACLE|AKAMAI|LINODE|DATACENTER|EDGE|RANCHER|OPENSHIFT|KIND|OTHER) echo "$provider" ;;
        EKS) echo "AWS" ;;
        GKE) echo "GCP" ;;
        AKS) echo "AZURE" ;;
        OCI|OKE) echo "ORACLE" ;;
        LKE) echo "AKAMAI" ;;
        RKE|RKE2) echo "RANCHER" ;;
        OCP) echo "OPENSHIFT" ;;
        K3S|K8S|KUBEADM|MICROK8S|MINIKUBE|VANILLA|VM|BAREMETAL|BARE-METAL|ONPREM|ON-PREM|ON-PREMISE|ON-PREMISES) echo "DATACENTER" ;;
        *)
            echo "⚠️  cloudProvider '$provider' is not a cloud type the EGS UI knows; registering it as OTHER" >&2
            echo "OTHER"
            ;;
    esac
}

# Cloud regions the EGS UI knows (kubeslice-ui src/constants/AvailabilityZone.json):
# CLOUD|region key|latitude|longitude|aliases (;-separated: display names, and for ORACLE the OCI region IDs).
# The UI places a cluster on the map from geoLocation.latitude/longitude, or else from this region list.
egs_cloud_regions() {
    cat <<'REGIONS'
AWS|us-east-1|37.9268|-78.0249|N. Virginia;US East (N. Virginia)
AWS|us-east-2|40.4173|-82.9071|Ohio;US East (Ohio)
AWS|us-west-1|38.8375|-120.8958|N. California;US West (N. California)
AWS|us-west-2|43.8041|-120.5542|Oregon;US West (Oregon)
AWS|ca-central-1|44.828|-79.6345|Canada;Canada (Central)
AWS|eu-north-1|59.3293|18.0686|Stockholm;EU (Stockholm)
AWS|eu-west-1|53.3498|-6.2603|Ireland;EU (Ireland)
AWS|eu-west-2|51.5072|0.1276|London;EU (London)
AWS|eu-west-3|48.8566|2.3522|Paris;EU (Paris)
AWS|eu-central-1|50.1109|8.6821|Frankfurt;EU (Frankfurt)
AWS|eu-south-1|45.4642|9.19|Milan;EU (Milan)
AWS|af-south-1|-33.9249|18.4241|Cape Town;Africa (Cape Town)
AWS|ap-northeast-1|35.6762|139.6503|Tokyo;Asia Pacific (Tokyo)
AWS|ap-northeast-2|37.5665|126.978|Seoul;Asia Pacific (Seoul)
AWS|ap-northeast-3|34.6937|135.5023|Osaka;Asia Pacific (Osaka-Local)
AWS|ap-southeast-1|1.3521|103.8198|Singapore;Asia Pacific (Singapore)
AWS|ap-southeast-2|-33.8688|151.2093|Sydney;Asia Pacific (Sydney)
AWS|ap-southeast-3|-6.2088|106.8456|Jakarta;Asia Pacific (Jakarta)
AWS|ap-east-1|22.3193|114.1694|Hong Kong;Asia Pacific (Hong Kong)
AWS|ap-south-1|19.076|72.8777|Mumbai;Asia Pacific (Mumbai)
AWS|sa-east-1|23.5558|-46.6396|São Paulo;South America (São Paulo)
AWS|me-south-1|26.0667|50.5577|Bahrain;Middle East (Bahrain)
AWS|cn-north-1|39.9042|116.4074|Beijing;China (Beijing)
AWS|cn-northwest-1|38.4712|106.2587|Ningxia;China (Ningxia)
GCP|asia-east1|24.215288498483577|121.27996830735864|Taiwan
GCP|asia-east2|22.3193|114.1694|Hong Kong
GCP|asia-northeast1|35.6762|139.6503|Tokyo
GCP|asia-northeast2|34.70693593785524|135.5042314902891|Osaka
GCP|asia-northeast3|37.56229581995371|126.97580949475972|Seoul
GCP|asia-south1|19.094526780918528|72.86675776272101|Mumbai
GCP|asia-southeast1|1.3521|103.8198|Singapore
GCP|australia-southeast1|-33.86731404182794|151.18463233263566|Sydney
GCP|europe-north1|60.28289026552736|25.001462931506335|Finland
GCP|europe-west1|50.85422887627607|4.4437897191301285|Belgium
GCP|europe-west2|51.50591213640391|-0.1366236833488265|London
GCP|europe-west3|50.115844410362634|8.674323017207001|Frankfurt
GCP|europe-west4|52.38908637392587|4.812120338129518|Netherlands
GCP|europe-west6|47.377201184936695|8.54460975953265|Zürich
GCP|northamerica-northeast1|45.50552693854712|-73.59778672658479|Montréal
GCP|southamerica-east1|-23.555076719683868|-46.65987588815414|São Paulo
GCP|us-central1|41.66258441071876|-93.70334605557146|Iowa
GCP|us-east1|34.03014568126607|-81.04797664546071|South Carolina
GCP|us-east4|38.89726447390096|-77.19489190318338|Northern Virginia
GCP|us-west1|45.50290897526292|-122.78220186971907|Oregon
GCP|us-west2|34.061128110475146|-118.3087673057764|Los Angeles
GCP|us-west3|40.76176596761604|-111.89473767645073|Salt Lake City
AZURE|brazilsouth|-25.4342|-49.2663|Brazil outh Region
AZURE|canadacentral|62.24|-96.28|Nunavut
AZURE|centralus|38.0998|-86.1586|Iowa
AZURE|eastus|40.7128|-74.006|New York
AZURE|eastus2|41.8781|-87.6298|Chicago
AZURE|southcentralus|29.9511|-90.0715|New Orleans
AZURE|usgovvirginia|36.32|-75.15|Virginia
AZURE|westus2|34.0522|-118.2437|Los Angeles
AZURE|westus3|37.3382|-121.88|San Jose
AZURE|francecentral|47.7982|3.5738|Auxerre
AZURE|germanywestcentral|50.12112775256798|8.685995989891744|Frankfurte
AZURE|northeurope|55.67841046341187|12.568759919456173|Copenhagen
AZURE|norwayeast|59.91856996375858|10.75489905044746|Oslo
AZURE|uksouth|51.50933113947158|-0.13387710154066185|London
AZURE|westeurope|40.42584860987566|-3.7028899215330497|Madrid
AZURE|swedencentral|63.17905380568344|14.63464595427348|Ostersund
AZURE|southafricanorth|-26.189079037339706|28.01633479966963|Johannesburg
AZURE|australiaeast|-27.36235047720562|152.9451006123243|Brisbane
AZURE|centralindia|21.161912695225944|79.05810755296415|Nagpur
AZURE|japaneast|35.697642040374504|139.7470362003654|Tokyo
AZURE|koreacentral|36.341926456595175|127.43139708324996|Daejeon
AZURE|southeastasia|1.3829467668673159|103.81706164860127|Singapore
AZURE|eastasia|31.260705867165463|121.42123432581256|Hong Kong
AZURE|chinanorth3|39.888005215506105|116.51153822630125|Beiging
ORACLE|useast|39.0438|-77.4874|US East
ORACLE|us-ashburn-1|39.0438|-77.4874|US Ashburn
ORACLE|uswest(phoenix)|33.4484|-112.074|US West Phoenix;us-phoenix-1
ORACLE|uswest(sanjose)|37.3382|-121.8863|US West San Jose;us-sanjose-1
ORACLE|canadasoutheast(montreal)|45.5017|-73.5673|Canada Southeast Montreal;ca-montreal-1
ORACLE|canadasoutheast(toronto)|43.65107|-79.347015|Canada Southeast Toronto;ca-toronto-1
ORACLE|uksouth|51.5072|-0.1276|UK South;uk-london-1
ORACLE|ukwest|51.5842|-3.0|UK West;uk-cardiff-1
ORACLE|germanycentral|50.1109|8.6821|Germany Central;eu-frankfurt-1
ORACLE|switzerlandnorth|47.3769|8.5417|Switzerland North;eu-zurich-1
ORACLE|netherlandsnorthwest|52.3676|4.9041|Netherlands Northwest;eu-amsterdam-1
ORACLE|francesouth|43.2965|5.3698|France South;eu-marseille-1
ORACLE|italynorthwest|45.4642|9.19|Italy Northwest;eu-milan-1
ORACLE|swedencentral|59.3293|18.0686|Sweden Central;eu-stockholm-1
ORACLE|saudiarabiawest|21.4858|39.1925|Saudi Arabia West;me-jeddah-1
ORACLE|uaeeast|25.2048|55.2708|UAE East;me-dubai-1
ORACLE|uaecentral|24.4539|54.3773|UAE Central;me-abudhabi-1
ORACLE|israelcentral|31.7683|35.2137|Israel Central;il-jerusalem-1
ORACLE|southafricacentral|-26.2041|28.0473|South Africa Central;af-johannesburg-1
ORACLE|brazileast|-23.5505|-46.6333|Brazil East;sa-saopaulo-1
ORACLE|brazilsoutheast|-23.0263|-46.9819|Brazil Southeast;sa-vinhedo-1
ORACLE|chilecentral|-33.4489|-70.6693|Chile Central;sa-santiago-1
ORACLE|japaneast|35.6762|139.6503|Japan East;ap-tokyo-1
ORACLE|japancentral|34.6937|135.5023|Japan Central;ap-osaka-1
ORACLE|southkoreacentral|37.5665|126.978|South Korea Central;ap-seoul-1
ORACLE|southkoreanorth|37.8813|127.73|South Korea North;ap-chuncheon-1
ORACLE|australiaeast|-33.8688|151.2093|Australia East;ap-sydney-1
ORACLE|australiasoutheast|-37.8136|144.9631|Australia Southeast;ap-melbourne-1
ORACLE|indiawest|19.076|72.8777|India West;ap-mumbai-1
ORACLE|indiasouth|17.385|78.4867|India South;ap-hyderabad-1
ORACLE|singapore|1.3521|103.8198|Singapore;ap-singapore-1
AKAMAI|ap-west|19.07609|72.877426|Mumbai, IN
AKAMAI|ca-central|43.6532|-79.347015|Toronto, CA
AKAMAI|ap-southeast|-33.8688|151.2093|Sydney, AU
AKAMAI|us-iad|38.9072|-77.0369|Washington, DC
AKAMAI|us-ord|41.8781|-87.6298|Chicago, IL
AKAMAI|fr-par|48.8566|2.3522|Paris, FR
AKAMAI|us-sea|47.6061|-122.3328|Seattle, WA
AKAMAI|se-sto|59.3293|18.06886|Stockholm, SE
AKAMAI|jp-osa|34.6937|135.5023|Osaka, JP
AKAMAI|it-mil|45.4642|9.19|Milan, IT
AKAMAI|us-central|32.7767|-96.797|Dallas, TX
AKAMAI|us-west|37.5485|-121.9886|Fremont, CA
AKAMAI|us-southeast|33.7488|-84.3877|Atlanta, GA
AKAMAI|us-east|40.7357|-74.1724|Newark, NJ
AKAMAI|eu-west|51.5072|0.1276|London, UK
AKAMAI|ap-south|1.3521|103.8198|Singapore, SG
AKAMAI|eu-central|50.1109|8.6821|Frankfurt, DE
AKAMAI|ap-northeast|35.6762|139.6503|Tokyo, JP
REGIONS
}

# Resolve a cluster's region for the UI. Prints "cloudRegion|latitude|longitude" (any may be empty).
#   Public clouds (AWS, GCP, AZURE, ORACLE, AKAMAI): the region is matched case/space-insensitively against the
#   region key or an alias (e.g. "East US" -> eastus, "ap-mumbai-1" -> indiawest) and the key is used, with its
#   coordinates as the default location.
#   DATACENTER, EDGE, RANCHER, OPENSHIFT, KIND, OTHER: cloudRegion is "Custom" (what the UI itself sets); if a
#   known region or city name of any cloud is given (e.g. "us-east-1", "Mumbai"), its coordinates are used.
resolve_cloud_region() {
    local provider="$1" region="$2" cloud match
    cloud=$(echo "$provider" | tr '[:lower:]' '[:upper:]')
    [ "$cloud" = "LINODE" ] && cloud="AKAMAI"
    case "$cloud" in
        AWS|GCP|AZURE|ORACLE|AKAMAI) ;;
        "") echo "${region}||"; return ;;
        *) cloud="" ;;
    esac
    match=""
    if [ -n "$region" ] && [ "$region" != "null" ]; then
        match=$(egs_cloud_regions | awk -F'|' -v c="$cloud" -v r="$region" '
            function norm(s) { s = tolower(s); gsub(/[ \t]/, "", s); return s }
            BEGIN { r = norm(r) }
            c != "" && $1 != c { next }
            { n = split($5, a, ";"); hit = (norm($2) == r); for (i = 1; i <= n && !hit; i++) if (norm(a[i]) == r) hit = 1 }
            hit { print $2 "|" $3 "|" $4; exit }')
    fi
    if [ -n "$cloud" ]; then
        if [ -n "$match" ]; then
            echo "$match"
        else
            if [ -n "$region" ] && [ "$region" != "null" ]; then
                echo "⚠️  cloudRegion '$region' is not a $cloud region the EGS UI knows; set geoLocation.latitude/longitude to place the cluster on the map" >&2
            fi
            echo "${region}||"
        fi
    else
        if [ -z "$match" ] && [ -n "$region" ] && [ "$region" != "null" ] && [ "$(echo "$region" | tr '[:upper:]' '[:lower:]')" != "custom" ]; then
            echo "⚠️  cloudRegion '$region' is not a known region or city; set geoLocation.latitude/longitude for the cluster's location" >&2
        fi
        echo "Custom|$(echo "$match" | cut -d'|' -f2-3)"
    fi
}

# Fill the Cluster manifest's location and monitoring from its cluster_registration entry, the way the UI would:
# geoLocation.cloudProvider (mapped to a UI cloud type), cloudRegion (resolved as above), latitude/longitude (given,
# or the region's coordinates) and monitoring.grafanaDashboardBaseURL. Unset values are left out.
set_optional_cluster_properties() {
    local cluster_name="$1" manifest="$2"
    local reg=".cluster_registration[] | select(.cluster_name == \"${cluster_name}\")"
    local provider region latitude longitude grafana r_region r_lat r_long
    provider=$(normalize_cloud_provider "$(yq e "${reg} | .geoLocation.cloudProvider // \"\"" "$EGS_INPUT_YAML" | head -n1)")
    region=$(yq e "${reg} | .geoLocation.cloudRegion // \"\"" "$EGS_INPUT_YAML" | head -n1)
    latitude=$(yq e "${reg} | .geoLocation.latitude // \"\"" "$EGS_INPUT_YAML" | head -n1)
    longitude=$(yq e "${reg} | .geoLocation.longitude // \"\"" "$EGS_INPUT_YAML" | head -n1)
    grafana=$(yq e "${reg} | .monitoring.grafanaDashboardBaseURL // \"\"" "$EGS_INPUT_YAML" | head -n1)
    [ "$latitude" = "null" ] && latitude=""
    [ "$longitude" = "null" ] && longitude=""

    if [ -n "$latitude" ] && [ -n "$longitude" ]; then
        # Location given explicitly: an unknown region name is fine, so no warning.
        IFS='|' read -r r_region r_lat r_long < <(resolve_cloud_region "$provider" "$region" 2>/dev/null)
    else
        IFS='|' read -r r_region r_lat r_long < <(resolve_cloud_region "$provider" "$region")
    fi
    if [ -z "$latitude" ] || [ -z "$longitude" ]; then
        latitude="$r_lat"
        longitude="$r_long"
    fi

    V="$provider" yq e -i '.spec.clusterProperty.geoLocation.cloudProvider = strenv(V)' "$manifest"
    V="$r_region" yq e -i '.spec.clusterProperty.geoLocation.cloudRegion = strenv(V)' "$manifest"
    if [ -n "$latitude" ] && [ -n "$longitude" ]; then
        V="$latitude" yq e -i '.spec.clusterProperty.geoLocation.latitude = strenv(V)' "$manifest"
        V="$longitude" yq e -i '.spec.clusterProperty.geoLocation.longitude = strenv(V)' "$manifest"
    elif [ "$r_region" = "Custom" ]; then
        echo "⚠️  Cluster '$cluster_name' ($provider) has no location; set geoLocation.latitude/longitude (or a known region/city in cloudRegion) to show it in the UI" >&2
    fi
    if [ -n "$grafana" ] && [ "$grafana" != "null" ]; then
        V="$grafana" yq e -i '.spec.clusterProperty.monitoring.grafanaDashboardBaseURL = strenv(V)' "$manifest"
    fi
}

get_prometheus_external_ip() {
    local kubeconfig="$1"
    local kubecontext="$2"
    local namespace="$3"
    local service_name="$4"
    local service_type="$5"

    # Print the input values (redirected to stderr)
    echo "🔧 get_prometheus_external_ip:" >&2
    echo "  🗂️  Kubeconfig: $kubeconfig" >&2
    echo "  🌐 Kubecontext: $kubecontext" >&2
    echo "  📦 Namespace: $namespace" >&2
    echo "  🛠️  Service: $service_name" >&2
    echo "  🔧 Service Type: $service_type" >&2

    service_type_existing=$(kubectl --kubeconfig "$kubeconfig" --context "$kubecontext" get svc -n "$namespace" "$service_name" -o jsonpath='{.spec.type}')

    if [ "$service_type_existing" != "$service_type" ]; then
        echo "${service_name}.${namespace}.svc.cluster.local:9090"
    elif [ "$service_type" = "LoadBalancer" ]; then
        # Try to get IP first
        ip=$(kubectl --kubeconfig "$kubeconfig" --context "$kubecontext" get svc -n "$namespace" "$service_name" -o jsonpath='{.status.loadBalancer.ingress[0].ip}')
        
        # If IP is empty, try to get hostname (common for AWS ELB)
        if [ -z "$ip" ]; then
            ip=$(kubectl --kubeconfig "$kubeconfig" --context "$kubecontext" get svc -n "$namespace" "$service_name" -o jsonpath='{.status.loadBalancer.ingress[0].hostname}')
        fi
        
        # Check if we got either IP or hostname
        if [ -z "$ip" ]; then
            echo "Error: LoadBalancer has no external IP or hostname assigned yet" >&2
            return 1
        fi
        
        echo "$ip:9090"
    elif [ "$service_type" = "NodePort" ]; then
        node_port=$(kubectl --kubeconfig "$kubeconfig" --context "$kubecontext" get svc -n "$namespace" "$service_name" -o jsonpath='{.spec.ports[0].nodePort}')
        
        # Try to get ExternalIP first (IPv4 only)
        node_ip=$(kubectl --kubeconfig "$kubeconfig" --context "$kubecontext" get nodes -o json | jq -r '.items[0].status.addresses[] | select(.type=="ExternalIP") | .address' | grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' | head -n 1)
        
        # If ExternalIP is empty, fall back to InternalIP (IPv4 only)
        if [ -z "$node_ip" ]; then
            node_ip=$(kubectl --kubeconfig "$kubeconfig" --context "$kubecontext" get nodes -o json | jq -r '.items[0].status.addresses[] | select(.type=="InternalIP") | .address' | grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' | head -n 1)
        fi
        
        echo "$node_ip:$node_port"
    elif [ "$service_type" = "ClusterIP" ]; then
        cluster_ip=$(kubectl --kubeconfig "$kubeconfig" --context "$kubecontext" get svc -n "$namespace" "$service_name" -o jsonpath='{.spec.clusterIP}')
        service_port=$(kubectl --kubeconfig "$kubeconfig" --context "$kubecontext" get svc -n "$namespace" "$service_name" -o jsonpath='{.spec.ports[0].port}')
        echo "$cluster_ip:$service_port"
    else
        echo "Unsupported service type: $service_type" >&2
        return 1
    fi
}

get_grafana_external_ip() {
    local kubeconfig="$1"
    local kubecontext="$2"
    local namespace="$3"
    local service_name="$4"
    local service_type="$5"

    # Print the input values (redirected to stderr)
    echo "🔧 get_grafana_external_ip:" >&2
    echo "  🗂️  Kubeconfig: $kubeconfig" >&2
    echo "  🌐 Kubecontext: $kubecontext" >&2
    echo "  📦 Namespace: $namespace" >&2
    echo "  🛠️  Service: $service_name" >&2
    echo "  🔧 Service Type: $service_type" >&2

    service_type_existing=$(kubectl --kubeconfig "$kubeconfig" --context "$kubecontext" get svc -n "$namespace" "$service_name" -o jsonpath='{.spec.type}')

    if [ "$service_type_existing" != "$service_type" ]; then
        echo "defined_service_type_is_not_correct" >&2
        return 1
    elif [ "$service_type" = "LoadBalancer" ]; then
        # Try to get IP first
        ip=$(kubectl --kubeconfig "$kubeconfig" --context "$kubecontext" get svc -n "$namespace" "$service_name" -o jsonpath='{.status.loadBalancer.ingress[0].ip}')
        
        # If IP is empty, try to get hostname (common for AWS ELB)
        if [ -z "$ip" ]; then
            ip=$(kubectl --kubeconfig "$kubeconfig" --context "$kubecontext" get svc -n "$namespace" "$service_name" -o jsonpath='{.status.loadBalancer.ingress[0].hostname}')
        fi
        
        # Check if we got either IP or hostname
        if [ -z "$ip" ]; then
            echo "Error: LoadBalancer has no external IP or hostname assigned yet" >&2
            return 1
        fi
        
        echo "$ip"
    elif [ "$service_type" = "NodePort" ]; then
        node_port=$(kubectl --kubeconfig "$kubeconfig" --context "$kubecontext" get svc -n "$namespace" "$service_name" -o jsonpath='{.spec.ports[0].nodePort}')
        
        # Try to get ExternalIP first (IPv4 only)
        node_ip=$(kubectl --kubeconfig "$kubeconfig" --context "$kubecontext" get nodes -o json | jq -r '.items[0].status.addresses[] | select(.type=="ExternalIP") | .address' | grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' | head -n 1)
        
        # If ExternalIP is empty, fall back to InternalIP (IPv4 only)
        if [ -z "$node_ip" ]; then
            node_ip=$(kubectl --kubeconfig "$kubeconfig" --context "$kubecontext" get nodes -o json | jq -r '.items[0].status.addresses[] | select(.type=="InternalIP") | .address' | grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' | head -n 1)
        fi
        
        echo "$node_ip:$node_port"
    elif [ "$service_type" = "ClusterIP" ]; then
        cluster_ip=$(kubectl --kubeconfig "$kubeconfig" --context "$kubecontext" get svc -n "$namespace" "$service_name" -o jsonpath='{.spec.clusterIP}')
        service_port=$(kubectl --kubeconfig "$kubeconfig" --context "$kubecontext" get svc -n "$namespace" "$service_name" -o jsonpath='{.spec.ports[0].port}')
        echo "$cluster_ip:$service_port"
    else
        echo "Unsupported service type: $service_type" >&2
        return 1
    fi
}

upgrade_cluster_registration(){
    echo "🚀 Starting cluster registration in controller cluster..."

    # Use kubeaccess_precheck to determine kubeconfig path and context
    read -r kubeconfig_path kubecontext < <(kubeaccess_precheck \
        "Kubeslice Controller Cluster Registration" \
        "$KUBESLICE_CONTROLLER_USE_GLOBAL_KUBECONFIG" \
        "$GLOBAL_KUBECONFIG" \
        "$GLOBAL_KUBECONTEXT" \
        "$KUBESLICE_CONTROLLER_KUBECONFIG" \
        "$KUBESLICE_CONTROLLER_KUBECONTEXT")

    # Print output variables after calling kubeaccess_precheck
    echo "🔧 kubeaccess_precheck - Output Variables: Kubeslice Controller Cluster Registration "
    echo "  🗂️     Kubeconfig Path: $kubeconfig_path"
    echo "  🌐 Kubecontext: $kubecontext"
    echo "-----------------------------------------"

    # Validate the kubecontext if both kubeconfig_path and kubecontext are set and not null
    if [[ -n "$kubeconfig_path" && "$kubeconfig_path" != "null" && -n "$kubecontext" && "$kubecontext" != "null" ]]; then
        echo "🔍 Validating Kubecontext:"
        echo "  🗂️     Kubeconfig Path: $kubeconfig_path"
        echo "  🌐 Kubecontext: $kubecontext"

        validate_kubecontext "$kubeconfig_path" "$kubecontext"
    else
        echo "⚠️ Warning: Either kubeconfig_path or kubecontext is not set or is null."
        echo "  🗂️     Kubeconfig Path: $kubeconfig_path"
        echo "  🌐 Kubecontext: $kubecontext"
        exit 1
    fi

    local context_arg=""
    if [ -n "$kubecontext" ] && [ "$kubecontext" != "null" ]; then
        context_arg="--context $kubecontext"
    fi

    local namespace="$KUBESLICE_CONTROLLER_NAMESPACE"

    echo "🔧 Variables:"
    echo "  kubeconfig_path=$kubeconfig_path"
    echo "  context_arg=$context_arg"
    echo "  namespace=$namespace"
    echo "-----------------------------------------"

    for registration in "${KUBESLICE_CLUSTER_REGISTRATIONS[@]}"; do
        IFS="|" read -r cluster_name project_name telemetry_enabled telemetry_endpoint telemetry_provider geo_location_provider geo_location_region <<<"$registration"

        echo "-----------------------------------------"
        echo "🚀 Upgrading Registered cluster '$cluster_name' in project '$project_name' within namespace '$namespace'"
        echo "-----------------------------------------"

        
        kubectl apply -f "$INSTALLATION_FILES_PATH/${cluster_name}_cluster.yaml" --kubeconfig $kubeconfig_path $context_arg -n kubeslice-$project_name
        echo "🔍 Verifying cluster registration for '$cluster_name'..."
        kubectl get cluster.controller.kubeslice.io -n kubeslice-$project_name --kubeconfig $kubeconfig_path $context_arg | grep $cluster_name

        echo "-----------------------------------------"
        echo "✔️  Cluster '$cluster_name' Upgraded successfully in project '$project_name' with telemetry endpoint values."
        echo "-----------------------------------------"
    done
    echo "✔️ Cluster registration upgradation in controller cluster complete."
}

# Function to fetch secrets from the worker clusters and create worker values file
prepare_worker_values_file() {

    for worker_index in "${!KUBESLICE_WORKERS[@]}"; do
        IFS="|" read -r worker_name skip_installation use_global_kubeconfig kubeconfig kubecontext namespace release_name chart_name repo_url username password values_file inline_values image_pull_secret_repo image_pull_secret_username image_pull_secret_password image_pull_secret_email helm_flags verify_install verify_install_timeout skip_on_verify_fail <<<"${KUBESLICE_WORKERS[$worker_index]}"

        # Extract worker-specific values for the new parameters
        worker=$(yq e ".kubeslice_worker_egs[$worker_index]" "$EGS_INPUT_YAML")
        worker_name=$(echo "$worker" | yq e '.name' -)
        skip_installation=$(echo "$worker" | yq e '.skip_installation' -)

        # ── skip_installation guard ─────────────────────────────────────────────
        # Workers flagged skip_installation=true are NOT install targets on this run
        # (e.g. preserved / imported / phantom entries carried in the config). They
        # have no "kubeslice-rbac-worker-<name>" secret on the controller, so
        # continuing here would make this function run
        #   kubectl get secret kubeslice-rbac-worker-<name> ...
        # which returns NotFound and aborts the ENTIRE run before any real worker
        # chart is installed. The install loop already honours skip_installation via
        # install_or_upgrade_helm_chart(); mirror that here and skip values-file
        # preparation for these workers so real workers install unaffected.
        if [ "$skip_installation" = "true" ]; then
            echo "⏩ Skipping worker values-file preparation for '$worker_name' (skip_installation=true)."
            continue
        fi

        use_global_kubeconfig=$(echo "$worker" | yq e '.use_global_kubeconfig' -)
        namespace=$(echo "$worker" | yq e '.namespace' -)
        release_name=$(echo "$worker" | yq e '.release' -)
        chart_name=$(echo "$worker" | yq e '.chart' -)
        values_file=$(echo "$worker" | yq e '.values_file' -)
        helm_flags=$(echo "$worker" | yq e '.helm_flags' -)
        verify_install=$(echo "$worker" | yq e '.verify_install' -)
        verify_install_timeout=$(echo "$worker" | yq e '.verify_install_timeout' -)
        skip_on_verify_fail=$(echo "$worker" | yq e '.skip_on_verify_fail' -)
        version=$(echo "$worker" | yq e '.version' -)
        kubeconfig=$(echo "$worker" | yq e '.kubeconfig' -)
        kubecontext=$(echo "$worker" | yq e '.kubecontext' -)
        specific_use_local_charts=$(echo "$worker" | yq e '.specific_use_local_charts' -)

        if [ "$use_global_kubeconfig" = "true" ]; then
                    kubeconfigname=$(yq e '.global_kubeconfig' "$EGS_INPUT_YAML")
                    kubecontextname=$(yq e '.global_kubecontext' "$EGS_INPUT_YAML")
        else
                kubeconfigname=$(echo "$worker" | yq e '.kubeconfig' -)
                kubecontextname=$(echo "$worker" | yq e '.kubecontext' -)
        fi

        global_auto_fetch_endpoint=$(yq e '.global_auto_fetch_endpoint' "$EGS_INPUT_YAML")
        global_prometheus_namespace=$(yq e '.global_prometheus_namespace' "$EGS_INPUT_YAML")
        global_prometheus_service_name=$(yq e '.global_prometheus_service_name' "$EGS_INPUT_YAML")
        global_prometheus_service_type=$(yq e '.global_prometheus_service_type' "$EGS_INPUT_YAML")
        global_grafana_namespace=$(yq e '.global_grafana_namespace' "$EGS_INPUT_YAML")
        global_grafana_service_name=$(yq e '.global_grafana_service_name' "$EGS_INPUT_YAML")
        global_grafana_service_type=$(yq e '.global_grafana_service_type' "$EGS_INPUT_YAML")



        echo "Worker data testing:"
        echo "$worker" | yq e '.' -

        # Resolve THIS worker's cluster_registration entry by NAME rather than by array
        # position. kubeslice_worker_egs[] and cluster_registration[] are independent lists
        # whose indices need not align (e.g. when preserved/imported workers have no
        # registration entry). A blind positional read/write here previously (a) read the
        # wrong cluster's telemetry and (b) created a brand-new sparse cluster_registration
        # entry with only telemetry.endpoint (cluster_name=null) whenever worker_index
        # exceeded the number of registrations - producing a "null" Cluster that fails the
        # install. Match by name so we only ever touch an existing, correct entry.
        reg_index=$(yq e ".cluster_registration | to_entries | map(select(.value.cluster_name == \"${worker_name}\")) | .[0].key" "$EGS_INPUT_YAML")
        if [ -z "$reg_index" ] || [ "$reg_index" = "null" ]; then
            # No registration entry matches this worker by name. Fall back to the positional
            # entry ONLY if it exists AND already carries a non-null cluster_name; otherwise
            # treat this worker as having no registration (never fabricate one).
            positional_name=$(yq e ".cluster_registration[$worker_index].cluster_name" "$EGS_INPUT_YAML" 2>/dev/null)
            if [ -n "$positional_name" ] && [ "$positional_name" != "null" ]; then
                reg_index="$worker_index"
            else
                reg_index=""
            fi
        fi

        echo "installation path.."
        echo $INSTALLATION_FILES_PATH
        if [ -n "$reg_index" ]; then
            reg_cluster=$(yq e ".cluster_registration[$reg_index]" "$EGS_INPUT_YAML")
            echo "cluster registration data (matched index $reg_index) ..."
            echo "$reg_cluster" | yq e '.' -
            cluster_name=$(yq e ".cluster_registration[$reg_index].cluster_name" "$EGS_INPUT_YAML")
            project_name=$(yq e ".cluster_registration[$reg_index].project_name" "$EGS_INPUT_YAML")
        else
            echo "⚠️  No cluster_registration entry matches worker '${worker_name}' - telemetry/registration updates will be skipped for it."
            reg_cluster=""
            cluster_name=""
            project_name=""
        fi



        local_auto_fetch_endpoint=$(echo "$worker" | yq e '.local_auto_fetch_endpoint' -)

        if [ -z "$local_auto_fetch_endpoint" ] || [ "$local_auto_fetch_endpoint" = "null" ]; then
            auto_fetch_endpoint=$global_auto_fetch_endpoint
        elif [ -z "$global_auto_fetch_endpoint" ] || [ "$global_auto_fetch_endpoint" = "null" ]; then
            auto_fetch_endpoint=$local_auto_fetch_endpoint
        else
            auto_fetch_endpoint=$local_auto_fetch_endpoint
        fi

        echo "local_auto_fetch_endpoint: $local_auto_fetch_endpoint"
        echo "global_auto_fetch_endpoint: $global_auto_fetch_endpoint"
        echo "auto_fetch_endpoint: $auto_fetch_endpoint"

        

        local_prometheus_namespace=$(echo "$worker" | yq e '.local_prometheus_namespace' -)
        if [ -z "$local_prometheus_namespace" ] || [ "$local_prometheus_namespace" = "null" ]; then
            prometheus_namespace=$global_prometheus_namespace
        elif [ -z "$global_prometheus_namespace" ] || [ "$global_prometheus_namespace" = "null" ]; then
            prometheus_namespace=$local_prometheus_namespace
        else
            prometheus_namespace=$local_prometheus_namespace
        fi
        echo "prometheus_namespace: $prometheus_namespace"

        
        local_prometheus_service_name=$(echo "$worker" | yq e '.local_prometheus_service_name' -)
        if [ -z "$local_prometheus_service_name" ] || [ "$local_prometheus_service_name" = "null" ]; then
            prometheus_service_name=$global_prometheus_service_name
        elif [ -z "$global_prometheus_service_name" ] || [ "$global_prometheus_service_name" = "null" ]; then
            prometheus_service_name=$local_prometheus_service_name
        else
            prometheus_service_name=$local_prometheus_service_name
        fi
        echo "prometheus_service_name: $prometheus_service_name"

        

        local_prometheus_service_type=$(echo "$worker" | yq e '.local_prometheus_service_type' -)
        if [ -z "$local_prometheus_service_type" ] || [ "$local_prometheus_service_type" = "null" ]; then
            prometheus_service_type=$global_prometheus_service_type
        elif [ -z "$global_prometheus_service_type" ] || [ "$global_prometheus_service_type" = "null" ]; then
            prometheus_service_type=$local_prometheus_service_type
        else
            prometheus_service_type=$local_prometheus_service_type
        fi
        echo "prometheus_service_type: $prometheus_service_type"


        
        local_grafana_namespace=$(echo "$worker" | yq e '.local_grafana_namespace' -)
        if [ -z "$local_grafana_namespace" ] || [ "$local_grafana_namespace" = "null" ]; then
            grafana_namespace=$global_grafana_namespace
        elif [ -z "$global_grafana_namespace" ] || [ "$global_grafana_namespace" = "null" ]; then
            grafana_namespace=$local_grafana_namespace
        else
            grafana_namespace=$local_grafana_namespace
        fi
        echo "grafana_namespace: $grafana_namespace"


        
        local_grafana_service_name=$(echo "$worker" | yq e '.local_grafana_service_name' -)
        if [ -z "$local_grafana_service_name" ] || [ "$local_grafana_service_name" = "null" ]; then
            grafana_service_name=$global_grafana_service_name
        elif [ -z "$global_grafana_service_name" ] || [ "$global_grafana_service_name" = "null" ]; then
            grafana_service_name=$local_grafana_service_name
        else
            grafana_service_name=$local_grafana_service_name
        fi
        echo "grafana_service_name: $grafana_service_name"

        
        local_grafana_service_type=$(echo "$worker" | yq e '.local_grafana_service_type' -)
        if [ -z "$local_grafana_service_type" ] || [ "$local_grafana_service_type" = "null" ]; then
            grafana_service_type=$global_grafana_service_type
        elif [ -z "$global_grafana_service_type" ] || [ "$global_grafana_service_type" = "null" ]; then
            grafana_service_type=$local_grafana_service_type
        else
            grafana_service_type=$local_grafana_service_type
        fi
        echo "grafana_service_type: $grafana_service_type"

        if [[ "$auto_fetch_endpoint" == "true" && -n "$auto_fetch_endpoint" ]]; then

            if [[ -z "$auto_fetch_endpoint" || -z "$prometheus_namespace" || -z "$prometheus_service_name" || -z "$prometheus_service_type" || -z "$grafana_namespace" || -z "$grafana_service_name" || -z "$grafana_service_type" ]]; then
                    echo "Error: One or more required values are missing. Skipping Prometheus and Grafana endpoint updates."
            else
                prometheus_endpoint=""
                while [ -z "${prometheus_endpoint}" ]; do 
                    prometheus_endpoint="$(get_prometheus_external_ip "${kubeconfigname}" "${kubecontextname}" "${prometheus_namespace}" "${prometheus_service_name}" "${prometheus_service_type}")"
                    sleep 10 
                done

                prometheus_url="http://${prometheus_endpoint}"
                
                
                yq eval ".kubeslice_worker_egs[$worker_index].inline_values.egs.prometheusEndpoint = \"${prometheus_url}\" | del(.null)" --inplace "${EGS_INPUT_YAML}"
                echo "Updated Prometheus endpoint for worker ${worker_name}: ${prometheus_url}"

                # Only update telemetry on an EXISTING, name-matched registration entry.
                # Never write by raw worker_index (that would fabricate a null-named entry).
                if [ -n "$reg_index" ] && [ -n "$cluster_name" ] && [ "$cluster_name" != "null" ]; then
                    yq eval ".cluster_registration[$reg_index].telemetry.endpoint = \"${prometheus_url}\"" --inplace "${EGS_INPUT_YAML}"
                    echo "Updated Prometheus endpoint for cluster  ${cluster_name}: ${prometheus_url}"
                    if [ -f "$INSTALLATION_FILES_PATH/${cluster_name}_cluster.yaml" ]; then
                        sed -i "s|endpoint: .*|endpoint: ${prometheus_url}|" "$INSTALLATION_FILES_PATH/${cluster_name}_cluster.yaml"
                    fi
                else
                    echo "⏩ Skipping cluster telemetry endpoint update for worker '${worker_name}' (no matching cluster_registration entry)."
                fi

                echo "Waiting for Grafana service to get an IP or port for worker..."
                external_ip=""

                while [ -z "${external_ip}" ] ; do 
                    external_ip="$(get_grafana_external_ip "${kubeconfigname}" "${kubecontextname}" "${grafana_namespace}" "${grafana_service_name}" "${grafana_service_type}")"
                    sleep 10 
                done

                grafana_base_url="http://${external_ip}"
                grafana_url="${grafana_base_url}/d/Oxed_c6Wz"
                echo "Grafana URL: ${grafana_url}"

                yq eval ".kubeslice_worker_egs[$worker_index].inline_values.egs.grafanaDashboardBaseUrl = \"${grafana_url}\" | del(.null)" --inplace "${EGS_INPUT_YAML}"

                # The Cluster CR carries the Grafana *base* URL (the UI's Edit Cluster reads it from there and the
                # gateway appends /d/Oxed_c6Wz itself). upgrade_cluster_registration re-applies the file afterwards.
                if [ -n "$reg_index" ] && [ -n "$cluster_name" ] && [ "$cluster_name" != "null" ]; then
                    yq eval ".cluster_registration[$reg_index].monitoring.grafanaDashboardBaseURL = \"${grafana_base_url}\"" --inplace "${EGS_INPUT_YAML}"
                    echo "Updated Grafana dashboard base URL for cluster ${cluster_name}: ${grafana_base_url}"
                    if [ -f "$INSTALLATION_FILES_PATH/${cluster_name}_cluster.yaml" ]; then
                        set_optional_cluster_properties "$cluster_name" "$INSTALLATION_FILES_PATH/${cluster_name}_cluster.yaml"
                    fi
                fi

            fi

        else
            echo "Auto fetch endpoint is not enabled or empty. Skipping Prometheus and Grafana endpoint updates if it is false or please provide proper input if you haven't give any."
        fi


        enable_autofetch_egsagent_endpoint_and_token=$(yq e '.enable_autofetch_egsagent_endpoint_and_token' "$EGS_INPUT_YAML")
        echo "value of enable_autofetch_egsagent_endpoint_and_token: $enable_autofetch_egsagent_endpoint_and_token"

        if [[ "$enable_autofetch_egsagent_endpoint_and_token" == "true" && -n "$enable_autofetch_egsagent_endpoint_and_token" ]]; then

            # Resolve the kubeslice-ui-proxy endpoint for the egsAgent.
            #
            # The egsAgent (egs-agent) connects back to the controller's UI proxy,
            # so its endpoint must point at the kubeslice-ui-proxy Service on the
            # controller cluster (the global kubeconfig).
            #
            # This must also work in --register-worker (separate worker cluster)
            # mode. In that mode the UI is intentionally skipped in THIS run
            # (ENABLE_INSTALL_UI=false / KUBESLICE_UI_SKIP_INSTALLATION=true), but
            # the kubeslice-ui-proxy Service already exists on the controller
            # cluster. We therefore key off the Service's existence rather than
            # whether the UI is being installed in this run, otherwise the egsAgent
            # endpoint is left empty and egs-agent crash-loops with
            # "missing env variable, API_GW_ENDPOINT".
            kubeconfig_path=$(yq e '.global_kubeconfig' "$EGS_INPUT_YAML")
            kubecontext_path=$(yq e '.global_kubecontext' "$EGS_INPUT_YAML")

            # Service details
            namespace="${KUBESLICE_UI_NAMESPACE:-kubeslice-controller}"
            service_name="kubeslice-ui-proxy"

            # Get the service type (empty if the service does not exist on this cluster)
            service_type_existing=$(kubectl --kubeconfig "$kubeconfig_path" --context "$kubecontext_path" get svc -n "$namespace" "$service_name" -o jsonpath='{.spec.type}' 2>/dev/null || echo "")

            if [ -n "$service_type_existing" ]; then
                echo " existing service type is: $service_type_existing"

                ui_proxy_url=""

                if [ "$service_type_existing" = "LoadBalancer" ]; then
                    
                        ui_proxy_url=$(kubectl --kubeconfig "$kubeconfig_path" --context "$kubecontext_path" get svc -n "$namespace" "$service_name" -o jsonpath='{.status.loadBalancer.ingress[0].hostname}' )
                    
                    if [ -z "$ui_proxy_url" ]; then
                        ui_proxy_url=$(kubectl --kubeconfig "$kubeconfig_path" --context "$kubecontext_path" get svc -n "$namespace" "$service_name" -o jsonpath='{.status.loadBalancer.ingress[0].ip}' )
                    fi

                    echo "🔗 LoadBalancer service detected. IP/Hostname: $ui_proxy_url"

                elif [ "$service_type_existing" = "NodePort" ]; then
                    # Get NodePort
                    node_port=$(kubectl --kubeconfig "$kubeconfig_path" --context "$kubecontext_path" get svc -n "$namespace" "$service_name" -o jsonpath='{.spec.ports[0].nodePort}')
                    
                    # Get first node's internal IP
                    node_ip=$(kubectl --kubeconfig "$kubeconfig_path" --context "$kubecontext_path" get nodes -o jsonpath='{.items[0].status.addresses[?(@.type=="InternalIP")].address}')
                    
                    ui_proxy_url="${node_ip}:${node_port}"
                    echo "🔗 NodePort service detected. Node IP and Port: $ui_proxy_url"

                elif [ "$service_type_existing" = "ClusterIP" ]; then
                    # Get ClusterIP and port
                    cluster_ip=$(kubectl --kubeconfig "$kubeconfig_path" --context "$kubecontext_path" get svc -n "$namespace" "$service_name" -o jsonpath='{.spec.clusterIP}')
                    service_port=$(kubectl --kubeconfig "$kubeconfig_path" --context "$kubecontext_path" get svc -n "$namespace" "$service_name" -o jsonpath='{.spec.ports[0].port}')
                    
                    ui_proxy_url="${cluster_ip}:${service_port}"
                    echo "🔗 ClusterIP service detected. Cluster IP and Port: $ui_proxy_url"

                else
                    echo "⚠️  Unsupported kubeslice-ui-proxy service type: '$service_type_existing' - skipping egsAgent endpoint autofetch" >&2
                fi

                # Check if we have a valid URL
                if [ -n "$ui_proxy_url" ]; then
                    echo "🔗 **Updating Kubeslice UI Proxy URL**: https://$ui_proxy_url in values file"
                    yq eval ".kubeslice_worker_egs[$worker_index].inline_values.egsAgent.agentSecret.endpoint = \"https://$ui_proxy_url\" | del(.null)" --inplace "${EGS_INPUT_YAML}"
                else
                    echo "⚠️  Unable to retrieve a valid kubeslice-ui-proxy endpoint - skipping egsAgent endpoint autofetch"
                fi
            else
                echo "⏩ kubeslice-ui-proxy service not found in namespace '$namespace' on the controller cluster - skipping egsAgent endpoint autofetch."
            fi


            if [ "$ENABLE_PROJECT_CREATION" = "true" ]; then
                for project in "${KUBESLICE_PROJECTS[@]}"; do
                    IFS="|" read -r project_name project_username <<<"$project"
                    token=$(kubectl get secret "kubeslice-rbac-rw-$project_username" -o jsonpath="{.data.token}" -n "kubeslice-$project_name" --kubeconfig "$kubeconfig_path" --context "$kubecontext_path" 2>/dev/null | base64 --decode || echo "")
                    if [ -n "$token" ]; then
                        echo "🔑 **updating Token for project '$project_name' (username: $project_username)**: $token in values file"
                        yq eval ".kubeslice_worker_egs[$worker_index].inline_values.egsAgent.agentSecret.key = \"$token\" | del(.null)" --inplace "${EGS_INPUT_YAML}"
                    else
                        echo "⚠️ Warning: Token for project '$project_name' (username: $project_username) not available."
                    fi
                done
            else
                echo "⏩ **Project creation was skipped or disabled.**"
            fi
        
        else
            echo "Auto fetch endpoint and token is not enabled or empty. Skipping egsAgent Endpoint and Token endpoint updates."
        fi
        
        echo "  Extracted values for worker $worker_name:"
        echo "  Worker Name: $worker_name"
        echo "  Skip Installation: $skip_installation"
        echo "  Use Global Kubeconfig: $use_global_kubeconfig"
        echo "  Namespace: $namespace"
        echo "  Release Name: $release_name"
        echo "  Chart Name: $chart_name"
        echo "  Values File: $values_file"
        echo "  Helm Flags: $helm_flags"
        echo "  Verify Install: $verify_install"
        echo "  Verify Install Timeout: $verify_install_timeout"
        echo "  Skip on Verify Fail: $skip_on_verify_fail"
        echo "  Version: $version"
        echo "  kubecontext: $kubecontext"
        echo "  kubeconfig: $kubeconfig"
        echo "  Specific Use Local Charts: $specific_use_local_charts"

        echo "🚀 Fetching controller context"
        # Use kubeaccess_precheck to determine the controller kubeconfig path and context
        read -r controller_kubeconfig_path controller_kubecontext < <(kubeaccess_precheck \
            "Fetching secrets for $worker_name from Kubeslice Controller" \
            "$KUBESLICE_CONTROLLER_USE_GLOBAL_KUBECONFIG" \
            "$GLOBAL_KUBECONFIG" \
            "$GLOBAL_KUBECONTEXT" \
            "$KUBESLICE_CONTROLLER_KUBECONFIG" \
            "$KUBESLICE_CONTROLLER_KUBECONTEXT")

        # Print output variables after calling kubeaccess_precheck
        echo "🔧 kubeaccess_precheck - Output Variables: Controller: Fetching secrets for $worker_name from Kubeslice Controller"
        echo "  🗂️ Kubeconfig Path: $controller_kubeconfig_path"
        echo "  🌐 Kubecontext: $controller_kubecontext"
        echo "-----------------------------------------"

        # Validate the kubecontext if both kubeconfig_path and kubecontext are set and not null
        if [[ -n "$controller_kubeconfig_path" && "$controller_kubeconfig_path" != "null" && -n "$controller_kubecontext" && "$controller_kubecontext" != "null" ]]; then
            echo "🔍 Validating Kubecontext:"
            echo "  🗂️ Kubeconfig Path: $controller_kubeconfig_path"
            echo "  🌐 Kubecontext: $controller_kubecontext"

            validate_kubecontext "$controller_kubeconfig_path" "$controller_kubecontext"
        else
            echo "⚠️ Warning: Either kubeconfig_path or kubecontext is not set or is null."
            echo "  🗂️ Kubeconfig Path: $controller_kubeconfig_path"
            echo "  🌐 Kubecontext: $controller_kubecontext"
            exit 1
        fi

        local controller_context_arg=""
        if [ -n "$controller_kubecontext" ] && [ "$controller_kubecontext" != "null" ]; then
            controller_context_arg="--context $controller_kubecontext"
        fi

        # Use kubeaccess_precheck to determine worker kubeconfig path and context
        read -r kubeconfig_path kubecontext < <(kubeaccess_precheck \
            "$worker_name" \
            "$use_global_kubeconfig" \
            "$GLOBAL_KUBECONFIG" \
            "$GLOBAL_KUBECONTEXT" \
            "$kubeconfig" \
            "$kubecontext")

        # Print output variables after calling kubeaccess_precheck
        echo "🔧 kubeaccess_precheck - Output Variables: Fetching secrets for $worker_name from Kubeslice Controller"
        echo "  🗂️ Kubeconfig Path: $kubeconfig_path"
        echo "  🌐 Kubecontext: $kubecontext"
        echo "-----------------------------------------"

        # Validate the kubecontext if both kubeconfig_path and kubecontext are set and not null
        if [[ -n "$kubeconfig_path" && "$kubeconfig_path" != "null" && -n "$kubecontext" && "$kubecontext" != "null" ]]; then
            echo "🔍 Validating Kubecontext:"
            echo "  🗂️  Kubeconfig Path: $kubeconfig_path"
            echo "  🌐 Kubecontext: $kubecontext"

            validate_kubecontext "$kubeconfig_path" "$kubecontext"
        else
            echo "⚠️ Warning: Either kubeconfig_path or kubecontext is not set or is null."
            echo "  🗂️ Kubeconfig Path: $kubeconfig_path"
            echo "  🌐 Kubecontext: $kubecontext"
            exit 1
        fi

        local context_arg=""
        if [ -n "$kubecontext" ] && [ "$kubecontext" != "null" ]; then
            context_arg="--context $kubecontext"
        fi

        # Extract and output inline values from the EGS input YAML
        inline_values=$(yq e ".kubeslice_worker_egs[$worker_index].inline_values | select(. != null)" "$EGS_INPUT_YAML")
        echo "Inline values extracted for worker $worker_name:"
        echo "$inline_values"

        local secret_name="kubeslice-rbac-worker-$worker_name"
        local controller_secret_file="$INSTALLATION_FILES_PATH/${secret_name}.yaml"
        local worker_endpoint

        # Check for worker endpoint override from CLI (--worker-endpoint flag)
        local worker_endpoint_override
        worker_endpoint_override=$(yq e ".kubeslice_worker_egs[$worker_index].worker_endpoint_override // \"\"" "$EGS_INPUT_YAML")

        # Fetch the secret from the worker cluster
        echo "🔍 Fetching secret '$secret_name' from worker cluster..."

        # Print the command that will be executed
        echo "kubectl get secret $secret_name -n kubeslice-$project_name --kubeconfig $controller_kubeconfig_path $controller_context_arg -o yaml"

        worker_secret=$(kubectl get secret $secret_name -n kubeslice-$project_name --kubeconfig $controller_kubeconfig_path $controller_context_arg -o yaml)

        # Decode the relevant fields from the controller secret
        ca_crt=$(echo "$worker_secret" | yq e '.data["ca.crt"]')
        token=$(echo "$worker_secret" | yq e '.data.token')
        namespace=$(echo "$worker_secret" | yq e '.data.namespace')
        controller_endpoint=$(echo "$worker_secret" | yq e '.data.controllerEndpoint')
        cluster_name=$(echo "$worker_secret" | yq e '.data.clusterName' - | base64 --decode)

        # Determine the cluster endpoint and name
        if [ -n "$inline_values" ] && [ "$inline_values" != "{}" ]; then
            # Check if the cluster object is present and if it's empty
            cluster_object_present=$(echo "$inline_values" | yq e '.cluster // null' -)
            if [ "$cluster_object_present" != "null" ]; then
                # Check if the cluster object is empty
                is_cluster_empty=$(echo "$inline_values" | yq e '.cluster | length == 0' -)
                if [ "$is_cluster_empty" = "true" ]; then
                    echo "Error: The cluster object is present in inline values but is empty."
                    exit 1
                fi
            fi

            inline_clustername=$(echo "$inline_values" | yq e '.cluster.name // null' -)
            inline_endpoint=$(echo "$inline_values" | yq e '.cluster.endpoint // null' -)

            # Ensure the cluster name always matches the one from secrets
            if [ "$inline_clustername" != "null" ] && [ "$inline_clustername" != "$cluster_name" ]; then
                echo "Error: The inline cluster name ($inline_clustername) does not match the expected cluster name ($cluster_name)."
                exit 1
            fi

            # Priority: 1) CLI override (--worker-endpoint) 2) inline_values 3) auto-detect
            if [ -n "$worker_endpoint_override" ]; then
                worker_endpoint="$worker_endpoint_override"
                echo "✔️ Using CLI override for worker endpoint: $worker_endpoint"
            elif [ -z "$inline_endpoint" ] || [ "$inline_endpoint" == "null" ]; then
                echo "🔍 No endpoint found in inline values. Attempting to fetch the worker endpoint..."
                worker_endpoint=$(get_api_server_url "$kubeconfig_path" "$kubecontext")

                if [ -z "$worker_endpoint" ]; then
                    echo "⚠️ Warning: Failed to fetch worker endpoint.Pass the Worker K8s Cluster Api Server endpoint using inline values from input yaml "
                    exit 1
                else
                    worker_endpoint=$(get_api_server_url "$kubeconfig_path" "$kubecontext")
                    echo "✔️ Fetched worker endpoint: $worker_endpoint"
                fi
            else
                worker_endpoint=$inline_endpoint
                echo "✔️ Worker endpoint is provided in inline values: $worker_endpoint"
            fi
        else
            echo "⚠️ Warning: Worker inline values are empty or not provided."

            # Priority: 1) CLI override (--worker-endpoint) 2) auto-detect
            if [ -n "$worker_endpoint_override" ]; then
                worker_endpoint="$worker_endpoint_override"
                echo "✔️ Using CLI override for worker endpoint: $worker_endpoint"
            else
                worker_endpoint=$(get_api_server_url "$kubeconfig_path" "$kubecontext")

                if [ -z "$worker_endpoint" ]; then
                    echo "⚠️ Warning: Failed to fetch worker endpoint. Setting a default value.Pass the Worker K8s Cluster Api Server endpoint using inline values from input yaml "
                    exit 1
                else
                    worker_endpoint=$(get_api_server_url "$kubeconfig_path" "$kubecontext")
                    echo "✔️ Fetched worker endpoint: $worker_endpoint"
                fi
            fi
        fi

        # Ensure the cluster object is properly created in the final values file
        if [ -z "$inline_clustername" ] || [ "$inline_clustername" == "null" ]; then
            inline_clustername="$cluster_name"
        fi

        # Generate the final values file
        echo "🔧 Generating final values file: $INSTALLATION_FILES_PATH/${worker_name}_final_values.yaml"
        cat <<EOF >"$INSTALLATION_FILES_PATH/${worker_name}_final_values.yaml"
controllerSecret:
  namespace: $namespace
  endpoint: $controller_endpoint
  ca.crt: $ca_crt
  token: $token

cluster:
  name: $cluster_name
  endpoint: $worker_endpoint

EOF

        # Append the remaining inline values (excluding the cluster object)
        echo "$inline_values" | yq e 'del(.cluster)' - >>"$INSTALLATION_FILES_PATH/${worker_name}_final_values.yaml"

        echo "✔️ Worker values file prepared and saved as '${worker_name}_final_values.yaml'."
        echo "-----------------------------------------"

    done
    echo "✔️ Worker values file preparation complete."
}

# Function to create a values file from inline values, ensuring uniqueness
create_values_file() {
    local inline_values=$1
    local base_name=$2
    local values_file_path="$run_dir/${base_name}_values.yaml"
    local counter=1

    # Ensure the file name is unique by appending an incremental number if needed
    while [ -f "$values_file_path" ]; do
        values_file_path="$run_dir/${base_name}_$counter.yaml"
        counter=$((counter + 1))
    done

    # Use yq to parse and create a valid YAML file
    echo "$inline_values" | yq eval -P - >"$values_file_path"

    # Return the file path to be used in Helm command
    echo "$values_file_path"
}

# Function to create a unique directory for each run
create_unique_run_dir() {
    local base_dir="$INSTALLATION_FILES_PATH/run"
    local release_name=$1
    local run_dir="$base_dir/helm_run_$(date +%Y%m%d_%H%M%S)_${release_name}"

    mkdir -p "$run_dir"
    echo "$run_dir"
}


# Function to merge inline values and remove duplicates
merge_inline_values() {
    local prepared_values_file=$1
    local inline_values=$2
    local base_name=$3
    local run_dir=$4
    local combined_values_file="$run_dir/${base_name}_combined_values.yaml"

    # Copy the prepared values file to the combined file
    if [ -n "$prepared_values_file" ] && [ -f "$prepared_values_file" ]; then
        cp "$prepared_values_file" "$combined_values_file"
    else
        touch "$combined_values_file"
    fi

    # Merge the inline values into the combined values file
    if [ -n "$inline_values" ]; then
        echo "$inline_values" | yq eval -P - >>"$combined_values_file"

        # Remove duplicates, keeping the first occurrence
        yq eval 'with(.[]; . as $item ireduce({}; . *+ $item))' "$combined_values_file" -o=yaml >"$run_dir/temp_combined_values.yaml"

        # Replace the original combined file with the deduplicated version
        mv "$run_dir/temp_combined_values.yaml" "$combined_values_file"
    fi

    echo "$combined_values_file"
}

# ── Workload endpoint settings ──────────────────────────────────────────────────────────────
# Workload endpoints, service profiles and AI gateways need three values that depend on the
# clusters: the endpoint domain of every worker, the URL of the inference auth server, and the
# endpoint domain the api-gw composes AI gateway URLs with. On OpenShift they are read from the
# clusters, so the config can be left as shipped. With kubeslice_controller_egs.inference_auth_ingress
# the auth URL comes from its host, on any cluster. A value set in the config is never changed. A
# value still missing stops the run in the preflight checks (unless --skip-endpoint-check).
# See docs/Workload-Endpoints-and-Service-Profiles.md.

ENDPOINT_CA_CONFIGMAP="egs-endpoint-ca"
INFERENCE_AUTH_SERVICE="egs-inference-auth-server"
ENDPOINT_SETUP_NOTES=()

# True when a setting was left unset: empty, null or the placeholder the config ships with.
endpoint_setting_unset() {
    case "$1" in
    "" | null | *example.com*) return 0 ;;
    esac
    return 1
}

# Whether clusters answer: one request each (GET /version, which needs no API discovery) that gives up
# after EGS_CONNECT_TIMEOUT. clusters_probe asks the clusters given (as kubeconfig EGS_FS context) all at
# the same time, so the ones that do not answer cost EGS_CONNECT_TIMEOUT once in all, not once each.
# Each answer is kept for the rest of the run in CLUSTER_ACCESS_ERROR: empty when the cluster answers,
# otherwise the last line kubectl printed. An account that may not read /version is told "Forbidden":
# the cluster answered. Call clusters_probe and cluster_reachable as commands (as in "if
# cluster_reachable ...; then"), not inside $(...): the answers are kept in this shell only.
declare -A CLUSTER_ACCESS_ERROR=()
clusters_probe() {
    local pair i rc message
    local -a todo=()
    for pair in "$@"; do
        if [ -z "${CLUSTER_ACCESS_ERROR[$pair]+set}" ]; then
            CLUSTER_ACCESS_ERROR[$pair]="no answer"
            todo+=("$pair")
        fi
    done
    if [ "${#todo[@]}" -eq 0 ]; then
        return 0
    fi
    while read -r i rc message; do
        if [ "$rc" = "0" ]; then
            CLUSTER_ACCESS_ERROR[${todo[$i]}]=""
        else
            CLUSTER_ACCESS_ERROR[${todo[$i]}]="${message:-no answer}"
        fi
    done < <(
        for i in "${!todo[@]}"; do
            (
                rc=0
                message=$(kubectl --kubeconfig "${todo[$i]%%"$EGS_FS"*}" --context "${todo[$i]#*"$EGS_FS"}" \
                    --request-timeout="$EGS_CONNECT_TIMEOUT" get --raw /version 2>&1 >/dev/null) || rc=$?
                if [[ "$message" == *"(Forbidden)"* ]]; then
                    rc=0
                fi
                printf '%s %s %s\n' "$i" "$rc" "$(printf '%s\n' "$message" | grep -v '^[[:space:]]*$' | tail -n 1)"
            ) &
        done
        wait
    )
}
cluster_reachable() {
    clusters_probe "$1$EGS_FS$2"
    [ -z "${CLUSTER_ACCESS_ERROR[$1$EGS_FS$2]}" ]
}

# Prints the OpenShift apps domain of a cluster (apps.<cluster>.<base domain>). Prints nothing on
# other Kubernetes, or when the cluster does not answer.
openshift_apps_domain() {
    kubectl --kubeconfig "$1" --context "$2" --request-timeout=20s \
        get ingresses.config.openshift.io cluster -o jsonpath='{.spec.domain}' 2>/dev/null || true
}

# Prints the domain of the wildcard route that sends workload endpoints to ingress-nginx on a
# cluster, or nothing when there is no such route yet.
wildcard_route_domain() {
    local host
    host=$(kubectl --kubeconfig "$1" --context "$2" --request-timeout=20s \
        get routes.route.openshift.io -A \
        -o jsonpath='{range .items[?(@.spec.wildcardPolicy=="Subdomain")]}{.spec.to.name}{" "}{.spec.host}{"\n"}{end}' \
        2>/dev/null | awk '$1 ~ /ingress-nginx/ { print $2; exit }') || true
    if [ -n "$host" ]; then
        echo "${host#*.}"
    fi
}

# Prints the URL of the route to the inference auth server on the controller cluster, or nothing
# when there is no such route yet.
inference_auth_route_url() {
    local kubeconfig=$1 kubecontext=$2 namespace=$3 line host termination
    line=$(kubectl --kubeconfig "$kubeconfig" --context "$kubecontext" --request-timeout=20s \
        -n "$namespace" get routes.route.openshift.io \
        -o jsonpath="{range .items[?(@.spec.to.name==\"$INFERENCE_AUTH_SERVICE\")]}{.spec.host}{\" \"}{.spec.tls.termination}{\"\\n\"}{end}" \
        2>/dev/null | head -n 1) || true
    read -r host termination <<<"$line" || true
    if [ -n "$host" ]; then
        if [ -n "$termination" ]; then
            echo "https://$host/validate"
        else
            echo "http://$host/validate"
        fi
    fi
}

# Writes one value into the input YAML. The value is passed through the environment so that it
# is never interpreted as a yq expression.
set_config_value() {
    local yaml_file=$1 path=$2 value=$3
    ENDPOINT_VALUE="$value" yq e -i "$path = strenv(ENDPOINT_VALUE)" "$yaml_file"
}

derive_workload_endpoint_settings() {
    local yaml_file=$1
    local controller_namespace="${KUBESLICE_CONTROLLER_NAMESPACE:-kubeslice-controller}"
    [ "$controller_namespace" = "null" ] && controller_namespace="kubeslice-controller"

    echo "-----------------------------------------"
    echo "🔍 Workload endpoint settings: reading the values left unset from the clusters..."

    # Controller cluster: its apps domain and the route to the inference auth server.
    local ctrl_kubeconfig="" ctrl_context="" ctrl_apps_domain="" auth_url="" auth_route_found="false"
    # The installer creates an Ingress for the auth server when the config asks for one: its host
    # gives the URL, on any cluster.
    if auth_ingress_enabled "$yaml_file"; then
        local auth_ingress_host
        auth_ingress_host=$(auth_ingress_setting host "$yaml_file")
        if ! endpoint_setting_unset "$auth_ingress_host" && valid_host_name "$auth_ingress_host"; then
            auth_url="https://$auth_ingress_host/validate"
            auth_route_found="true"
        fi
    fi
    resolve_cluster "$KUBESLICE_CONTROLLER_USE_GLOBAL_KUBECONFIG" "$KUBESLICE_CONTROLLER_KUBECONFIG" "$KUBESLICE_CONTROLLER_KUBECONTEXT"
    ctrl_kubeconfig=$RESOLVED_KUBECONFIG
    ctrl_context=$RESOLVED_CONTEXT
    if [ -n "$ctrl_kubeconfig" ] && [ -n "$ctrl_context" ] && ! cluster_reachable "$ctrl_kubeconfig" "$ctrl_context"; then
        echo "⚠️  Controller cluster (context $ctrl_context): no access, nothing read from it: ${CLUSTER_ACCESS_ERROR[$ctrl_kubeconfig$EGS_FS$ctrl_context]}"
    elif [ -n "$ctrl_kubeconfig" ] && [ -n "$ctrl_context" ]; then
        ctrl_apps_domain=$(openshift_apps_domain "$ctrl_kubeconfig" "$ctrl_context")
        if [ -n "$ctrl_apps_domain" ] && [ -z "$auth_url" ]; then
            auth_url=$(inference_auth_route_url "$ctrl_kubeconfig" "$ctrl_context" "$controller_namespace")
            if [ -n "$auth_url" ]; then
                auth_route_found="true"
            else
                auth_url="https://egs-auth.$ctrl_apps_domain/validate"
            fi
        fi
    fi

    # Worker clusters: the endpoint domain of each, and the auth URL they all call.
    local worker_count i
    local controller_cluster_domain="" first_domain="" auth_url_used="false"
    local not_set=()
    worker_count=$(yq e '.kubeslice_worker_egs | length' "$yaml_file")
    for ((i = 0; i < worker_count; i++)); do
        local name skip use_global kubeconfig kubecontext
        name=$(yq e ".kubeslice_worker_egs[$i].name" "$yaml_file")
        skip=$(yq e ".kubeslice_worker_egs[$i].skip_installation" "$yaml_file")
        if [ "$skip" = "true" ]; then
            continue
        fi
        use_global=$(yq e ".kubeslice_worker_egs[$i].use_global_kubeconfig" "$yaml_file")
        if [ -z "$use_global" ] || [ "$use_global" = "null" ]; then
            use_global="true"
        fi
        kubeconfig=$(yq e ".kubeslice_worker_egs[$i].kubeconfig" "$yaml_file")
        kubecontext=$(yq e ".kubeslice_worker_egs[$i].kubecontext" "$yaml_file")

        local worker_kubeconfig="" worker_context="" apps_domain="" route_domain=""
        resolve_cluster "$use_global" "$kubeconfig" "$kubecontext"
        worker_kubeconfig=$RESOLVED_KUBECONFIG
        worker_context=$RESOLVED_CONTEXT
        if [ -n "$worker_kubeconfig" ] && [ -n "$worker_context" ] && ! cluster_reachable "$worker_kubeconfig" "$worker_context"; then
            echo "⚠️  $name (context $worker_context): no access, nothing read from the cluster: ${CLUSTER_ACCESS_ERROR[$worker_kubeconfig$EGS_FS$worker_context]}"
        elif [ -n "$worker_kubeconfig" ] && [ -n "$worker_context" ]; then
            apps_domain=$(openshift_apps_domain "$worker_kubeconfig" "$worker_context")
            if [ -n "$apps_domain" ]; then
                route_domain=$(wildcard_route_domain "$worker_kubeconfig" "$worker_context")
            fi
        fi

        local domain
        domain=$(yq e ".kubeslice_worker_egs[$i].inline_values.aiops.predictorIngressDomain // \"\"" "$yaml_file")
        if endpoint_setting_unset "$domain"; then
            domain=""
            if [ -n "$route_domain" ]; then
                domain="$route_domain"
            elif [ -n "$apps_domain" ]; then
                # apps.<cluster>.<base domain> -> inference.<cluster>.<base domain>
                domain="inference.${apps_domain#apps.}"
            fi
            if [ -n "$domain" ]; then
                set_config_value "$yaml_file" ".kubeslice_worker_egs[$i].inline_values.aiops.predictorIngressDomain" "$domain"
                echo "✔️ $name: workload endpoint domain set to $domain"
            else
                not_set+=("$name endpoint domain")
                echo "⚠️  $name: workload endpoint domain is not set and could not be read from the cluster."
            fi
        else
            echo "ℹ️  $name: workload endpoint domain kept as configured: $domain"
        fi
        if [ -n "$apps_domain" ] && [ -n "$domain" ] && [ "$route_domain" != "$domain" ]; then
            ENDPOINT_SETUP_NOTES+=("$name: no wildcard route for *.$domain reaches ingress-nginx yet. Workload endpoints on this cluster need it (guide, steps 1 and 2).")
        fi

        local worker_auth_url
        worker_auth_url=$(yq e ".kubeslice_worker_egs[$i].inline_values.aiops.predictorAuthUrl // \"\"" "$yaml_file")
        if endpoint_setting_unset "$worker_auth_url"; then
            if [ -n "$auth_url" ]; then
                set_config_value "$yaml_file" ".kubeslice_worker_egs[$i].inline_values.aiops.predictorAuthUrl" "$auth_url"
                auth_url_used="true"
                echo "✔️ $name: inference auth URL set to $auth_url"
            else
                not_set+=("$name auth URL")
                echo "⚠️  $name: inference auth URL is not set and could not be read from the controller cluster."
            fi
        else
            echo "ℹ️  $name: inference auth URL kept as configured: $worker_auth_url"
        fi

        if [ -n "$domain" ]; then
            if [ -z "$first_domain" ]; then
                first_domain="$domain"
            fi
            if [ -z "$controller_cluster_domain" ] && [ -n "$apps_domain" ] && [ "$apps_domain" = "$ctrl_apps_domain" ]; then
                controller_cluster_domain="$domain"
            fi
        fi
    done

    if [ "$auth_url_used" = "true" ] && [ "$auth_route_found" != "true" ]; then
        local auth_host="${auth_url#https://}"
        auth_host="${auth_host%/validate}"
        ENDPOINT_SETUP_NOTES+=("The inference auth server has no route yet. Once the controller is installed, run: oc -n $controller_namespace create route edge egs-inference-auth --service=$INFERENCE_AUTH_SERVICE --port=http --hostname=$auth_host")
    fi

    # api-gw: the domain AI gateway URLs are composed with. The worker on the controller cluster
    # when there is one, otherwise the first worker.
    if [ "$(yq e '.kubeslice_ui_egs | type' "$yaml_file")" = "!!map" ]; then
        local apigw_domain
        apigw_domain=$(yq e '.kubeslice_ui_egs.inline_values.kubeslice.apigw.workloadEndpointDomain // ""' "$yaml_file")
        if endpoint_setting_unset "$apigw_domain"; then
            apigw_domain="${controller_cluster_domain:-$first_domain}"
            if [ -n "$apigw_domain" ]; then
                set_config_value "$yaml_file" ".kubeslice_ui_egs.inline_values.kubeslice.apigw.workloadEndpointDomain" "$apigw_domain"
                echo "✔️ api-gw: workload endpoint domain set to $apigw_domain"
            else
                not_set+=("api-gw endpoint domain")
                echo "⚠️  api-gw: workload endpoint domain is not set and no worker has one to take it from."
            fi
        else
            echo "ℹ️  api-gw: workload endpoint domain kept as configured: $apigw_domain"
        fi
    fi

    # Private CA of the endpoint certificates: used when the ConfigMap the guide names is there.
    if [ -n "$ctrl_kubeconfig" ] && [ -n "$ctrl_context" ] && cluster_reachable "$ctrl_kubeconfig" "$ctrl_context"; then
        local ca_keys ca_key=""
        ca_keys=$(kubectl --kubeconfig "$ctrl_kubeconfig" --context "$ctrl_context" --request-timeout=20s \
            -n "$controller_namespace" get configmap "$ENDPOINT_CA_CONFIGMAP" \
            -o go-template='{{range $key, $value := .data}}{{$key}}{{"\n"}}{{end}}' 2>/dev/null) || true
        if [ -n "$ca_keys" ]; then
            if echo "$ca_keys" | grep -qx 'ca.crt'; then
                ca_key="ca.crt"
            else
                ca_key=$(echo "$ca_keys" | head -n 1)
            fi
            if [ "$(yq e '.kubeslice_ui_egs | type' "$yaml_file")" = "!!map" ] &&
                endpoint_setting_unset "$(yq e '.kubeslice_ui_egs.inline_values.kubeslice.apigw.vllmRouter.endpointCAConfigMap // ""' "$yaml_file")"; then
                set_config_value "$yaml_file" ".kubeslice_ui_egs.inline_values.kubeslice.apigw.vllmRouter.endpointCAConfigMap" "$ENDPOINT_CA_CONFIGMAP"
                set_config_value "$yaml_file" ".kubeslice_ui_egs.inline_values.kubeslice.apigw.vllmRouter.endpointCAKey" "$ca_key"
                echo "✔️ api-gw: endpoint CA taken from ConfigMap $ENDPOINT_CA_CONFIGMAP (key $ca_key)"
            fi
            if [ "$(yq e '.kubeslice_controller_egs | type' "$yaml_file")" = "!!map" ] &&
                endpoint_setting_unset "$(yq e '.kubeslice_controller_egs.inline_values.egs.gprManager.endpointCAConfigMap // ""' "$yaml_file")"; then
                set_config_value "$yaml_file" ".kubeslice_controller_egs.inline_values.egs.gprManager.endpointCAConfigMap" "$ENDPOINT_CA_CONFIGMAP"
                echo "✔️ gpr-manager: endpoint CA taken from ConfigMap $ENDPOINT_CA_CONFIGMAP"
            fi
        fi
    fi

    # The controller and UI values were read before this ran: read them again.
    KUBESLICE_CONTROLLER_INLINE_VALUES=$(yq e '.kubeslice_controller_egs.inline_values // {}' "$yaml_file")
    KUBESLICE_UI_INLINE_VALUES=$(yq e '.kubeslice_ui_egs.inline_values // {}' "$yaml_file")

    # Without --skip-endpoint-check the preflight checks report these and stop the run.
    if [ "${#not_set[@]}" -gt 0 ] && [ "$SKIP_ENDPOINT_CHECK" = "true" ]; then
        local item list=""
        for item in "${not_set[@]}"; do
            list="${list:+$list, }$item"
        done
        ENDPOINT_SETUP_NOTES+=("Not set, and not readable from the cluster (not OpenShift, or not reachable): $list. Set aiops.predictorIngressDomain, aiops.predictorAuthUrl and kubeslice.apigw.workloadEndpointDomain in $(basename "$yaml_file"): workload endpoints, service profiles and AI gateways do not work until then.")
    fi
    print_endpoint_setup_notes
    echo "-----------------------------------------"
}

# Prints what is still to do for workload endpoints. Called after the values are derived and
# again in the summary at the end of the run.
print_endpoint_setup_notes() {
    if [ "${#ENDPOINT_SETUP_NOTES[@]}" -eq 0 ]; then
        return 0
    fi
    echo "⚠️  Workload endpoints: still to do (docs/Workload-Endpoints-and-Service-Profiles.md)"
    local note
    for note in "${ENDPOINT_SETUP_NOTES[@]}"; do
        echo "    - $note"
    done
}

# ── Ingress for the inference auth server (optional) ────────────────────────────────────────
# kubeslice_controller_egs.inference_auth_ingress in the config: an Ingress on the controller
# cluster that gives the inference auth server a host name the worker clusters can reach, for
# clusters without OpenShift routes. When it is enabled, the workers' aiops.predictorAuthUrl is
# https://<host>/validate unless set in the config.
INFERENCE_AUTH_INGRESS_NAME="egs-inference-auth"

# Prints one setting of kubeslice_controller_egs.inference_auth_ingress, or nothing.
auth_ingress_setting() {
    local value
    value=$(yq e ".kubeslice_controller_egs.inference_auth_ingress.$1 // \"\"" "$2")
    if [ "$value" = "null" ]; then
        value=""
    fi
    echo "$value"
}

auth_ingress_enabled() {
    [ "$(auth_ingress_setting enabled "$1")" = "true" ]
}

auth_ingress_class() {
    local class
    class=$(auth_ingress_setting ingress_class "$1")
    echo "${class:-nginx}"
}

# A host name as an Ingress takes it: lower case, at least one dot.
valid_host_name() {
    [[ "$1" =~ ^[a-z0-9]([-a-z0-9]*[a-z0-9])?(\.[a-z0-9]([-a-z0-9]*[a-z0-9])?)+$ ]]
}

# The name of an IngressClass or a Secret.
valid_object_name() {
    [[ "$1" =~ ^[a-z0-9]([-a-z0-9.]*[a-z0-9])?$ ]]
}

# Creates or updates the Ingress. Called after the controller is installed: its namespace and the
# auth server Service exist by then. A failure is reported in the summary and does not stop the run.
# It routes /validate only (pathType Exact): the workers call nothing else on the auth server, so
# nothing else of it is exposed.
apply_inference_auth_ingress() {
    local yaml_file=$1
    local namespace="$KUBESLICE_CONTROLLER_NAMESPACE" host class tls annotations
    host=$(auth_ingress_setting host "$yaml_file")
    class=$(auth_ingress_class "$yaml_file")
    tls=$(auth_ingress_setting tls_secret "$yaml_file")
    annotations=$(yq e '.kubeslice_controller_egs.inference_auth_ingress.annotations // {}' "$yaml_file")

    echo "-----------------------------------------"
    echo "🔧 Inference auth server: Ingress $INFERENCE_AUTH_INGRESS_NAME for https://$host/validate"
    local kubeconfig="" context=""
    resolve_cluster "$KUBESLICE_CONTROLLER_USE_GLOBAL_KUBECONFIG" "$KUBESLICE_CONTROLLER_KUBECONFIG" "$KUBESLICE_CONTROLLER_KUBECONTEXT"
    kubeconfig=$RESOLVED_KUBECONFIG
    context=$RESOLVED_CONTEXT
    if [ -z "$kubeconfig" ] || [ -z "$context" ]; then
        ENDPOINT_SETUP_NOTES+=("The Ingress for the inference auth server was not created: the kubeconfig or context of the controller cluster in the config does not work.")
        print_endpoint_setup_notes
        return 0
    fi
    if ! kubectl --kubeconfig "$kubeconfig" --context "$context" --request-timeout="$EGS_CONNECT_TIMEOUT" \
        get namespace "$namespace" >/dev/null 2>&1; then
        ENDPOINT_SETUP_NOTES+=("The Ingress for the inference auth server was not created: namespace $namespace does not exist on the controller cluster yet. Run the installer again once the controller is installed.")
        echo "⚠️  Namespace $namespace does not exist on the controller cluster yet: Ingress not created."
        return 0
    fi

    local manifest
    manifest=$(NAME="$INFERENCE_AUTH_INGRESS_NAME" NS="$namespace" HOST="$host" CLASS="$class" \
        SVC="$INFERENCE_AUTH_SERVICE" ANNOTATIONS="$annotations" yq e -n '
        .apiVersion = "networking.k8s.io/v1" |
        .kind = "Ingress" |
        .metadata.name = strenv(NAME) |
        .metadata.namespace = strenv(NS) |
        .metadata.labels."app.kubernetes.io/managed-by" = "egs-installer" |
        .metadata.annotations = (strenv(ANNOTATIONS) | from_yaml) |
        .metadata.annotations |= with_entries(.value |= tostring) |
        .spec.ingressClassName = strenv(CLASS) |
        .spec.rules = [{"host": strenv(HOST), "http": {"paths": [{"path": "/validate", "pathType": "Exact",
            "backend": {"service": {"name": strenv(SVC), "port": {"name": "http"}}}}]}}]')
    if [ -n "$tls" ]; then
        manifest=$(echo "$manifest" | HOST="$host" TLS="$tls" yq e '.spec.tls = [{"hosts": [strenv(HOST)], "secretName": strenv(TLS)}]' -)
    fi
    if echo "$manifest" | kubectl --kubeconfig "$kubeconfig" --context "$context" \
        --request-timeout="$EGS_CONNECT_TIMEOUT" apply -f -; then
        echo "✔️ Inference auth server: https://$host/validate through ingress class $class${tls:+, certificate from secret $tls}"
        echo "ℹ️  $host must resolve to this cluster's ingress controller from every worker cluster (a DNS record, or external-dns)."
    else
        ENDPOINT_SETUP_NOTES+=("The Ingress for the inference auth server could not be created (see the kubectl error above). Workload endpoints reject every API key until https://$host/validate answers.")
        print_endpoint_setup_notes
    fi
    echo "-----------------------------------------"
}

# ── Preflight ────────────────────────────────────────────────────────────────────────────────
# Runs before anything is installed, and stops the run when something the install needs is
# missing:
#   - an answer from each cluster this run works on (one request each, see cluster_reachable).
#     The other checks skip a cluster that does not answer.
#   - the license, when this run installs the controller, creates projects or registers clusters.
#     Without it the controller and UI install, then project creation fails ("Invalid License").
#   - the workload endpoint settings, which the installer can read from the clusters only on
#     OpenShift. Without them endpoints get a domain that does not resolve, and API key checks go
#     to a host that does not exist.
#   - the ingress class the endpoints are served with, on every worker cluster, and on the
#     controller cluster for the auth server Ingress when the config asks for one. Also that no
#     other Ingress there has rules for the auth server's host.
# --skip-license-check and --skip-endpoint-check turn the last two off. Cluster access has no
# skip option: a run cannot work on a cluster that does not answer.
EGS_LICENSE_SECRET="egs-license-file"
ENDPOINT_INGRESS_CLASS="nginx"
PREFLIGHT_FAILURES=()
PREFLIGHT_ACCESS_FAILED="false"
PREFLIGHT_LICENSE_FAILED="false"
PREFLIGHT_ENDPOINT_FAILED="false"

# preflight_fail <access|license|endpoint> <message>
preflight_fail() {
    PREFLIGHT_FAILURES+=("$2")
    case "$1" in
    access) PREFLIGHT_ACCESS_FAILED="true" ;;
    license) PREFLIGHT_LICENSE_FAILED="true" ;;
    *) PREFLIGHT_ENDPOINT_FAILED="true" ;;
    esac
}

# Every cluster this run works on must answer, or the run stops here and not partway through:
# the controller cluster when this run installs the controller, creates projects, registers
# clusters, prepares worker values or creates the auth server Ingress; the UI cluster when it
# installs the UI; each worker cluster it installs. One line per cluster, naming what it is for.
preflight_clusters() {
    local yaml_file=$1 name use_global kubeconfig kubecontext skip component key index=0
    local -a components=() order=()
    local -A used_for=()
    if { [ "$ENABLE_INSTALL_CONTROLLER" = "true" ] && [ "$SKIP_CONTROLLER_INSTALL" != "true" ] &&
        [ "$KUBESLICE_CONTROLLER_SKIP_INSTALLATION" != "true" ]; } ||
        { [ "$ENABLE_PROJECT_CREATION" = "true" ] && [ "$SKIP_PROJECT_CREATION" != "true" ]; } ||
        { [ "$ENABLE_CLUSTER_REGISTRATION" = "true" ] && [ "$SKIP_CLUSTER_REGISTRATION" != "true" ]; } ||
        { [ "$ENABLE_PREPARE_WORKER_VALUES_FILE" = "true" ] && [ "$SKIP_PREPARE_WORKER_VALUES" != "true" ]; } ||
        auth_ingress_enabled "$yaml_file"; then
        components+=("controller$EGS_FS$KUBESLICE_CONTROLLER_USE_GLOBAL_KUBECONFIG$EGS_FS$KUBESLICE_CONTROLLER_KUBECONFIG$EGS_FS$KUBESLICE_CONTROLLER_KUBECONTEXT")
    fi
    if [ "$ENABLE_INSTALL_UI" = "true" ] && [ "$SKIP_UI_INSTALL" != "true" ] &&
        [ "$KUBESLICE_UI_SKIP_INSTALLATION" != "true" ]; then
        components+=("UI$EGS_FS$KUBESLICE_UI_USE_GLOBAL_KUBECONFIG$EGS_FS$KUBESLICE_UI_KUBECONFIG$EGS_FS$KUBESLICE_UI_KUBECONTEXT")
    fi
    if [ "$ENABLE_INSTALL_WORKER" = "true" ] && [ "$SKIP_WORKER_INSTALL" != "true" ]; then
        while IFS=$EGS_FS read -r _ name use_global kubeconfig kubecontext skip; do
            index=$((index + 1))
            if [ "$skip" != "true" ]; then
                components+=("${name:-kubeslice_worker_egs[$((index - 1))]}$EGS_FS$use_global$EGS_FS$kubeconfig$EGS_FS$kubecontext")
            fi
        done < <(config_cluster_entries "$yaml_file" kubeslice_worker_egs)
    fi

    for component in "${components[@]}"; do
        IFS=$EGS_FS read -r name use_global kubeconfig kubecontext <<<"$component"
        resolve_cluster "$use_global" "$kubeconfig" "$kubecontext"
        if [ -z "$RESOLVED_KUBECONFIG" ] || [ -z "$RESOLVED_CONTEXT" ]; then
            preflight_fail access "$name: the kubeconfig or context set for it in the config does not work (the context must be in the kubeconfig file)."
            continue
        fi
        key="$RESOLVED_KUBECONFIG$EGS_FS$RESOLVED_CONTEXT"
        if [ -z "${used_for[$key]+set}" ]; then
            order+=("$key")
        fi
        used_for[$key]="${used_for[$key]:+${used_for[$key]}, }$name"
    done

    clusters_probe "${order[@]}"
    for key in "${order[@]}"; do
        if [ -z "${CLUSTER_ACCESS_ERROR[$key]}" ]; then
            echo "✔️ Cluster of context ${key#*"$EGS_FS"} answers (${used_for[$key]})"
        else
            preflight_fail access "No access to the cluster of context ${key#*"$EGS_FS"} ($(get_api_server_url "${key%%"$EGS_FS"*}" "${key#*"$EGS_FS"}" 2>/dev/null)), used for ${used_for[$key]}: ${CLUSTER_ACCESS_ERROR[$key]}"
        fi
    done
}

# Asks, all at the same time, every cluster that the workload endpoint settings and the preflight
# checks read (see clusters_probe): the controller cluster, the UI cluster when this run installs the
# UI, and each worker cluster. The lookups that follow use the answers.
preflight_probe_clusters() {
    local yaml_file=$1 use_global kubeconfig kubecontext skip
    local -a pairs=()
    resolve_cluster "$KUBESLICE_CONTROLLER_USE_GLOBAL_KUBECONFIG" "$KUBESLICE_CONTROLLER_KUBECONFIG" \
        "$KUBESLICE_CONTROLLER_KUBECONTEXT"
    if [ -n "$RESOLVED_KUBECONFIG" ]; then
        pairs+=("$RESOLVED_KUBECONFIG$EGS_FS$RESOLVED_CONTEXT")
    fi
    if [ "$ENABLE_INSTALL_UI" = "true" ] && [ "$SKIP_UI_INSTALL" != "true" ] &&
        [ "$KUBESLICE_UI_SKIP_INSTALLATION" != "true" ]; then
        resolve_cluster "$KUBESLICE_UI_USE_GLOBAL_KUBECONFIG" "$KUBESLICE_UI_KUBECONFIG" "$KUBESLICE_UI_KUBECONTEXT"
        if [ -n "$RESOLVED_KUBECONFIG" ]; then
            pairs+=("$RESOLVED_KUBECONFIG$EGS_FS$RESOLVED_CONTEXT")
        fi
    fi
    while IFS=$EGS_FS read -r _ _ use_global kubeconfig kubecontext skip; do
        if [ "$skip" = "true" ]; then
            continue
        fi
        resolve_cluster "$use_global" "$kubeconfig" "$kubecontext"
        if [ -n "$RESOLVED_KUBECONFIG" ]; then
            pairs+=("$RESOLVED_KUBECONFIG$EGS_FS$RESOLVED_CONTEXT")
        fi
    done < <(config_cluster_entries "$yaml_file" kubeslice_worker_egs)
    clusters_probe "${pairs[@]}"
}

# Prints "found", "missing" or the error, for an IngressClass on a cluster.
ingress_class_state() {
    local out
    if out=$(kubectl --kubeconfig "$1" --context "$2" --request-timeout="$EGS_CONNECT_TIMEOUT" \
        get ingressclass "$3" -o name 2>&1); then
        echo "found"
    elif echo "$out" | grep -q 'NotFound'; then
        echo "missing"
    else
        echo "$out" | tail -n 1
    fi
}

# Prints namespace/name and paths of each Ingress on a cluster, other than the installer's own,
# with rules for this host; or "error: <kubectl error>" when Ingresses cannot be listed.
auth_host_ingresses() {
    local out err_file err
    err_file=$(mktemp)
    # stderr apart from the JSON: kubectl and credential plugins can print warnings there.
    if ! out=$(kubectl --kubeconfig "$1" --context "$2" --request-timeout="$EGS_CONNECT_TIMEOUT" \
        get ingress -A -o json 2>"$err_file"); then
        err=$(grep -v '^[[:space:]]*$' "$err_file" | tail -n 1)
        rm -f "$err_file"
        echo "error: ${err:-kubectl get ingress failed}"
        return 0
    fi
    rm -f "$err_file"
    printf '%s\n' "$out" | jq -r --arg host "$3" --arg own "$KUBESLICE_CONTROLLER_NAMESPACE/$INFERENCE_AUTH_INGRESS_NAME" '
        .items[]
        | select((.metadata.namespace + "/" + .metadata.name) != $own)
        | [.spec.rules[]? | select(.host == $host)] as $rules
        | select($rules | length > 0)
        | [$rules[].http.paths[]? | (.path // "/")] as $paths
        | "\(.metadata.namespace)/\(.metadata.name) (\(if ($paths | length) == 0 then "no paths" else "paths: " + ($paths | unique | join(", ")) end))"' ||
        echo "error: the list of Ingresses could not be read"
}

preflight_license() {
    local needed="false"
    if [ "$ENABLE_INSTALL_CONTROLLER" = "true" ] && [ "$KUBESLICE_CONTROLLER_SKIP_INSTALLATION" != "true" ] &&
        [ "$SKIP_CONTROLLER_INSTALL" != "true" ]; then
        needed="true"
    fi
    if [ "$ENABLE_PROJECT_CREATION" = "true" ] && [ "$SKIP_PROJECT_CREATION" != "true" ]; then
        needed="true"
    fi
    if [ "$ENABLE_CLUSTER_REGISTRATION" = "true" ] && [ "$SKIP_CLUSTER_REGISTRATION" != "true" ]; then
        needed="true"
    fi
    if [ "$needed" != "true" ]; then
        return 0
    fi
    if [ "$SKIP_LICENSE_CHECK" = "true" ]; then
        echo "⏭️  License: not checked (--skip-license-check)"
        return 0
    fi

    local namespace="$KUBESLICE_CONTROLLER_NAMESPACE" kubeconfig="" context="" out expiration
    resolve_cluster "$KUBESLICE_CONTROLLER_USE_GLOBAL_KUBECONFIG" "$KUBESLICE_CONTROLLER_KUBECONFIG" "$KUBESLICE_CONTROLLER_KUBECONTEXT"
    kubeconfig=$RESOLVED_KUBECONFIG
    context=$RESOLVED_CONTEXT
    if [ -z "$kubeconfig" ] || [ -z "$context" ] || ! cluster_reachable "$kubeconfig" "$context"; then
        return 0 # reported by the cluster access check
    fi
    local kc="kubectl --kubeconfig $kubeconfig --context $context"
    if out=$(kubectl --kubeconfig "$kubeconfig" --context "$context" --request-timeout="$EGS_CONNECT_TIMEOUT" \
        -n "$namespace" get secret "$EGS_LICENSE_SECRET" -o jsonpath='{.data.license-expiration}' 2>&1); then
        echo "✔️ License: secret $EGS_LICENSE_SECRET found in namespace $namespace"
        expiration=$(printf '%s' "$out" | base64 --decode 2>/dev/null || true)
        if [[ "$expiration" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2} ]] &&
            [[ "${expiration:0:19}" < "$(date -u +%Y-%m-%dT%H:%M:%S)" ]]; then
            echo "⚠️  License: expired on $expiration. If the controller refuses it, request a new license (docs/EGS-License-Setup.md)."
        fi
    elif echo "$out" | grep -q 'NotFound'; then
        local fingerprint
        fingerprint=$(kubectl --kubeconfig "$kubeconfig" --context "$context" --request-timeout="$EGS_CONNECT_TIMEOUT" \
            get namespace kube-system -o jsonpath='{.metadata.creationTimestamp}{.metadata.uid}' 2>/dev/null || true)
        preflight_fail license "License: no secret $EGS_LICENSE_SECRET in namespace $namespace on the controller cluster (context $context). Without it the controller and UI install, then project creation fails with \"Invalid License\".
      1. The fingerprint of this cluster is ${fingerprint:-(not readable)}. Get it with:
         $kc get namespace kube-system -o=jsonpath='{.metadata.creationTimestamp}{.metadata.uid}{\"\\n\"}'
      2. Request a license for it at https://avesha.io/egs-registration (docs/EGS-License-Setup.md).
      3. Apply it: $kc create namespace $namespace
                   $kc apply -f egs-license.yaml -n $namespace"
    else
        preflight_fail license "License: cannot read secret $EGS_LICENSE_SECRET in namespace $namespace on the controller cluster (context $context): $(echo "$out" | tail -n 1)"
    fi
}

preflight_endpoints() {
    local yaml_file=$1
    if [ "$SKIP_ENDPOINT_CHECK" = "true" ]; then
        echo "⏭️  Workload endpoint settings and ingress class: not checked (--skip-endpoint-check)"
        return 0
    fi
    local unset_text="empty or still the example.com placeholder, and the installer reads it from the clusters only on OpenShift"
    local value

    # Workers this run installs.
    local worker_domain_failures=0
    if [ "$ENABLE_INSTALL_WORKER" = "true" ] && [ "$SKIP_WORKER_INSTALL" != "true" ]; then
        local worker_count i
        worker_count=$(yq e '.kubeslice_worker_egs | length' "$yaml_file")
        for ((i = 0; i < worker_count; i++)); do
            local name use_global kubeconfig kubecontext
            name=$(yq e ".kubeslice_worker_egs[$i].name" "$yaml_file")
            if [ "$(yq e ".kubeslice_worker_egs[$i].skip_installation" "$yaml_file")" = "true" ]; then
                continue
            fi
            value=$(yq e ".kubeslice_worker_egs[$i].inline_values.aiops.predictorIngressDomain // \"\"" "$yaml_file")
            if endpoint_setting_unset "$value"; then
                worker_domain_failures=$((worker_domain_failures + 1))
                preflight_fail endpoint "$name: aiops.predictorIngressDomain is $unset_text. Set it to the endpoint domain of this cluster: *.<domain> must resolve to its ingress-nginx, with a certificate for it."
            fi
            value=$(yq e ".kubeslice_worker_egs[$i].inline_values.aiops.predictorAuthUrl // \"\"" "$yaml_file")
            if endpoint_setting_unset "$value"; then
                preflight_fail endpoint "$name: aiops.predictorAuthUrl is $unset_text. Set it to https://<auth-host>/validate, the inference auth server on the controller cluster, or enable kubeslice_controller_egs.inference_auth_ingress to have the installer expose it."
            fi

            use_global=$(yq e ".kubeslice_worker_egs[$i].use_global_kubeconfig" "$yaml_file")
            if [ -z "$use_global" ] || [ "$use_global" = "null" ]; then
                use_global="true"
            fi
            kubeconfig=$(yq e ".kubeslice_worker_egs[$i].kubeconfig" "$yaml_file")
            kubecontext=$(yq e ".kubeslice_worker_egs[$i].kubecontext" "$yaml_file")
            local worker_kubeconfig="" worker_context="" state
            resolve_cluster "$use_global" "$kubeconfig" "$kubecontext"
            worker_kubeconfig=$RESOLVED_KUBECONFIG
            worker_context=$RESOLVED_CONTEXT
            if [ -z "$worker_kubeconfig" ] || [ -z "$worker_context" ] ||
                ! cluster_reachable "$worker_kubeconfig" "$worker_context"; then
                continue # reported by the cluster access check
            fi
            state=$(ingress_class_state "$worker_kubeconfig" "$worker_context" "$ENDPOINT_INGRESS_CLASS")
            case "$state" in
            found)
                echo "✔️ $name: IngressClass $ENDPOINT_INGRESS_CLASS found"
                ;;
            missing)
                if [ "$(yq e ".kubeslice_worker_egs[$i].inline_values.\"ingress-nginx\".enabled // false" "$yaml_file")" = "true" ]; then
                    echo "ℹ️  $name: IngressClass $ENDPOINT_INGRESS_CLASS not there yet; the worker chart installs it (ingress-nginx.enabled: true)"
                else
                    preflight_fail endpoint "$name: no IngressClass \"$ENDPOINT_INGRESS_CLASS\" on this cluster. Workload endpoints are served by ingress-nginx with this class: install it (docs/Workload-Endpoints-and-Service-Profiles.md, step 1), or set ingress-nginx.enabled: true in this worker's inline_values to install the one bundled with the worker chart."
                fi
                ;;
            *)
                preflight_fail endpoint "$name: cannot check IngressClass $ENDPOINT_INGRESS_CLASS: $state"
                ;;
            esac
        done
    fi

    # The api-gw composes AI gateway URLs with an endpoint domain. The installer takes it from the
    # workers, so it is missing on its own only when no worker in the config has a domain.
    if [ "$ENABLE_INSTALL_UI" = "true" ] && [ "$KUBESLICE_UI_SKIP_INSTALLATION" != "true" ] &&
        [ "$SKIP_UI_INSTALL" != "true" ] && [ "$worker_domain_failures" -eq 0 ] &&
        [ "$(yq e '.kubeslice_ui_egs | type' "$yaml_file")" = "!!map" ]; then
        value=$(yq e '.kubeslice_ui_egs.inline_values.kubeslice.apigw.workloadEndpointDomain // ""' "$yaml_file")
        if endpoint_setting_unset "$value"; then
            preflight_fail endpoint "api-gw: kubeslice_ui_egs.inline_values.kubeslice.apigw.workloadEndpointDomain is empty or still the example.com placeholder, and no worker in the config has a domain to take it from. Set it to the endpoint domain of the worker cluster the AI gateways run on."
        fi
    fi

    # The Ingress for the inference auth server, when the config asks for one.
    if auth_ingress_enabled "$yaml_file"; then
        local host class tls
        host=$(auth_ingress_setting host "$yaml_file")
        class=$(auth_ingress_class "$yaml_file")
        tls=$(auth_ingress_setting tls_secret "$yaml_file")
        if endpoint_setting_unset "$host" || ! valid_host_name "$host"; then
            preflight_fail endpoint "kubeslice_controller_egs.inference_auth_ingress.host is \"$host\": set it to the host name the worker clusters reach the inference auth server at, in lower case (for example egs-auth.inference.yourdomain.com)."
        fi
        if ! valid_object_name "$class"; then
            preflight_fail endpoint "kubeslice_controller_egs.inference_auth_ingress.ingress_class is not a valid name: \"$class\"."
        fi
        if [ -n "$tls" ] && ! valid_object_name "$tls"; then
            preflight_fail endpoint "kubeslice_controller_egs.inference_auth_ingress.tls_secret is not a valid name: \"$tls\"."
        fi
        local ctrl_kubeconfig="" ctrl_context="" state others other
        resolve_cluster "$KUBESLICE_CONTROLLER_USE_GLOBAL_KUBECONFIG" "$KUBESLICE_CONTROLLER_KUBECONFIG" "$KUBESLICE_CONTROLLER_KUBECONTEXT"
        ctrl_kubeconfig=$RESOLVED_KUBECONFIG
        ctrl_context=$RESOLVED_CONTEXT
        if [ -z "$ctrl_kubeconfig" ] || [ -z "$ctrl_context" ] || ! cluster_reachable "$ctrl_kubeconfig" "$ctrl_context"; then
            return 0 # reported by the cluster access check
        fi
        # One Ingress per auth host: ingress-nginx refuses a second Ingress with the same host and
        # path, and one left in place keeps serving what it routes (all of the auth server, for "/").
        if ! endpoint_setting_unset "$host" && valid_host_name "$host"; then
            others=$(auth_host_ingresses "$ctrl_kubeconfig" "$ctrl_context" "$host")
            if [[ "$others" == error:* ]]; then
                echo "ℹ️  Controller cluster: other Ingresses for $host not checked, cannot list Ingresses (${others#error: })"
            elif [ -n "$others" ]; then
                while IFS= read -r other; do
                    preflight_fail endpoint "Controller cluster: Ingress $other also has rules for $host. With inference_auth_ingress enabled the installer creates $KUBESLICE_CONTROLLER_NAMESPACE/$INFERENCE_AUTH_INGRESS_NAME for this host (path /validate only): delete ${other%% *} first, or keep it and set inference_auth_ingress.enabled: false (aiops.predictorAuthUrl must then be set for each worker)."
                done <<<"$others"
            fi
        fi
        if valid_object_name "$class"; then
            state=$(ingress_class_state "$ctrl_kubeconfig" "$ctrl_context" "$class")
            case "$state" in
            found)
                echo "✔️ Controller cluster: IngressClass $class found (inference auth server Ingress)"
                ;;
            missing)
                preflight_fail endpoint "Controller cluster: no IngressClass \"$class\" for the inference auth server Ingress. Install an ingress controller with this class, or set kubeslice_controller_egs.inference_auth_ingress.ingress_class to the class of the one there."
                ;;
            *)
                preflight_fail endpoint "Controller cluster: cannot check IngressClass $class: $state"
                ;;
            esac
        fi
    fi
}

run_preflight_checks() {
    local yaml_file=$1
    echo "🔎 Preflight checks: cluster access, license, workload endpoint settings, ingress class"
    PREFLIGHT_FAILURES=()
    preflight_clusters "$yaml_file"
    preflight_license
    preflight_endpoints "$yaml_file"
    if [ "${#PREFLIGHT_FAILURES[@]}" -gt 0 ]; then
        echo "❌ Preflight checks failed, so nothing was installed by this run:"
        local failure
        for failure in "${PREFLIGHT_FAILURES[@]}"; do
            echo "  - $failure"
        done
        echo "  Fix these in $(basename "$yaml_file") or on the clusters, then run again."
        if [ "$PREFLIGHT_ACCESS_FAILED" = "true" ]; then
            echo "  Cluster access: check the kubeconfig and context set for these clusters, and that this"
            echo "  machine reaches their API servers. For a slow link, set EGS_CONNECT_TIMEOUT (for example 30s)."
        fi
        if [ "$PREFLIGHT_ENDPOINT_FAILED" = "true" ]; then
            echo "  Endpoint settings: docs/Workload-Endpoints-and-Service-Profiles.md. To install without"
            echo "  workload endpoints (they do not work until these are set), add --skip-endpoint-check."
        fi
        if [ "$PREFLIGHT_LICENSE_FAILED" = "true" ]; then
            echo "  License: docs/EGS-License-Setup.md. To skip this check, add --skip-license-check."
        fi
        echo "-----------------------------------------"
        exit 1
    fi
    echo "✔️ Preflight checks passed"
    echo "-----------------------------------------"
}

# Separates the fields of the records below (config entries, kubeconfig and context pairs): a control
# character, so no value in the config (a name, a kubeconfig path, a context) can contain it.
EGS_FS=$'\x1f'

# One line per entry of the config sections named, all read with a single yq call, the fields
# separated by EGS_FS: section, name, use_global_kubeconfig, kubeconfig, kubecontext, skip_installation.
# A section that is a map (kubeslice_controller_egs, kubeslice_ui_egs) is one entry. A field that is
# not set gives an empty value; a section that is missing or empty gives no line.
config_cluster_entries() {
    local yaml_file=$1 section fields expr=""
    shift
    for section in "$@"; do
        fields="[\"$section\", (.name // .appname // \"\"), .use_global_kubeconfig, (.kubeconfig // \"\"), (.kubecontext // \"\"), .skip_installation] | join(strenv(EGS_FS))"
        expr+="${expr:+, }(.$section | select(tag == \"!!seq\") | .[] | $fields), (.$section | select(tag == \"!!map\") | $fields)"
    done
    EGS_FS="$EGS_FS" yq e "$expr" "$yaml_file" | grep -v '^[[:space:]]*$' || true
}

# The kubeconfig and context that kubeaccess_precheck picks for a component, worked out once per
# (use_global_kubeconfig, kubeconfig, kubecontext) and kept for the run. Sets RESOLVED_KUBECONFIG and
# RESOLVED_CONTEXT, both empty when the kubeconfig or context set in the config does not work. Call
# it as a command, not inside $(...), so that the answer is kept in this shell.
declare -A EGS_RESOLVED=()
resolve_cluster() {
    local use_global=$1 kubeconfig=$2 kubecontext=$3 key resolved_kubeconfig="" resolved_context=""
    if [ -z "$use_global" ] || [ "$use_global" = "null" ]; then
        use_global="true"
    fi
    if [ "$kubeconfig" = "null" ]; then
        kubeconfig=""
    fi
    if [ "$kubecontext" = "null" ]; then
        kubecontext=""
    fi
    key="$use_global$EGS_FS$kubeconfig$EGS_FS$kubecontext"
    if [ -z "${EGS_RESOLVED[$key]+set}" ]; then
        read -r resolved_kubeconfig resolved_context < <(kubeaccess_precheck "cluster" "$use_global" \
            "$GLOBAL_KUBECONFIG" "$GLOBAL_KUBECONTEXT" "$kubeconfig" "$kubecontext" false 2>/dev/null) || true
        EGS_RESOLVED[$key]="$resolved_kubeconfig$EGS_FS$resolved_context"
    fi
    RESOLVED_KUBECONFIG=${EGS_RESOLVED[$key]%%"$EGS_FS"*}
    RESOLVED_CONTEXT=${EGS_RESOLVED[$key]#*"$EGS_FS"}
}

# The locks a run takes (see egs_lock_acquire): its directory, the global cluster, and the cluster of
# every entry in the config sections named, whether or not this run uses that entry. Sets
# EGS_LOCK_KEYS. Call it as a command, so that the clusters it works out stay known for the run.
config_lock_keys() {
    local yaml_file=$1 use_global kubeconfig kubecontext pair key
    local -A pair_seen=()
    shift
    EGS_LOCK_KEYS=("directory $BASE_PATH")
    pair_seen["$GLOBAL_KUBECONFIG$EGS_FS$GLOBAL_KUBECONTEXT"]=1
    key=$(egs_cluster_lock_key "$GLOBAL_KUBECONFIG" "$GLOBAL_KUBECONTEXT") || true
    if [ -n "$key" ]; then
        EGS_LOCK_KEYS+=("$key")
    fi
    while IFS=$EGS_FS read -r _ _ use_global kubeconfig kubecontext _; do
        resolve_cluster "$use_global" "$kubeconfig" "$kubecontext"
        pair="$RESOLVED_KUBECONFIG$EGS_FS$RESOLVED_CONTEXT"
        if [ -z "$RESOLVED_KUBECONFIG" ] || [ -n "${pair_seen[$pair]+set}" ]; then
            continue
        fi
        pair_seen[$pair]=1
        key=$(egs_cluster_lock_key "$RESOLVED_KUBECONFIG" "$RESOLVED_CONTEXT") || true
        if [ -n "$key" ]; then
            EGS_LOCK_KEYS+=("$key")
        fi
    done < <(config_cluster_entries "$yaml_file" "$@")
}

# Initialize skip flags with default values
SKIP_PRECHECKS="false"
SKIP_CONTROLLER_INSTALL="false"
SKIP_UI_INSTALL="false"
SKIP_PROJECT_CREATION="false"
SKIP_CLUSTER_REGISTRATION="false"
SKIP_PREPARE_WORKER_VALUES="false"
SKIP_WORKER_INSTALL="false"
SKIP_ENDPOINT_CHECK="false"
SKIP_LICENSE_CHECK="false"
PREFLIGHT_ONLY="false"

# Parse command-line arguments for options
while [[ "$#" -gt 0 ]]; do
    case $1 in
    --input-yaml)
        EGS_INPUT_YAML="$2"
        shift
        ;;
    --skip-prechecks)
        SKIP_PRECHECKS="true"
        ;;
    --skip-controller-install)
        SKIP_CONTROLLER_INSTALL="true"
        ;;
    --skip-ui-install)
        SKIP_UI_INSTALL="true"
        ;;
    --skip-project-creation)
        SKIP_PROJECT_CREATION="true"
        ;;
    --skip-cluster-registration)
        SKIP_CLUSTER_REGISTRATION="true"
        ;;
    --skip-prepare-worker-values)
        SKIP_PREPARE_WORKER_VALUES="true"
        ;;
    --skip-worker-install)
        SKIP_WORKER_INSTALL="true"
        ;;
    --skip-endpoint-check)
        SKIP_ENDPOINT_CHECK="true"
        ;;
    --skip-license-check)
        SKIP_LICENSE_CHECK="true"
        ;;
    --preflight-only)
        PREFLIGHT_ONLY="true"
        ;;
    --help)
        echo "Usage: $0 --input-yaml <yaml_file> [options]"
        echo "Options:"
        echo "  --input-yaml <yaml_file>            Path to the input configuration YAML file."
        echo "  --skip-prechecks                    Skip Kubeslice pre-checks."
        echo "  --skip-controller-install           Skip Kubeslice Controller installation."
        echo "  --skip-ui-install                   Skip Kubeslice UI installation."
        echo "  --skip-project-creation             Skip project creation in the controller cluster."
        echo "  --skip-cluster-registration         Skip cluster registration in the controller cluster."
        echo "  --skip-prepare-worker-values        Skip preparation of worker values files."
        echo "  --skip-worker-install               Skip worker installation."
        echo "  --skip-endpoint-check               Install even when the workload endpoint settings are missing"
        echo "                                      (endpoint domain, auth URL, ingress class). Endpoints do not"
        echo "                                      work until they are set."
        echo "  --skip-license-check                Do not check for the license secret on the controller cluster."
        echo "  --preflight-only                    Run the checks, then stop without installing anything."
        echo "                                      Like a full run, it first writes into the config any unset"
        echo "                                      endpoint setting it can work out: on OpenShift, and each"
        echo "                                      worker's auth URL when inference_auth_ingress is enabled."
        echo ""
        echo "Before installing anything the installer checks that each cluster answers, the license, the"
        echo "workload endpoint settings and the ingress class, and stops when one is missing. One run at a"
        echo "time per cluster: a run stops while another run on this machine works on one of its clusters."
        echo "  --help                              Display this help message."
        exit 0
        ;;
    *)
        echo "Unknown parameter passed: $1"
        echo "Use --help for usage information."
        exit 1
        ;;
    esac
    shift
done

# Validation for input-yaml flag
if [ -z "$EGS_INPUT_YAML" ]; then
    echo "❌ Error: --input-yaml flag is required."
    echo "Use --help for usage information."
    exit 1
fi

# Releases the locks this run takes (see egs_lock_acquire), however it ends.
trap egs_lock_release EXIT

# If an input YAML file is provided, parse it
if [ -n "$EGS_INPUT_YAML" ]; then
    echo "📂 Parsing input YAML file: $EGS_INPUT_YAML"
    # Run prerequisite checks if precheck is enabled
    prerequisite_check
    if command -v yq &>/dev/null; then
        parse_yaml "$EGS_INPUT_YAML"
        echo "🔍 Calling validate_paths..."
        validate_paths
        # One run at a time per cluster and per directory. --preflight-only changes nothing on the
        # clusters (it only fills in the config), so it takes the directory lock only.
        if [ "$PREFLIGHT_ONLY" = "true" ]; then
            egs_lock_acquire "directory $BASE_PATH"
        else
            config_lock_keys "$EGS_INPUT_YAML" kubeslice_controller_egs kubeslice_ui_egs kubeslice_worker_egs
            egs_lock_acquire "${EGS_LOCK_KEYS[@]}"
        fi
        # Ask every cluster the next two steps read, all at the same time.
        preflight_probe_clusters "$EGS_INPUT_YAML"
        # The config ships with placeholder endpoint settings. Fill them in from the clusters
        # where that is possible, and say what is still to do.
        derive_workload_endpoint_settings "$EGS_INPUT_YAML"
        # Stop before installing anything when the license or an endpoint setting is missing.
        run_preflight_checks "$EGS_INPUT_YAML"
        if [ "$PREFLIGHT_ONLY" = "true" ]; then
            echo "✔️ --preflight-only: checks done, nothing installed."
            exit 0
        fi
    else
        echo "❌ yq command not found. Please install yq to use the --input-yaml option."
        exit 1
    fi
fi

# Run Kubeslice pre-checks if enabled
if [ "$KUBESLICE_PRECHECK" = "true" ]  && [ "$SKIP_PRECHECKS" != "true" ]; then
    echo "🚀 Running Kubeslice pre-checks..."
    kubeslice_pre_check
fi


# Process kubeslice-controller installation if enabled
if [ "$ENABLE_INSTALL_CONTROLLER" = "true" ] && [ "$SKIP_CONTROLLER_INSTALL" != "true" ]; then
    echo "🚀 Installing or upgrading Kubeslice Controller..."
    install_or_upgrade_helm_chart "$KUBESLICE_CONTROLLER_SKIP_INSTALLATION" "$KUBESLICE_CONTROLLER_RELEASE_NAME" "$KUBESLICE_CONTROLLER_CHART_NAME" "$KUBESLICE_CONTROLLER_NAMESPACE" "$KUBESLICE_CONTROLLER_USE_GLOBAL_KUBECONFIG" "$KUBESLICE_CONTROLLER_KUBECONFIG" "$KUBESLICE_CONTROLLER_KUBECONTEXT" "$KUBESLICE_CONTROLLER_REPO_URL" "$KUBESLICE_CONTROLLER_USERNAME" "$KUBESLICE_CONTROLLER_PASSWORD" "$KUBESLICE_CONTROLLER_VALUES_FILE" "$KUBESLICE_CONTROLLER_INLINE_VALUES" "$KUBESLICE_CONTROLLER_IMAGE_PULL_SECRET_REPO" "$KUBESLICE_CONTROLLER_IMAGE_PULL_SECRET_USERNAME" "$KUBESLICE_CONTROLLER_IMAGE_PULL_SECRET_PASSWORD" "$KUBESLICE_CONTROLLER_IMAGE_PULL_SECRET_EMAIL" "$KUBESLICE_CONTROLLER_HELM_FLAGS" "$USE_LOCAL_CHARTS" "$LOCAL_CHARTS_PATH" "$KUBESLICE_CONTROLLER_VERSION" "$KUBESLICE_CONTROLLER_VERIFY_INSTALL" "$KUBESLICE_CONTROLLER_VERIFY_INSTALL_TIMEOUT" "$KUBESLICE_CONTROLLER_SKIP_ON_VERIFY_FAIL"
fi

# The Ingress for the inference auth server, when the config asks for one.
if auth_ingress_enabled "$EGS_INPUT_YAML"; then
    apply_inference_auth_ingress "$EGS_INPUT_YAML"
fi

# Process kubeslice-ui installation if enabled
if [ "$ENABLE_INSTALL_UI" = "true" ] && [ "$SKIP_UI_INSTALL" != "true" ]; then
    echo "🚀 Installing or upgrading Kubeslice UI..."
    install_or_upgrade_helm_chart "$KUBESLICE_UI_SKIP_INSTALLATION" "$KUBESLICE_UI_RELEASE_NAME" "$KUBESLICE_UI_CHART_NAME" "$KUBESLICE_UI_NAMESPACE" "$KUBESLICE_UI_USE_GLOBAL_KUBECONFIG" "$KUBESLICE_UI_KUBECONFIG" "$KUBESLICE_UI_KUBECONTEXT" "$KUBESLICE_UI_REPO_URL" "$KUBESLICE_UI_USERNAME" "$KUBESLICE_UI_PASSWORD" "$KUBESLICE_UI_VALUES_FILE" "$KUBESLICE_UI_INLINE_VALUES" "$KUBESLICE_UI_IMAGE_PULL_SECRET_REPO" "$KUBESLICE_UI_IMAGE_PULL_SECRET_USERNAME" "$KUBESLICE_UI_IMAGE_PULL_SECRET_PASSWORD" "$KUBESLICE_UI_IMAGE_PULL_SECRET_EMAIL" "$KUBESLICE_UI_HELM_FLAGS" "$USE_LOCAL_CHARTS" "$LOCAL_CHARTS_PATH" "$KUBESLICE_UI_VERSION" "$KUBESLICE_UI_VERIFY_INSTALL" "$KUBESLICE_UI_VERIFY_INSTALL_TIMEOUT" "$KUBESLICE_UI_SKIP_ON_VERIFY_FAIL"
fi

# Create projects in the controller cluster before deploying workers
if [ "$ENABLE_PROJECT_CREATION" = "true" ] && [ "$SKIP_PROJECT_CREATION" != "true" ];  then
    echo "🚀 Creating projects in the controller cluster..."
    create_projects_in_controller
fi

# Register clusters in the controller cluster after projects have been created
if [ "$ENABLE_CLUSTER_REGISTRATION" = "true" ] && [ "$SKIP_CLUSTER_REGISTRATION" != "true" ];  then
    echo "🚀 Registering clusters in the controller cluster..."
    register_clusters_in_controller
fi

if [ "$ENABLE_PREPARE_WORKER_VALUES_FILE" = "true" ]  && [ "$SKIP_PREPARE_WORKER_VALUES" != "true" ]; then
    echo "🚀 Preparing worker values file for: $worker_name"
    prepare_worker_values_file
fi

if [ "$ENABLE_CLUSTER_REGISTRATION" = "true" ] && [ "$SKIP_CLUSTER_REGISTRATION" != "true" ];  then
    echo "🚀 Upgrading registered clusters in the controller cluster with telemetry endpoint..."
    upgrade_cluster_registration
fi

# Inside the loop where you process each worker
if [ "$ENABLE_INSTALL_WORKER" = "true" ] && [ "$SKIP_WORKER_INSTALL" != "true" ]; then
    for worker_index in "${!KUBESLICE_WORKERS[@]}"; do
        IFS="|" read -r worker_name skip_installation use_global_kubeconfig kubeconfig kubecontext namespace release_name chart_name repo_url username password values_file inline_values image_pull_secret_repo image_pull_secret_username image_pull_secret_password image_pull_secret_email helm_flags verify_install verify_install_timeout skip_on_verify_fail <<<"${KUBESLICE_WORKERS[$worker_index]}"

        # Prepare the path to the prepared values file
        prepared_values_file="$INSTALLATION_FILES_PATH/${worker_name}_final_values.yaml"

        # Extract and output inline values
        inline_values=$(yq e ".kubeslice_worker_egs[$worker_index].inline_values | select(. != null)" "$EGS_INPUT_YAML")
        echo "Inline values extracted for worker $worker_name:"
        echo "$inline_values"

        # Extract worker-specific values for the new parameters
        worker=$(yq e ".kubeslice_worker_egs[$worker_index]" "$EGS_INPUT_YAML")
        worker_name=$(echo "$worker" | yq e '.name' -)
        skip_installation=$(echo "$worker" | yq e '.skip_installation' -)
        use_global_kubeconfig=$(echo "$worker" | yq e '.use_global_kubeconfig' -)
        namespace=$(echo "$worker" | yq e '.namespace' -)
        release_name=$(echo "$worker" | yq e '.release' -)
        chart_name=$(echo "$worker" | yq e '.chart' -)
        values_file=$(echo "$worker" | yq e '.values_file' -)
        helm_flags=$(echo "$worker" | yq e '.helm_flags' -)
        verify_install=$(echo "$worker" | yq e '.verify_install' -)
        verify_install_timeout=$(echo "$worker" | yq e '.verify_install_timeout' -)
        skip_on_verify_fail=$(echo "$worker" | yq e '.skip_on_verify_fail' -)
        version=$(echo "$worker" | yq e '.version' -)
        specific_use_local_charts=$(echo "$worker" | yq e '.specific_use_local_charts' -)
        kubeconfig=$(echo "$worker" | yq e '.kubeconfig' -)
        kubecontext=$(echo "$worker" | yq e '.kubecontext' -)

        # Create a unique directory for this worker's run
        run_dir=$(create_unique_run_dir "$release_name")

        # Merge the prepared values and inline values
        combined_values_file=$(merge_inline_values "$prepared_values_file" "$inline_values" "$worker_name" "$run_dir")

        # Debugging: Output the combined values file to check the contents
        echo "Generated combined values file for $worker_name:"
        cat "$combined_values_file"

        echo "🔍 Installing or upgrading Helm chart for worker: $worker_name"
        # Now call the install_or_upgrade_helm_chart function in a similar fashion to the controller
        install_or_upgrade_helm_chart "$skip_installation" "$release_name" "$chart_name" "$namespace" "$use_global_kubeconfig" "$kubeconfig" "$kubecontext" "$repo_url" "$username" "$password" "$combined_values_file" "" "$image_pull_secret_repo" "$image_pull_secret_username" "$image_pull_secret_password" "$image_pull_secret_email" "$helm_flags" "$specific_use_local_charts" "$LOCAL_CHARTS_PATH" "$version" "$verify_install" "$verify_install_timeout" "$skip_on_verify_fail"
    done
fi

trap 'egs_lock_release; display_summary' EXIT

echo "========================================="
echo "    EGS Installer Script Complete        "
echo "========================================="

echo "=====================================EGS Installer Script execution completed at: $(date)===================================" >> "$output_file"