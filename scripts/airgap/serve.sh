#!/usr/bin/env bash
# Start the air-gap mirror from an unpacked bundle: an nginx container serving
# mirror/ over HTTP and a registry container holding the bundle's images.
# Run as root on the mirror host, from the bundle directory:
#
#   sudo ./serve.sh <address the nodes use to reach this host>
#
# A RHEL 9 bundle also serves the site's RHEL DVD, which it does not contain:
#
#   sudo RHEL_ISO=/path/rhel-9.x-x86_64-dvd.iso ./serve.sh <address>
#
# The ISO is loop-mounted read-only under /var/lib/deepops-airgap/dvd; run
# serve.sh again after a reboot (or add the mount to /etc/fstab).
#
# Docker is installed from the bundle when missing. Installing the package
# reloads systemd, so do not pick a GPU node that already runs workloads.
set -euo pipefail
MIRROR_HOST="${1:?usage: serve.sh <mirror address>}"
HTTP_PORT="${HTTP_PORT:-8080}"
REGISTRY_PORT="${REGISTRY_PORT:-5001}"
BUNDLE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REGISTRY_DATA="${REGISTRY_DATA:-/var/lib/deepops-airgap/registry}"
log() { echo "[serve] $*"; }
die() { echo "[serve] ERROR: $*" >&2; exit 1; }
[ "$(id -u)" -eq 0 ] || die "run as root"
[ -f "${BUNDLE_DIR}/MANIFEST" ] || die "MANIFEST not found; run serve.sh from the bundle directory"
manifest() { awk -F= -v k="$1" '$1 == k {print substr($0, length(k) + 2)}' "${BUNDLE_DIR}/MANIFEST"; }
. /etc/os-release
DISTRO=$(manifest distro); DISTRO=${DISTRO:-ubuntu}
CODENAME=$(manifest codename)
APT="${BUNDLE_DIR}/mirror/apt/${CODENAME}"
RPM="${BUNDLE_DIR}/mirror/rpm/el9"
DVD_DIR="${DVD_DIR:-/var/lib/deepops-airgap/dvd}"
NGINX_EXTRA=()
if [ "${DISTRO}" = rhel9 ]; then
    # 0. The site's RHEL DVD, served at rpm/el9/dvd
    if [ ! -d "${DVD_DIR}/BaseOS/repodata" ]; then
        [ -f "${RHEL_ISO:-}" ] || die "set RHEL_ISO to the RHEL 9 DVD image of the release the nodes run"
        mkdir -p "${DVD_DIR}"
        mount -o loop,ro "${RHEL_ISO}" "${DVD_DIR}"
    fi
    [ -d "${DVD_DIR}/BaseOS/repodata" ] || die "${DVD_DIR} does not hold a RHEL DVD (BaseOS/repodata missing)"
    log "serving the DVD at ${DVD_DIR} ($(sed -n 2p "${DVD_DIR}/.discinfo" 2>/dev/null))"
    # Docker cannot create the mount point inside the read-only mirror mount.
    mkdir -p "${RPM}/dvd"
    # SELinux would keep nginx from reading the bind mounts.
    NGINX_EXTRA=(--security-opt label=disable -v "${DVD_DIR}:/usr/share/nginx/html/rpm/el9/dvd:ro")
elif [ "${VERSION_CODENAME:-}" != "${CODENAME}" ]; then
    log "note: this host is ${VERSION_CODENAME:-${ID}}, the bundle is ${CODENAME}"
fi

# 1. Docker from the bundle (file:// repositories, system sources untouched)
if ! command -v docker >/dev/null && [ "${DISTRO}" = rhel9 ]; then
    [ "${VERSION_ID%%.*}" = 9 ] || die "docker is missing and this host is not EL9; install docker first"
    log "installing docker from the bundle"
    dnf -y --disablerepo='*' --setopt=gpgcheck=0 \
        --repofrompath=dvd-baseos,"file://${DVD_DIR}/BaseOS" --repofrompath=dvd-appstream,"file://${DVD_DIR}/AppStream" \
        --repofrompath=bundle-docker,"file://${RPM}/docker-ce" \
        install "docker-ce-$(manifest docker_version)" "docker-ce-cli-$(manifest docker_version)" "containerd.io-$(manifest containerd_version)"
    systemctl enable --now docker
elif ! command -v docker >/dev/null; then
    [ "${VERSION_CODENAME}" = "${CODENAME}" ] || die "docker is missing and this host's release does not match the bundle; install docker first"
    log "installing docker from the bundle"
    list=$(mktemp)
    echo "deb [signed-by=${BUNDLE_DIR}/mirror/apt/deepops-airgap.gpg] file://${APT}/base ./" > "${list}"
    pin="5:$(manifest docker_version)-1~ubuntu.${VERSION_ID}~${CODENAME}"
    opts=(-o Dir::Etc::sourcelist="${list}" -o Dir::Etc::sourceparts=- -o APT::Get::List-Cleanup=0)
    apt-get "${opts[@]}" update -q
    apt-get "${opts[@]}" install -yq "docker-ce=${pin}" "docker-ce-cli=${pin}" "containerd.io=$(manifest containerd_version)"
    rm -f "${list}"
