#!/usr/bin/env bash
# Runs inside a rockylinux:9 container started by bundle.sh (DISTRO=rhel9).
# Resolves every RPM the Slurm deployment needs against the RHEL DVD mounted at
# /iso and the third-party repositories DeepOps adds online, the way a node
# with nothing installed would. Packages on the DVD are not copied: the mirror
# serves the customer's own DVD. The rest go into one repository per origin
# under rpm/el9/ (epel, cuda, docker-ce, nvidia-container-toolkit, enroot),
# each keeping its vendor's signatures, so the roles can point their usual
# repository variables at the mirror. The cuda repository keeps the CUDA
# module metadata, so "dnf install @nvidia-driver:<branch>-dkms" works.
#
# The Enroot RPMs on GitHub are not signed, and the nvidia.enroot role installs
# them with GPG checking on. They are signed here with the bundle key and served
# as a repository, so the role installs them through enroot_rhel_repo.
#
# Inputs (environment): NVIDIA_DRIVER_BRANCH CUDA_PACKAGE DCGM_PACKAGE
#   DOCKER_VERSION CONTAINERD_VERSION KEY_FPR HOST_UID HOST_GID ANSIBLE_VERSION
#   ANSIBLE_LINT_VERSION JINJA2_VERSION JMESPATH_VERSION MARKUPSAFE_VERSION;
#   optional TARGET_KERNEL (uname -r of the nodes, default the DVD's kernel),
#   ENROOT_VERSION and ENROOT_RELEASE (default: the nvidia.enroot role's) and
#   RESOLVE_ONLY=1 (print the transaction and stop)
# Mounts: /airgap (scripts, read only), /iso (RHEL DVD contents, read only),
#   /out (bundle mirror dir), /deepops (bundle copy of the repository),
#   /gnupg (signing key)
set -euo pipefail

OUT=/out/rpm/el9
KEYS="${OUT}/keys"
WORK=/tmp/fetch
ROOT=/tmp/root
REPOS=(epel cuda docker-ce nvidia-container-toolkit enroot)
mkdir -p "${WORK}/repos.d" "${KEYS}"

log() { echo "[rhel-fetch] $*"; }
die() { echo "[rhel-fetch] ERROR: $*" >&2; exit 1; }

[ -d /iso/BaseOS/Packages ] && [ -d /iso/AppStream/Packages ] \
    || die "/iso must hold the RHEL DVD contents (BaseOS/ and AppStream/)"
log "DVD: $(sed -n 2p /iso/.discinfo 2>/dev/null)"

log "preparing tools"
dnf -y -q install dnf-plugins-core createrepo_c python3.12 python3.12-pip git rpm-sign gnupg2 >/dev/null

# Python wheels for scripts/setup.sh (Python 3.12 on the controller) -------------
log "downloading Python wheels for Python 3.12"
python3.12 -m venv "${WORK}/venv"
PIPV="${WORK}/venv/bin/pip"
WHEELS=/out/wheels/el9
mkdir -p "${WHEELS}"
REQS=(pip setuptools wheel packaging "ansible==${ANSIBLE_VERSION}" "ansible-lint==${ANSIBLE_LINT_VERSION}"
      "Jinja2==${JINJA2_VERSION}" netaddr ruamel.yaml PyMySQL passlib paramiko
      "jmespath==${JMESPATH_VERSION}" "MarkupSafe==${MARKUPSAFE_VERSION}" selinux)
"${PIPV}" download -q -d "${WHEELS}" "${REQS[@]}"
"${PIPV}" install -q --no-index --find-links "${WHEELS}" "${REQS[@]}"

# Galaxy roles and collections ------------------------------------------------
log "installing Galaxy roles and collections into the bundle"
(cd /deepops && "${WORK}/venv/bin/ansible-galaxy" collection install -p collections --force -r roles/requirements.yml >/dev/null \
    && "${WORK}/venv/bin/ansible-galaxy" role install -p roles/galaxy --force -r roles/requirements.yml >/dev/null)

