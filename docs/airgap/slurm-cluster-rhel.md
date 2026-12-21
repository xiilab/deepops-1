# Deploying a Slurm cluster offline on RHEL 9

This is the RHEL 9 variant of [slurm-cluster.md](slurm-cluster.md). The flow is
the same: a host with Internet access builds a bundle, the mirror host serves it
at the site, and every playbook runs with `-e @config/airgap.yml`. The steps
below list only what differs; read the Ubuntu guide for the common parts
(controller SSH key, NVSwitch settings, error tables).

What is different on RHEL:

- **The bundle does not contain RHEL packages.** The mirror serves the site's
  own RHEL DVD (BaseOS and AppStream) next to the bundle. The bundle holds only
  what is not on the DVD: EPEL, CUDA (driver, toolkit, DCGM, Fabric Manager),
  Docker CE, NVIDIA Container Toolkit and Enroot, each in its own repository
  under `rpm/el9/` with the vendor's signatures.
- **No CRB repository.** CRB needs a subscription. Slurm is installed from an
  archive built beforehand on an EL9 host (`slurm_build_archive_src`), so the
  nodes need only runtime libraries from BaseOS and AppStream. The controller
  uses Python 3.12 and `venv` instead of EPEL's `python3-virtualenv`.
- **The nodes must run the DVD's kernel.** Kernel packages for other releases
  need a subscription, so the bundle has only the DVD's `kernel-devel`,
  `-headers`, `-tools`, `-tools-libs`, `-debug-devel` and `-modules`.
  Install the nodes from the DVD and do not update the kernel.
- **firewalld is on.** Trust the cluster network before deploying (step 5).
- **Enroot is installed from a repository.** The Enroot RPMs on GitHub are not
  signed, and the `nvidia.enroot` role installs RPM files with GPG checking on.
  The bundle signs them with its own key and `airgap.yml` sets
  `enroot_rhel_repo`.

## 1. Build the Slurm archive (online, once per Slurm version)

On any EL9 host with Internet access and CRB enabled (Rocky Linux 9 works), run
the Slurm play once with `slurm_build_once`, then keep the archive it writes to
`/tmp/deepops-slurm-build/` on the controller:

```bash
ansible-playbook playbooks/slurm-cluster/slurm.yml -e slurm_build_once=yes
ls /tmp/deepops-slurm-build/
# slurm-26.05.5-hwloc-2.5.0-pmix-3.2.3.tar.gz
```

The archive name carries the Slurm, hwloc and PMIx versions; `bundle.sh` refuses
an archive whose versions differ from the checkout's role defaults.

## 2. Build the bundle (online)

Requirements: a Linux host with Internet access, Docker, git, curl, gpg, and the
RHEL 9 DVD image of the release the nodes run.

```bash
sudo mount -o loop,ro rhel-9.9-x86_64-dvd.iso /mnt/rhel9
DISTRO=rhel9 RHEL_DVD=/mnt/rhel9 \
    SLURM_ARCHIVE=/path/slurm-26.05.5-hwloc-2.5.0-pmix-3.2.3.tar.gz \
    ./scripts/airgap/bundle.sh
```

This downloads about 6 GB and writes `./deepops-airgap-rhel9`. Optional
settings are as for Ubuntu, plus `TARGET_KERNEL` (the nodes' `uname -r`; the
default is the DVD's kernel).

Before downloading, the fetch step resolves every package from the DVD and the
online repositories with nothing installed; afterwards it resolves them again
from the DVD and the bundle alone, with GPG checks on, and stops if anything is
missing.

| Message | Cause and fix |
|---|---|
| `the nodes run kernel ... but the DVD has ...` | `TARGET_KERNEL` differs from the DVD's kernel. Reinstall the nodes from the DVD, or build the bundle from the DVD of the release the nodes run. |
| `SLURM_ARCHIVE is ... but this checkout builds ...` | The archive was built for other versions. Build it again from this checkout (step 1). |
| `... is not signed by any of the vendor keys` | A vendor changed its signing key. Update the key URL in `scripts/airgap/rhel-fetch.sh`. |

## 3. Start the mirror (site)

The mirror host also needs the DVD image:

```bash
tar -xzf deepops-airgap-rhel9.tar.gz && cd deepops-airgap-rhel9
sudo RHEL_ISO=/path/rhel-9.9-x86_64-dvd.iso ./serve.sh 10.0.0.5
```

`serve.sh` mounts the ISO read-only at `/var/lib/deepops-airgap/dvd` and serves
it at `http://10.0.0.5:8080/rpm/el9/dvd/`. The mount does not survive a reboot:
run `serve.sh` again, or add the mount to `/etc/fstab`. On an EL9 mirror host
without Docker, `serve.sh` installs Docker from the DVD and the bundle.

## 4. Set up the controller (site)

```bash
sudo ./deepops/scripts/airgap/yum-client.sh http://10.0.0.5:8080
cd deepops
DEEPOPS_OFFLINE=1 DEEPOPS_OFFLINE_WHEELS=../wheels/el9 ./scripts/setup.sh
cp ../airgap.yml config/airgap.yml
sed -i 's/^airgap_mirror_host: .*/airgap_mirror_host: "10.0.0.5"/' config/airgap.yml
```

Then follow step 3 of the Ubuntu guide from "Also set `chrony_config_server`".

## 5. Point the nodes at the mirror and deploy

```bash
ansible-playbook -e @config/airgap.yml playbooks/airgap/apt-mirror-client.yml
ansible slurm-cluster -b -m ansible.posix.firewalld \
    -a "zone=trusted source=10.0.0.0/24 permanent=true immediate=true state=enabled"
ansible-playbook -e @config/airgap.yml playbooks/slurm-cluster.yml
```

The first play runs `yum-client.sh` on Red Hat family hosts: it adds the DVD and
EPEL repositories from the mirror, installs `epel-release`, renames every other
`*.repo` file with `.airgap-disabled`, and sets
`subscription-manager config --rhsm.manage_repos=0` so `redhat.repo` is not
written back.

RHEL turns on firewalld, and DeepOps does not open the Slurm ports. The second
command trusts the cluster network (replace `10.0.0.0/24` with yours) on every
node. Without it `slurmd` cannot register with `slurmctld`, the node stays
`unk*` or goes `down`, and jobs wait with
`Required node not available`. If the node is already `down`, resume it with
`scontrol update nodename=<node> state=resume` after opening the firewall.

For B200 and B300 (NVLink 5), use the open kernel module driver: add
`nvidia_driver_package_version: "580-open"` (your driver branch) to
`config/airgap.yml` together with the Fabric Manager settings in the Ubuntu
guide. The bundle contains both driver streams.

## Undo the package manager changes

```bash
sudo rm /etc/yum.repos.d/deepops-airgap.repo
for f in /etc/yum.repos.d/*.airgap-disabled; do
    [ -e "$f" ] && sudo mv "$f" "${f%.airgap-disabled}"
done
command -v subscription-manager >/dev/null && sudo subscription-manager config --rhsm.manage_repos=1
sudo dnf clean all
```
