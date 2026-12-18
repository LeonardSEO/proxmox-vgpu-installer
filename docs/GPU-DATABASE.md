# GPU database audit (anomixer fork vs local)

Compared `anomixer/proxmox-vgpu-installer` `gpu_info.db` (tree `1e9e2b65`) with `data/gpu_info.psv` in
December 2026.

- Both contain **1087** device IDs; exactly the same set (0 only-fork, 0 only-local).
- 317 rows differ:
  - **315 driver branch lists**: the fork still lists older branches (for example `16;15`, `17;16`)
    and old maxima; the local catalog was updated in 2.2.0 from NVIDIA's last-supported matrix
    (Pascal/Maxwell 16.x, V100/Quadro RTX/M10 through 19.x, T4/Ampere/Ada/Hopper/Blackwell through 21.x).
  - **1 support status**: device `1431` Tesla M4 is `No` locally (never vGPU-capable) and `Native` in the fork.
    Local value kept; covered by a regression test.
  - **2 chip labels**: devices `23b0` and `23f0` are labelled GH100 locally and GB100 in the fork.
    The local label was kept pending a public NVIDIA PCI-ID entry; both are Blackwell-class chip identifiers
    and the labels do not affect capability or driver selection.
- No GPU descriptions differ.

`tools/check-upstream.sh` now reports any device ID that appears in the fork database but not in the local PSV.
The fork database is a compatibility cross-check, not an authoritative source for branch support.