# Enroot version: the nvidia.enroot role's defaults, unless set.
EDEF=/deepops/roles/galaxy/nvidia.enroot/defaults/main.yml
edef() { awk -v k="$1:" '$1 == k {gsub(/["\x27]/, "", $2); print $2; exit}' "${EDEF}"; }
ENROOT_VERSION="${ENROOT_VERSION:-$(edef enroot_version)}"
ENROOT_RELEASE="${ENROOT_RELEASE:-$(edef enroot_release)}"
[ -n "${ENROOT_VERSION}" ] && [ -n "${ENROOT_RELEASE}" ] || die "cannot read enroot_version and enroot_release from ${EDEF}"
log "Enroot ${ENROOT_VERSION}-${ENROOT_RELEASE}"

# Kernel packages. The NVIDIA driver role installs kernel-devel, -headers,
# -tools, -tools-libs and -debug-devel for the running kernel, and updates the
# kernel and reboots when they are missing. Only the DVD's kernel can be served
# without a subscription, so the nodes must run it.
DVD_KERNEL=$(cd /iso/BaseOS/Packages && ls kernel-core-[0-9]*.rpm | sed -E 's/^kernel-core-//; s/\.rpm$//' | sort -V | tail -1)
[ -n "${DVD_KERNEL}" ] || die "no kernel-core package on the DVD"
TARGET_KERNEL="${TARGET_KERNEL:-${DVD_KERNEL}}"
[ "${TARGET_KERNEL}" = "${DVD_KERNEL}" ] \
    || die "the nodes run kernel ${TARGET_KERNEL} but the DVD has ${DVD_KERNEL}; install the nodes with the DVD's kernel, or build the bundle from the DVD of the release the nodes run"
log "kernel ${TARGET_KERNEL}"

# Signing keys: vendors' keys and the bundle key (imported by the nodes).
fetch_key() { curl -fsSL --retry 5 -o "${KEYS}/$2" "$1"; }
fetch_key https://dl.fedoraproject.org/pub/epel/RPM-GPG-KEY-EPEL-9 RPM-GPG-KEY-EPEL-9
fetch_key https://developer.download.nvidia.com/compute/cuda/repos/rhel9/x86_64/D42D0685.pub RPM-GPG-KEY-cuda
fetch_key https://download.docker.com/linux/rhel/gpg RPM-GPG-KEY-docker-ce
fetch_key https://nvidia.github.io/libnvidia-container/gpgkey RPM-GPG-KEY-nvidia-container-toolkit
export GNUPGHOME=/gnupg
gpg --batch --armor --export "${KEY_FPR}" > "${KEYS}/RPM-GPG-KEY-deepops-airgap"

# Enroot RPMs from GitHub, signed and indexed so they resolve like the rest.
E="${WORK}/enroot"
mkdir -p "${E}"
for p in enroot enroot+caps; do
    f="${p}-${ENROOT_VERSION}-${ENROOT_RELEASE}.el7.x86_64.rpm"
    curl -fsSL --retry 5 -o "${E}/${f}" "https://github.com/NVIDIA/enroot/releases/download/v${ENROOT_VERSION}/${f}"