fi
docker info >/dev/null 2>&1 || die "docker is installed but not running"

# 2. Repository files the roles download: nvidia-container-toolkit.repo (Red Hat)
#    and nvidia-docker.list for the nvidia.nvidia_docker role (Ubuntu 22.04)
if [ "${DISTRO}" = rhel9 ]; then
    d="${RPM}/nvidia-container-toolkit/stable/rpm"
    mkdir -p "${d}"
    # The CUDA repository carries the toolkit too, and the bundle files each
    # package under the repository of the key that signed it, so list both.
    u="http://${MIRROR_HOST}:${HTTP_PORT}/rpm/el9"
    cat > "${d}/nvidia-container-toolkit.repo" <<EOF
[nvidia-container-toolkit]
name=nvidia-container-toolkit (air-gap mirror)
baseurl=${u}/nvidia-container-toolkit
gpgcheck=1
gpgkey=${u}/keys/RPM-GPG-KEY-nvidia-container-toolkit

[nvidia-container-toolkit-cuda]
name=nvidia-container-toolkit from the CUDA repository (air-gap mirror)
baseurl=${u}/cuda
gpgcheck=1
gpgkey=${u}/keys/RPM-GPG-KEY-cuda
EOF
fi
for rel in ubuntu22.04:jammy ubuntu24.04:noble; do
    d="${BUNDLE_DIR}/mirror/nvidia-docker/${rel%%:*}"
    mkdir -p "${d}"
    echo "deb http://${MIRROR_HOST}:${HTTP_PORT}/apt/${rel##*:}/libnvidia-container/stable/deb/\$(ARCH) /" > "${d}/nvidia-docker.list"
done

# 3. Load images. Tag by the name docker load reports: an archive saved by
# podman can carry a different name (localhost/..., docker.io/...) than images.txt.
log "loading images"
LOADED="$(mktemp)"
while read -r tar _ target; do
    name=$(docker load -i "${BUNDLE_DIR}/images/${tar}" | awk '/Loaded image/ {print $NF}' | tail -1)
    [ -n "${name}" ] || die "docker load printed no image name for ${tar}"
    echo "${name} ${target}" >> "${LOADED}"
done < "${BUNDLE_DIR}/images/images.txt"

# 4. HTTP mirror and registry containers (restart=always survives reboots)
start() { # start NAME ARGS...
    local name=$1; shift
    if docker ps -a --format '{{.Names}}' | grep -x "${name}" >/dev/null; then
        log "${name} exists, restarting"; docker rm -f "${name}" >/dev/null
    fi
    docker run -d --restart=always --name "${name}" "$@" >/dev/null
}
NGINX_IMAGE=$(awk '$2 ~ /^library\/nginx:/ {print $1}' "${LOADED}")
REGISTRY_IMAGE=$(awk '$2 ~ /^library\/registry:/ {print $1}' "${LOADED}")
[ -n "${NGINX_IMAGE}" ] || die "nginx image not listed in images/images.txt"
[ -n "${REGISTRY_IMAGE}" ] || die "registry image not listed in images/images.txt"
mkdir -p "${REGISTRY_DATA}"
start deepops-airgap-http -p "${HTTP_PORT}:80" -v "${BUNDLE_DIR}/mirror:/usr/share/nginx/html:ro" "${NGINX_EXTRA[@]}" "${NGINX_IMAGE}"
start deepops-airgap-registry -p "${REGISTRY_PORT}:5000" -v "${REGISTRY_DATA}:/var/lib/registry" "${REGISTRY_IMAGE}"
for _ in $(seq 30); do curl -fs "http://127.0.0.1:${REGISTRY_PORT}/v2/" >/dev/null && break; sleep 1; done

# 5. Push images (localhost needs no insecure-registry setting)
log "pushing images to 127.0.0.1:${REGISTRY_PORT}"
while read -r name target; do
    docker tag "${name}" "127.0.0.1:${REGISTRY_PORT}/${target}"
    docker push -q "127.0.0.1:${REGISTRY_PORT}/${target}" >/dev/null
    log "  ${target}"
done < "${LOADED}"
rm -f "${LOADED}"

# 6. Self-check
if [ "${DISTRO}" = rhel9 ]; then
    for p in dvd/BaseOS dvd/AppStream epel cuda docker-ce enroot; do
        curl -fs "http://127.0.0.1:${HTTP_PORT}/rpm/el9/${p}/repodata/repomd.xml" >/dev/null || die "HTTP mirror does not serve rpm/el9/${p}/repodata/repomd.xml"
    done
else
    curl -fs "http://127.0.0.1:${HTTP_PORT}/apt/${CODENAME}/base/InRelease" >/dev/null || die "HTTP mirror does not serve apt/${CODENAME}/base/InRelease"
fi
curl -fs "http://127.0.0.1:${REGISTRY_PORT}/v2/_catalog" || die "registry does not answer"
echo
log "mirror ready: http://${MIRROR_HOST}:${HTTP_PORT}  registry ${MIRROR_HOST}:${REGISTRY_PORT}"
log "next: set airgap_mirror_host: \"${MIRROR_HOST}\" in config/airgap.yml"
