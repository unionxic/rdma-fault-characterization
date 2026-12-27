# RDMA Fault Characterization and Recovery

[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)
[![NCCL v2.32.6-1](https://img.shields.io/badge/NCCL-v2.32.6--1-76B900.svg)](https://github.com/NVIDIA/nccl)
[![NVSHMEM v3.8.0-0](https://img.shields.io/badge/NVSHMEM-v3.8.0--0-76B900.svg)](https://github.com/NVIDIA/nvshmem)
[![Upstream issues: 4 reported, 2 fixed](https://img.shields.io/badge/upstream%20issues-4%20reported%2C%202%20fixed-success.svg)](#upstream-contributions)

[한국어 문서](README.ko.md)

Measurements of where fault information survives and where it is lost between the NIC and the application in RDMA
communication, and library fixes that carry the cause of a failure up to the application. The targets are CPU verbs,
NVIDIA NCCL, NCCL GPU-Initiated Networking (GIN) and NVSHMEM IBGDA.

## Motivation

Distributed AI workloads depend on reliable communication between GPUs. In GPU-initiated stacks a GPU kernel posts
requests to the NIC directly, so the error of a failed request may never reach the application: the program hangs
silently or finishes with wrong values. This repository locates those points, measures them and records the work of
fixing them inside the libraries.

It asks three questions:

- Where is fault information lost between the NIC and the application?
- How far can the surviving information tell the causes apart?
- When is transparent recovery safe, and when should the failure be returned to the application instead?

## Upstream contributions

Four defects were found in NVIDIA's GPU communication libraries and reported upstream.

| Issue | Problem | Upstream status |
|---|---|---|
| [NVIDIA/nvshmem#117](https://github.com/NVIDIA/nvshmem/issues/117) | The IBGDA CPU proxy writes to the wrong word of the doorbell record. After a fault no error completion is generated and `nvshmem_quiet()` hangs | Fixed by NVIDIA in release 3.9.1 |
| [NVIDIA/nvshmem#120](https://github.com/NVIDIA/nvshmem/issues/120) | Release builds read error completions and drop them. `nvshmem_quiet()` returns normally and fetches return wrong values | Open. Fix proposed in [NVIDIA/nvshmem#127](https://github.com/NVIDIA/nvshmem/pull/127) |
| [NVIDIA/nccl#2480](https://github.com/NVIDIA/nccl/issues/2480) | `NCCL_GIN_GDAKI_NIC_HANDLER=6` passes init and then stalls silently | Fixed by NVIDIA on the dev branch |
| [NVIDIA/nccl#2483](https://github.com/NVIDIA/nccl/issues/2483) | A failed GIN put is invisible to device code and the wait never ends | Open. Fix proposed in [NVIDIA/nccl#2500](https://github.com/NVIDIA/nccl/pull/2500) |

All four are also fixed against the release sources in [`v2/patches/`](v2/patches).

## Key findings

| Item | Result |
|---|---|
| Error propagation after the fixes | 0 hangs in 120 NCCL reproduction runs. The failure is returned together with its cause |
| Cause preservation | A following flush overwrites the cause in the CQE. The first error kept by the NIC in the QP context restores it |
| Error classification | 10 of the 13 CQE syndromes defined by the driver were reproduced |
| Death verdict (NCCL GIN) | A rank killed during a transfer is judged dead in about 0.5 s by the ring neighbour that was sending to it. The unmodified library stalls for about 58 s. 0 false verdicts |
| Normal-path cost | NCCL +0.1–0.9%, NVSHMEM +1–2% over the unmodified libraries |
| Transparent recovery | Designed and measured (860 runs between two machines), then stopped. Rebuilding a failed QP from one side is not safe |

Time to learn that a peer process is dead:

| Method | Time | Extra communication | Limit |
|---|---|---|---|
| PyTorch NCCL heartbeat monitor | 480 s (default) | none | detects the hang only, not the cause |
| NCCL default (retries exhausted) | about 58 s | none | cannot tell a death from a path failure |
| Elastic training heartbeat (TorchElastic) | 15 s (default) | required | needs a separate channel and agents, restarts all workers |
| `NCCL_IB_TIMEOUT` reduced to 14 | 3.5–3.8 s | none | longer transient faults also become errors (inferred) |
| This work | about 0.5 s | none | 0 false verdicts |

The two defaults were read from the sources and were not measured here. All other numbers are measurements on the
environment below and are not general performance guarantees.

## Repository structure

| Path | Contents |
|---|---|
| [`v3/`](v3) | Follow-up in progress (2026-12): NVSHMEM v3.9.1-0 patches that make a per-QP quiet wait for its QP and return a failed QP as a status, with their tests (Korean) |
| [`v2/`](v2) | Current work: diagnosis, death verdict and their evaluation |
| [`v2/patches/`](v2/patches) | Patches against NCCL v2.32.6-1 and NVSHMEM v3.8.0-0 |
| [`v2/repro/`](v2/repro) | Fault reproduction programs |
| [`v2/RECORD.md`](v2/RECORD.md) | Detailed record of the experiments (Korean) |
| [`v1/`](v1) | First phase (2026-09 to 2026-11-18): fault propagation measurements and 24 pre-registered experiments |
| [`v1/harness/`](v1/harness) | Fault injection and measurement tools |
| [`v1/DATA.md`](v1/DATA.md) | Raw data releases and checksums |
| [`v1/ERRATA.md`](v1/ERRATA.md) | Corrections to earlier results |

## Getting started

```
git clone https://github.com/unionxic/rdma-fault-characterization.git
cd rdma-fault-characterization
```

Suggested reading order: [`v2/README.md`](v2/README.md), [`v2/RECORD.md`](v2/RECORD.md), [`v2/repro/`](v2/repro),
[`v2/patches/`](v2/patches), [`v1/DATA.md`](v1/DATA.md), [`v1/ERRATA.md`](v1/ERRATA.md).

The experiments need RDMA NICs, CUDA GPUs and the library versions listed below.

## Methodology

- Pre-registration (v1): hypothesis, prediction, criteria and repetition count were fixed before each measurement and
  recorded with Git tags and hashes. 24 experiments, all closed. Deviations are recorded with date and reason.
- Blind test (v1): the fault schedule was sealed, and the judge committed a verdict before it was opened.
- Raw logs are published as GitHub Releases with checksums.
- Negative results are kept. Earlier results that no longer hold are listed in the errata, not removed.
- The v2 record marks every statement as measured, inferred or unverified.

## Experimental environment

| Component | Configuration |
|---|---|
| Network | 100 GbE RoCE v2, two nodes connected directly |
| NIC | NVIDIA ConnectX-6, firmware 20.43.4100 |
| GPUs | NVIDIA Quadro RTX 5000, NVIDIA RTX A4000 |
| NCCL | v2.32.6-1 |
| NVSHMEM | v3.8.0-0 |

## Scope and limitations

This repository is a research artifact, not a production fault-tolerance framework.

- One pair of nodes and one NIC model. The results are limited to mlx5-based stacks.
- All faults were injected by software. Physical faults such as cable or firmware defects are not covered.
- The death verdict was not tested under real congestion in a switched network.
- Transparent recovery is not provided. After a failure the path is: return the error with its cause, shrink the
  communicator, re-run the step.
- A rebuild agreed by both sides over a separate channel is left as future work. It was neither built nor measured.

The measurements and patches were completed in 2026-11.

## Contributing

Issues and discussion are welcome, in particular reproductions on other hardware, discrepancies in the results and
further failure modes. Please open a GitHub issue before a substantial change.

## Citation

```
RDMA Fault Characterization and Recovery.
https://github.com/unionxic/rdma-fault-characterization
```

## License

MIT License. Third-party library code and patches remain under their upstream licenses.