done
rpmsign --addsign --define "_gpg_name ${KEY_FPR}" "${E}"/*.rpm >/dev/null
createrepo_c -q "${E}"

key() { echo "file://${KEYS}/$1"; }
dvd_repos() {
    cat <<EOF
[dvd-baseos]
name=RHEL DVD BaseOS
baseurl=file:///iso/BaseOS
gpgcheck=0
[dvd-appstream]
name=RHEL DVD AppStream
baseurl=file:///iso/AppStream
gpgcheck=0
EOF
}
CUDA_URL=https://developer.download.nvidia.com/compute/cuda/repos/rhel9/x86_64
{
    dvd_repos
    cat <<EOF
[epel]
name=EPEL 9
metalink=https://mirrors.fedoraproject.org/metalink?repo=epel-9&arch=x86_64
gpgkey=$(key RPM-GPG-KEY-EPEL-9)
[cuda]
name=CUDA rhel9
baseurl=${CUDA_URL}/
gpgkey=$(key RPM-GPG-KEY-cuda)
[docker-ce]
name=Docker CE
baseurl=https://download.docker.com/linux/rhel/9/x86_64/stable
gpgkey=$(key RPM-GPG-KEY-docker-ce)
[nvidia-container-toolkit]
name=NVIDIA Container Toolkit
baseurl=https://nvidia.github.io/libnvidia-container/stable/rpm/x86_64
gpgkey=$(key RPM-GPG-KEY-nvidia-container-toolkit)
[enroot]
name=Enroot
baseurl=file://${E}
gpgkey=$(key RPM-GPG-KEY-deepops-airgap)
EOF
} > "${WORK}/repos.d/fetch.repo"

# dnf against an empty install root resolves the full closure a bare node needs.
DNF=(dnf --installroot="${ROOT}" --releasever=9 --setopt=reposdir="${WORK}/repos.d"
     --setopt=install_weak_deps=False --setopt=gpgcheck=1 --setopt=module_platform_id=platform:el9)

mapfile -t PKGS < <(sed -e 's/#.*//' /airgap/packages-rhel.txt | awk 'NF')
PKGS+=("@nvidia-driver:${NVIDIA_DRIVER_BRANCH}-dkms/default" "@nvidia-driver:${NVIDIA_DRIVER_BRANCH}-dkms/fm"
       "${CUDA_PACKAGE}" "${DCGM_PACKAGE}"
       "docker-ce-${DOCKER_VERSION}" "docker-ce-cli-${DOCKER_VERSION}" "containerd.io-${CONTAINERD_VERSION}"
       nvidia-container-toolkit enroot enroot+caps)
KERNEL_PKGS=()
for k in kernel-devel kernel-headers kernel-tools kernel-tools-libs kernel-debug-devel kernel-modules; do
    KERNEL_PKGS+=("${k}-${TARGET_KERNEL}")
done
PKGS+=("${KERNEL_PKGS[@]}")
# The open kernel module driver (B200/B300 need it; nvidia_driver_package_version:
# "<branch>-open" in airgap.yml) is another stream of the same module. Streams of
# one module cannot be installed together, so it is resolved on its own.
OPEN_PKGS=("@nvidia-driver:${NVIDIA_DRIVER_BRANCH}-open/default" "@nvidia-driver:${NVIDIA_DRIVER_BRANCH}-open/fm"
           dkms "${KERNEL_PKGS[@]}")

if [ "${RESOLVE_ONLY:-0}" = "1" ]; then
    # dnf exits 1 after --assumeno, so look for resolution errors instead.
    log "RESOLVE_ONLY=1: resolving ${#PKGS[@]} requested packages"
    "${DNF[@]}" install --assumeno "${PKGS[@]}" > /out/resolve.log 2>&1 || true
    "${DNF[@]}" install --assumeno "${OPEN_PKGS[@]}" >> /out/resolve.log 2>&1 || true
    grep -E "^(Error|Problem|  - )" /out/resolve.log && die "dependency problems (see /out/resolve.log)"
    log "resolved; transaction in /out/resolve.log"
    exit 0
fi

log "resolving and downloading ${#PKGS[@]} requested packages"
"${DNF[@]}" -y -q install --downloadonly --downloaddir="${WORK}/pkgs" "${PKGS[@]}" \
    || die "dnf cannot resolve the requested packages from the DVD and the third-party repositories"
rm -rf "${ROOT}"
"${DNF[@]}" -y -q install --downloadonly --downloaddir="${WORK}/pkgs" "${OPEN_PKGS[@]}" \
    || die "dnf cannot resolve the open kernel module driver (${OPEN_PKGS[*]})"

# Sort the packages by the key that signed them, so each repository is checked
# against one key on the nodes (the CUDA repository also carries the container
# toolkit, for example); drop what the DVD has.
for r in epel:RPM-GPG-KEY-EPEL-9 cuda:RPM-GPG-KEY-cuda docker-ce:RPM-GPG-KEY-docker-ce \
         nvidia-container-toolkit:RPM-GPG-KEY-nvidia-container-toolkit enroot:RPM-GPG-KEY-deepops-airgap; do
    gpg --batch --show-keys --with-colons "${KEYS}/${r#*:}" 2>/dev/null \
        | awk -F: -v r="${r%%:*}" '$1 == "pub" || $1 == "sub" {print tolower($5), r}'
