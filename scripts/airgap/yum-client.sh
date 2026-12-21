#!/usr/bin/env bash
# Point this host's dnf at the air-gap mirror (Red Hat family, EL9).
# Run as root on the controller first, then on every node through
# playbooks/airgap/apt-mirror-client.yml.
#
#   sudo ./scripts/airgap/yum-client.sh http://<mirror>:8080
#
# Adds the DVD's BaseOS and AppStream and the bundle's EPEL repository; the
# roles add cuda, docker-ce, nvidia-container-toolkit and enroot themselves from
# the URLs in airgap.yml. Every other *.repo file in /etc/yum.repos.d is renamed
# with a .airgap-disabled suffix so dnf does not try to reach the Internet, and
# subscription-manager is told not to manage redhat.repo. To undo, see "Undo
# the package manager changes" in docs/airgap/slurm-cluster.md.
set -euo pipefail
MIRROR_URL="${1:?usage: yum-client.sh http://<mirror>:<port>}"
MIRROR_URL="${MIRROR_URL%/}"
RPM_URL="${MIRROR_URL}/rpm/el9"
REPO=/etc/yum.repos.d/deepops-airgap.repo
GPG_DIR=/etc/pki/rpm-gpg
[ "$(id -u)" -eq 0 ] || { echo "run as root" >&2; exit 1; }
. /etc/os-release
[ "${VERSION_ID%%.*}" = 9 ] || { echo "ERROR: the bundle is for EL9, this host is ${PRETTY_NAME}" >&2; exit 1; }

# The DVD packages are signed with the distribution key that is already on the host.
case "${ID}" in
    rhel) DVD_KEY=${GPG_DIR}/RPM-GPG-KEY-redhat-release ;;
    rocky) DVD_KEY=${GPG_DIR}/RPM-GPG-KEY-Rocky-9 ;;
    almalinux) DVD_KEY=${GPG_DIR}/RPM-GPG-KEY-AlmaLinux-9 ;;
    *) echo "ERROR: unsupported distribution ${ID}" >&2; exit 1 ;;
esac
[ -f "${DVD_KEY}" ] || { echo "ERROR: ${DVD_KEY} not found" >&2; exit 1; }

for k in RPM-GPG-KEY-EPEL-9 RPM-GPG-KEY-cuda RPM-GPG-KEY-docker-ce RPM-GPG-KEY-nvidia-container-toolkit RPM-GPG-KEY-deepops-airgap; do
    curl -fsSL -o "${GPG_DIR}/${k}" "${RPM_URL}/keys/${k}" \
        || { echo "ERROR: cannot fetch ${RPM_URL}/keys/${k}; is serve.sh running and reachable?" >&2; exit 1; }
    rpm --import "${GPG_DIR}/${k}"
done

if command -v subscription-manager >/dev/null; then
    subscription-manager config --rhsm.manage_repos=0
    echo "subscription-manager: manage_repos=0"
fi
disable_repos() {
    for f in /etc/yum.repos.d/*.repo; do
        [ -f "${f}" ] && [ "${f}" != "${REPO}" ] || continue
        mv "${f}" "${f}.airgap-disabled"
        echo "disabled ${f}"
    done
}
disable_repos

cat > "${REPO}" <<EOF
[deepops-airgap-baseos]
name=DVD BaseOS (air-gap mirror)
baseurl=${RPM_URL}/dvd/BaseOS
gpgcheck=1
gpgkey=file://${DVD_KEY}

[deepops-airgap-appstream]
name=DVD AppStream (air-gap mirror)
baseurl=${RPM_URL}/dvd/AppStream
gpgcheck=1
gpgkey=file://${DVD_KEY}

[deepops-airgap-epel]
name=EPEL 9 (air-gap mirror)
baseurl=${RPM_URL}/epel
gpgcheck=1
gpgkey=file://${GPG_DIR}/RPM-GPG-KEY-EPEL-9
EOF

# The roles install epel_package (epel-release in airgap.yml). Install it now
# and turn off the online repositories it adds.
dnf -q clean all
dnf -y -q install epel-release
disable_repos
dnf -q makecache
echo "dnf now uses ${RPM_URL}"
