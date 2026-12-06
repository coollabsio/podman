#!/bin/sh
# Builds dist/podman-linux-<arch>-static.tar.gz: the static tools of podman-static with a configuration
# for hosts without systemd, such as Alpine with OpenRC. Nothing is compiled, so one machine builds both
# architectures: sh build-static.sh amd64 && sh build-static.sh arm64
set -eu

. ./versions.env
arch="${1:-}"
case "$arch" in
    amd64) static_sha256="$PODMAN_STATIC_SHA256_amd64" ;;
    arm64) static_sha256="$PODMAN_STATIC_SHA256_arm64" ;;
    *) echo "Usage: $0 amd64|arm64" >&2; exit 1 ;;
esac
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
bundle="podman-linux-$arch-static"

curl -fsSL -o "$work/static.tar.gz" \
    "https://github.com/mgoltzsche/podman-static/releases/download/v$PODMAN_VERSION/podman-linux-$arch.tar.gz"
echo "$static_sha256  $work/static.tar.gz" | sha256sum -c -
tar -xzf "$work/static.tar.gz" -C "$work"
mv "$work/podman-linux-$arch" "$work/$bundle"
# The README of podman-static describes its own archive, not this one.
rm -f "$work/$bundle/README.md"

# Same settings as the systemd archive, but with the tools that work without systemd: the cgroupfs
# cgroup manager, events in a file, and container logs in files (k8s-file).
printf '# Settings are in containers.conf.d/10-podman.conf.\n' > "$work/$bundle/etc/containers/containers.conf"
mkdir -p "$work/$bundle/etc/containers/containers.conf.d"
cat > "$work/$bundle/etc/containers/containers.conf.d/10-podman.conf" <<'CONF'
[containers]
init_path = "/usr/local/lib/podman/catatonit"
log_driver = "k8s-file"
# Podman rotates the log file of a container when it reaches 50 MiB.
log_size_max = 52428800

[engine]
cgroup_manager = "cgroupfs"
events_logger = "file"
conmon_path = ["/usr/local/lib/podman/conmon"]
helper_binaries_dir = ["/usr/local/libexec/podman", "/usr/local/lib/podman"]
runtime = "crun"

[engine.runtimes]
crun = ["/usr/local/bin/crun"]
runc = ["/usr/local/bin/runc"]
CONF
# fuse-overlayfs is for rootless containers. Rootful containers use the kernel overlay.
rm -f "$work/$bundle/etc/containers/storage.conf.d/00-podman-static.conf"

# OpenRC services: the API socket (what podman.socket does with systemd) and the start of the
# containers with --restart always after a boot (what podman-restart.service does). They are not in
# etc/, because /etc/init.d is a link on RHEL and SUSE, and copying etc/ over it fails.
mkdir -p "$work/$bundle/openrc/init.d" "$work/$bundle/openrc/conf.d"
cat > "$work/$bundle/openrc/init.d/podman" <<'RC'
#!/sbin/openrc-run
# The Podman API on /run/podman/podman.sock.

name="Podman API service"
command="/usr/local/bin/podman"
command_args="system service --time=0 unix:///run/podman/podman.sock"
command_background=true
pidfile="/run/podman.pid"
supervisor=supervise-daemon
respawn_delay=2
output_log="/var/log/podman.log"
error_log="/var/log/podman.log"

depend() {
    need net cgroups
    after firewall
}

start_pre() {
    checkpath -d -m 0755 /run/podman
    # /run is cleared at each boot, so the link is made at each start.
    if yesno "${docker_socket_link:-no}"; then
        ln -sfn /run/podman/podman.sock /run/docker.sock
    fi
}
RC
cat > "$work/$bundle/openrc/conf.d/podman" <<'RC'
# Set to "yes" to link /run/docker.sock to the Podman socket, for Docker clients.
docker_socket_link="no"
RC
cat > "$work/$bundle/openrc/init.d/podman-restart" <<'RC'
#!/sbin/openrc-run
# Starts the containers with the restart policy "always" or "unless-stopped" after a boot, and stops
# them at shutdown, like podman-restart.service of systemd.

name="Podman restart"

depend() {
    need net cgroups
    after firewall podman
}

start() {
    ebegin "Starting containers with a restart policy"
    /usr/local/bin/podman start --all --filter should-start-on-boot=true >/dev/null
    eend $?
}

stop() {
    ebegin "Stopping all containers"
    /usr/local/bin/podman stop --service --all >/dev/null
    eend $?
}
RC
chmod 0755 "$work/$bundle/openrc/init.d/podman" "$work/$bundle/openrc/init.d/podman-restart"

cat > "$work/$bundle/BUILD-INFO" <<INFO
Podman $PODMAN_VERSION, $arch, for hosts without systemd
tools: https://github.com/mgoltzsche/podman-static/releases/tag/v$PODMAN_VERSION (sha256 $static_sha256)
configuration: cgroupfs cgroup manager, file events, k8s-file logs, OpenRC services in openrc/
INFO

mkdir -p dist
tar -czf "dist/$bundle.tar.gz" -C "$work" "$bundle"
(cd dist && sha256sum "$bundle.tar.gz" > "$bundle.tar.gz.sha256")
cat "dist/$bundle.tar.gz.sha256"