done > "${WORK}/keymap.txt"
for r in "${REPOS[@]}"; do mkdir -p "${OUT}/${r}"; done
dvd=0; kept=0
for f in "${WORK}"/pkgs/*.rpm; do
    b=$(basename "${f}")
    if [ -e "/iso/BaseOS/Packages/${b}" ] || [ -e "/iso/AppStream/Packages/${b}" ]; then
        dvd=$((dvd + 1)); continue
    fi
    sig=$(rpm -qp --nosignature --qf '%{RSAHEADER:pgpsig}' "${f}" 2>/dev/null)
    case "${sig}" in *"Key ID"*) ;; *) sig=$(rpm -qp --nosignature --qf '%{SIGPGP:pgpsig}' "${f}" 2>/dev/null) ;; esac
    kid=$(sed -nE 's/.*Key ID ([0-9a-fA-F]+).*/\1/p' <<<"${sig}" | tr 'A-F' 'a-f')
    repo=$(awk -v k="${kid}" 'k != "" && $1 == k {print $2; exit}' "${WORK}/keymap.txt")
    [ -n "${repo}" ] || die "${b} is not signed by any of the vendor keys (signature: ${sig:-none})"
    mv "${f}" "${OUT}/${repo}/"; kept=$((kept + 1))
done
log "${kept} packages kept, ${dvd} come from the DVD"

for r in "${REPOS[@]}"; do createrepo_c -q "${OUT}/${r}"; done
modules=$(curl -fsSL "${CUDA_URL}/repodata/repomd.xml" \
    | awk '/type="modules"/{f=1} f && /location href/{match($0, /href="[^"]+"/); print substr($0, RSTART+6, RLENGTH-7); exit}')
[ -n "${modules}" ] || die "no modules metadata in the CUDA repository"
curl -fsSL --retry 5 -o "${WORK}/modules.src" "${CUDA_URL}/${modules}"
case "${modules}" in
    *.gz) gunzip -c "${WORK}/modules.src" > "${WORK}/modules.yaml" ;;
    *.xz) xz -dc "${WORK}/modules.src" > "${WORK}/modules.yaml" ;;
    *.zst) zstd -dcq "${WORK}/modules.src" > "${WORK}/modules.yaml" ;;
    *) cp "${WORK}/modules.src" "${WORK}/modules.yaml" ;;
esac
modifyrepo_c --mdtype=modules "${WORK}/modules.yaml" "${OUT}/cuda/repodata" >/dev/null

# Prove the set is complete: resolve again from the DVD and the bundle only,
# with each repository checked against its own key, as the nodes will.
log "checking the bundle repositories against the DVD alone"
{
    dvd_repos
    for r in epel:RPM-GPG-KEY-EPEL-9 cuda:RPM-GPG-KEY-cuda docker-ce:RPM-GPG-KEY-docker-ce \
             nvidia-container-toolkit:RPM-GPG-KEY-nvidia-container-toolkit enroot:RPM-GPG-KEY-deepops-airgap; do
        printf '[bundle-%s]\nname=%s\nbaseurl=file://%s/%s\ngpgkey=%s\n' "${r%%:*}" "${r%%:*}" "${OUT}" "${r%%:*}" "$(key "${r#*:}")"
    done
} > "${WORK}/repos.d/fetch.repo"
for set in PKGS OPEN_PKGS; do
    declare -n want="${set}"
    rm -rf "${ROOT}" "${WORK}/verify"
    "${DNF[@]}" -y -q install --downloadonly --downloaddir="${WORK}/verify" "${want[@]}" \
        || die "the bundle is incomplete: ${set} does not resolve offline"
    unset -n want
done
rm -rf "${WORK}/verify"

chown -R "${HOST_UID}:${HOST_GID}" /out /deepops/collections /deepops/roles/galaxy
log "done"
