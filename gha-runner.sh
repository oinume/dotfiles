#!/bin/bash
#
# Manage a self-hosted GitHub Actions runner in a Lima VM on an Apple Silicon Mac.
# Must work with the bash 3.2 that macOS ships.

set -euo pipefail

VM_NAME=gha-runner
RUNNER_NAME=${GHA_RUNNER_NAME:-mac-mini}
RUNNER_LABELS=mac-mini # self-hosted, Linux and ARM64 are added by the runner itself
VM_CONFIG="$(cd "$(dirname "$0")" && pwd)/lima/gha-runner.yaml"

usage() {
    cat <<USAGE
Usage: $0 COMMAND

Commands:
  setup OWNER/REPO       Create the VM, register the runner and start both automatically at login
  status                 Show the VM and the runner service
  verify                 Check Docker, linux/amd64 builds and the LAN restriction
  unregister OWNER/REPO  Remove the runner from GitHub and keep the VM
  delete OWNER/REPO      Remove the runner from GitHub and delete the VM
USAGE
}

die() {
    echo "error: $*" >&2
    exit 1
}

require_repo() {
    case "${1:-}" in
        */*/* | /* | */) die "invalid repository: $1" ;;
        */*) ;;
        *) die "specify the repository as OWNER/REPO" ;;
    esac
}

vm_exists() {
    local names
    names=$(limactl list --quiet) || die "limactl list failed"
    grep -qx "$VM_NAME" <<<"$names"
}

require_vm() {
    vm_exists || die "VM '$VM_NAME' does not exist. Run: $0 setup OWNER/REPO"
}

# Run a command in the VM.
vm() {
    limactl shell --workdir / "$VM_NAME" "$@"
}

# Run the script given on stdin as root in the VM. The token goes through stdin as well, so that it
# never appears in a process list or on disk.
vm_script_with_token() {
    local token=$1
    shift
    { printf 'export ACTIONS_RUNNER_INPUT_TOKEN=%q\n' "$token"; cat; } | vm sudo bash -s -- "$@"
}

cmd_setup() {
    local repo=${1:-}
    require_repo "$repo"

    [ "$(uname -sm)" = "Darwin arm64" ] || die "this needs an Apple Silicon Mac"
    command -v limactl >/dev/null || die "limactl not found. Run: brew install lima"
    command -v gh >/dev/null || die "gh not found. Run: brew install gh"
    arch -x86_64 /usr/bin/true 2>/dev/null ||
        die "Rosetta is not installed. Run: softwareupdate --install-rosetta"

    # Get these first, so that missing permissions are found before the VM is created.
    local token release url digest
    token=$(gh api -X POST "repos/$repo/actions/runners/registration-token" --jq .token)
    release=$(gh api repos/actions/runner/releases/latest --jq \
        '.assets[] | select(.name | test("^actions-runner-linux-arm64-[0-9.]+\\.tar\\.gz$")) | "\(.browser_download_url) \(.digest)"')
    url=${release% *}
    digest=${release#* sha256:}
    [ "${#digest}" -eq 64 ] || die "could not get the checksum of the runner release"

    if ! vm_exists; then
        limactl create --tty=false --name "$VM_NAME" "$VM_CONFIG"
    fi
    limactl start --tty=false --timeout 20m "$VM_NAME"

    vm_script_with_token "$token" "$repo" "$RUNNER_NAME" "$RUNNER_LABELS" "$url" "$digest" <<'VM_SCRIPT'
set -euo pipefail
repo=$1 name=$2 labels=$3 url=$4 digest=$5
dir=/home/runner/actions-runner

if [ ! -e "$dir/.installed" ]; then
    archive=$(mktemp)
    trap 'rm -f "$archive"' EXIT
    curl -fsSL -o "$archive" "$url"
    echo "$digest  $archive" | sha256sum --check
    install -d -o runner -g runner "$dir"
    tar -xzf "$archive" -C "$dir"
    chown -R runner:runner "$dir"
    "$dir/bin/installdependencies.sh" </dev/null
    touch "$dir/.installed"
fi
cd "$dir"

if [ -e .runner ]; then
    echo "The runner is already registered."
else
    sudo -H -u runner --preserve-env=ACTIONS_RUNNER_INPUT_TOKEN ./config.sh --unattended --replace \
        --url "https://github.com/$repo" --name "$name" --labels "$labels" </dev/null
fi
unset ACTIONS_RUNNER_INPUT_TOKEN

[ -e .service ] || ./svc.sh install runner </dev/null
service=$(cat .service)
# Do not run jobs without the firewall.
mkdir -p "/etc/systemd/system/$service.d"
cat >"/etc/systemd/system/$service.d/firewall.conf" <<'UNIT'
[Unit]
Requires=gha-runner-firewall.service
After=gha-runner-firewall.service docker.service
UNIT
systemctl daemon-reload
systemctl start "$service"
VM_SCRIPT

    limactl autostart enable "$VM_NAME"
    echo "Done. Check the result with: $0 verify"
}

cmd_status() {
    require_vm
    limactl list "$VM_NAME"
    vm systemctl --no-pager status 'actions.runner.*' gha-runner-firewall.service docker.service
}

failed=0

# check DESCRIPTION EXPECTED(ok|blocked) COMMAND...
check() {
    local description=$1 expected=$2 actual=ok
    shift 2
    "$@" >/dev/null 2>&1 </dev/null || actual=blocked
    if [ "$actual" = "$expected" ]; then
        echo "PASS: $description"
    else
        echo "FAIL: $description"
        failed=1
    fi
}

cmd_verify() {
    require_vm
    local gateway port open_port=

    # These also prove that the VM shell and `docker run` work, without which the "cannot connect"
    # checks below would mean nothing.
    check "internet and DNS from the VM" ok vm curl -fsS --max-time 20 https://github.com
    check "internet and DNS from a container" ok \
        vm sudo docker run --rm alpine wget -q -T 20 -O /dev/null https://github.com
    check "docker build --platform linux/amd64" ok vm sudo bash -c \
        'printf "FROM alpine\nRUN test \$(uname -m) = x86_64\n" | docker build --no-cache --platform linux/amd64 -'

    gateway=$(route -n get default | awk '/gateway:/ { print $2 }')
    for port in 80 443 53 22; do
        if nc -z -G 2 "$gateway" "$port" >/dev/null 2>&1; then
            open_port=$port
            break
        fi
    done
    if [ -n "$open_port" ]; then
        check "router ($gateway:$open_port) is blocked from the VM" blocked \
            vm timeout 5 bash -c "</dev/tcp/$gateway/$open_port"
        check "router ($gateway:$open_port) is blocked from a container" blocked \
            vm sudo docker run --rm alpine nc -z -w 5 "$gateway" "$open_port"
    else
        echo "FAIL: LAN restriction not tested, because the Mac found no open port on the router ($gateway)"
        failed=1
    fi

    check "runner service is running" ok vm bash -c \
        'systemctl list-units --state=running --no-legend "actions.runner.*" | grep -q .'
    return "$failed"
}

cmd_unregister() {
    local repo=${1:-} token
    require_repo "$repo"
    require_vm
    token=$(gh api -X POST "repos/$repo/actions/runners/remove-token" --jq .token) || return 1
    vm_script_with_token "$token" <<'VM_SCRIPT'
set -euo pipefail
cd /home/runner/actions-runner
if [ -e .service ]; then
    service=$(cat .service)
    ./svc.sh uninstall </dev/null
    rm -rf "/etc/systemd/system/$service.d"
    systemctl daemon-reload
fi
if [ -e .runner ]; then
    sudo -H -u runner --preserve-env=ACTIONS_RUNNER_INPUT_TOKEN ./config.sh remove </dev/null
fi
VM_SCRIPT
}

cmd_delete() {
    require_repo "${1:-}"
    require_vm
    limactl start --tty=false "$VM_NAME"
    cmd_unregister "$1" || die "could not unregister the runner, so the VM was kept.
To delete it anyway: limactl autostart disable $VM_NAME && limactl delete --force $VM_NAME
Then remove the runner in the repository's Settings > Actions > Runners."
    limactl autostart disable "$VM_NAME"
    limactl stop "$VM_NAME"
    limactl delete "$VM_NAME"
}

command=${1:-}
[ $# -eq 0 ] || shift
case "$command" in
    setup | status | verify | unregister | delete) "cmd_$command" "$@" ;;
    -h | --help | help) usage ;;
    *)
        usage >&2
        exit 1
        ;;
esac
