# Checking InfiniBand on a Slurm cluster

DeepOps does not install the InfiniBand driver or a subnet manager for Slurm
clusters. This guide assumes both are already there: the nodes run DOCA-OFED,
MLNX_OFED or the Ubuntu inbox driver, and a subnet manager runs on a node or on
a switch. It checks that the fabric is up, measures it, and confirms that jobs
in Pyxis containers use it.

Run the steps in order after `slurm-cluster.yml`. On an air-gapped cluster add
`-e @config/airgap.yml` to every `ansible-playbook` command.

## 1. Let containers use the InfiniBand devices

Enroot passes `/dev/infiniband` into a container only when
`MELLANOX_VISIBLE_DEVICES` is set in `/etc/enroot/environ.d`.
`playbooks/container/pyxis.yml` sets it only on DGX systems. On other servers
(HGX systems from OEMs, for example), add this to `config/group_vars/all.yml`:

```yaml
enroot_environ_config_files: "{{ enroot_environ_config_files_dgx }}"
```

Then run:

```bash
ansible-playbook playbooks/container/pyxis.yml
```

Without it, NCCL inside a container finds no InfiniBand device and uses TCP
sockets instead, without failing.

## 2. Check the ports and the subnet manager

```bash
ansible-playbook playbooks/utilities/infiniband-check.yml
```

By default the play runs on `slurm-node`; use `-e hostlist=<group>` for other
hosts. On every host it:

1. installs `infiniband-diags`, `ibverbs-utils` and `perftest` if they are
   missing (packages the driver already installed are left alone),
2. lists the RDMA ports from `/sys/class/infiniband`,
3. asks the subnet manager through each active port with `sminfo`,
4. checks that Enroot passes the devices into containers (step 1).

Add `-e infiniband_check_expected_rate=800` (the port speed in Gb/s, here XDR)
to also fail on ports that came up slower.

Expected output for each host lists its ports, for example
`mlx5_0 1 InfiniBand ACTIVE 800`, and the subnet manager, for example
`sminfo: sm lid 1 sm guid 0x..., activity count ... priority 15 state 3 SMINFO_MASTER`.
The play ends with `failed=0` for every host.

| Message | Cause and fix |
|---|---|
| `has no InfiniBand port in the ACTIVE state (no RDMA device)` | The driver is not loaded. Check `lsmod \| grep mlx5_ib` and the driver installation. |
| `has no InfiniBand port in the ACTIVE state (mlx5_0 1 InfiniBand DOWN ...)` | No link. Check the cable and the switch port. |
| `has no InfiniBand port in the ACTIVE state (mlx5_0 1 InfiniBand INIT ...)` | The link is up but no subnet manager has configured the port. Start one (`opensm` on a node, or on the switch). |
| `ports below 800 Gb/s` | A port trained at a lower speed. Check the cable, the switch port configuration and the adapter firmware. |
| `no subnet manager answers on mlx5_0/1 (... is ib_umad module loaded?)` | Load the module with `sudo modprobe ib_umad`; the driver normally does this. |
| `no subnet manager answers on ...` (other errors) | No subnet manager manages this fabric. Start one or check its configuration. |
| `Enroot is installed but no file in /etc/enroot/environ.d sets MELLANOX_VISIBLE_DEVICES` | Do step 1. |

## 3. Measure the bandwidth between two nodes

Test one adapter pair at a time with `ib_write_bw` from `perftest`. On the first
node start the server:

```bash
ib_write_bw -d mlx5_0 --report_gbits
```

On the second node connect to it (the first node's name or address on the
management network):

```bash
ib_write_bw -d mlx5_0 --report_gbits node01
```

The client prints a table; the `BW average[Gb/sec]` column of the last line is
the result. Compare it with the port rate from step 2. A result far below the
rate, such as half, usually means a slow PCIe link or a process running on the
other CPU socket: run both sides with `numactl --cpunodebind=<node of the adapter>`
(`cat /sys/class/infiniband/mlx5_0/device/numa_node`) and test again.

Repeat for every adapter (`mlx5_0` to `mlx5_7` on an 8-GPU system) and for a
few node pairs. The server exits after each test.

## 4. Confirm that NCCL uses InfiniBand

Run an NCCL test across two nodes from a container image that contains
[nccl-tests](https://github.com/NVIDIA/nccl-tests) built with MPI. The
TensorRT-LLM release image does (`nvcr.io/nvidia/tensorrt-llm/release:1.3.0`
has `/usr/local/bin/all_reduce_perf`, Open MPI 5 and NCCL 2.31), so a cluster
that serves with it needs no separate image. On an air-gapped cluster push the
image to the mirror registry first. Use `--mpi=pmix` or `--mpi=pmi2`, whichever the
MPI in the image supports with the cluster's PMIx.

```bash
NCCL_DEBUG=INFO srun -N 2 --ntasks-per-node=8 --gpus-per-node=8 --mpi=pmix \
    --container-image=<registry>#nvidia/tensorrt-llm/release:1.3.0 \
    all_reduce_perf -b 8 -e 8G -f 2 -g 1
```

The NCCL log must show the InfiniBand transport, for example:

```
NCCL INFO NET/IB : Using [0]mlx5_0:1/IB [1]mlx5_1:1/IB ...
NCCL INFO Channel 00/0 : 0[0] -> 8[0] [send] via NET/IB/0
```

`NET/Socket` instead of `NET/IB` means NCCL fell back to TCP: check step 1
first. If NCCL picks adapters that are not on the compute fabric (a storage or
management adapter, for example), list the right ones with
`NCCL_IB_HCA=mlx5_0,mlx5_1,...`.
