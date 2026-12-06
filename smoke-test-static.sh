#!/bin/sh
# Installs dist/podman-linux-<arch>-static.tar.gz on this host and checks that a rootful container runs
# without systemd: cgroupfs limits, k8s-file logs, file events, and a health check that is run by hand.
# On a host with OpenRC, it also checks the podman service. Run it as root on a disposable host.
set -eu

. ./versions.env
case "$(uname -m)" in
    x86_64) arch=amd64 ;;
    aarch64) arch=arm64 ;;
    *) echo "Unsupported architecture: $(uname -m)" >&2; exit 1 ;;
esac
bundle="podman-linux-$arch-static"
work="$(mktemp -d)"
podman=/usr/local/bin/podman

tar -xzf "dist/$bundle.tar.gz" -C "$work"
cp -R "$work/$bundle/usr" "$work/$bundle/etc" /
if command -v selinuxenabled >/dev/null && selinuxenabled; then
    semanage fcontext -a -t conmon_exec_t /usr/local/lib/podman/conmon 2>/dev/null ||
        semanage fcontext -m -t conmon_exec_t /usr/local/lib/podman/conmon
    restorecon -R /usr/local/bin /usr/local/lib/podman
fi
"$podman" --version | grep -qxF "podman version $PODMAN_VERSION"
"$podman" info --format '{{.Host.LogDriver}} {{.Host.EventLogger}} {{.Host.CgroupManager}} {{.Store.GraphDriverName}} {{.Host.DatabaseBackend}} {{.Host.OCIRuntime.Path}} {{.Host.Conmon.Path}}' |
    grep -qx 'k8s-file file cgroupfs overlay sqlite /usr/local/bin/crun /usr/local/lib/podman/conmon'
case "$("$podman" info --format '{{.Store.GraphOptions}}')" in
    *fuse-overlayfs*) echo "Rootful containers must use the kernel overlay." >&2; exit 1 ;;
esac

"$podman" run --rm --memory 64m docker.io/library/alpine:3 cat /sys/fs/cgroup/memory.max | grep -qx 67108864
"$podman" run -d --name smoke-test --health-cmd 'test -f /tmp/healthy' --health-interval 2s --health-retries 1 \
    docker.io/library/alpine:3 sh -c 'touch /tmp/healthy; sleep 300' >/dev/null
trap '"$podman" rm -f -t 0 smoke-test >/dev/null 2>&1 || true' EXIT

# Without systemd, Podman does not run health checks on a timer. The caller runs them.
"$podman" healthcheck run smoke-test
test "$("$podman" inspect smoke-test --format '{{.State.Health.Status}}')" = healthy
"$podman" exec smoke-test sh -c 'echo smoke-test-log > /proc/1/fd/1'
"$podman" logs smoke-test | grep -qx smoke-test-log
"$podman" events --since 1m --until 0s --filter container=smoke-test | grep -q health_status
"$podman" exec smoke-test rm /tmp/healthy
if "$podman" healthcheck run smoke-test >/dev/null; then
    echo "The health check did not fail." >&2
    exit 1
fi
test "$("$podman" inspect smoke-test --format '{{.State.Health.Status}}')" = unhealthy

if command -v openrc-run >/dev/null; then
    cp -R "$work/$bundle/openrc/init.d" "$work/$bundle/openrc/conf.d" /etc/
    printf 'docker_socket_link="yes"\n' > /etc/conf.d/podman
    rc-service podman restart >/dev/null
    for _ in 1 2 3 4 5 6 7 8 9 10; do
        test -S /run/podman/podman.sock && break
        sleep 1
    done
    curl -fsS --unix-socket /run/docker.sock http://d/v1.41/containers/json | grep -q smoke-test
    "$podman" run -d --name smoke-test-restart --restart always docker.io/library/alpine:3 sleep 300 >/dev/null
    "$podman" stop -t 0 smoke-test-restart >/dev/null
    rc-service podman-restart restart >/dev/null
    test "$("$podman" inspect smoke-test-restart --format '{{.State.Status}}')" = running
    "$podman" rm -f -t 0 smoke-test-restart >/dev/null
fi
echo "Podman $PODMAN_VERSION runs containers without systemd."
