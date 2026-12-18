# Contributing to the Proxmox vGPU Installer

This fork builds on [wvthoog’s installer](https://github.com/wvthoog/proxmox-vgpu-installer). Open pull requests against **LeonardSEO/proxmox-vgpu-installer → main**. Check the base repository before you submit, since GitHub may suggest the upstream project.

## What to include

- **GPU support** — Include the model, PCI ID, chip and a source for the supported driver branches. Check the existing entry with `./proxmox-installer.sh --lookup-gpu 1eb8`, replacing `1eb8` with your device ID.
- **Driver updates** — Link the release notes and identify the tested kernel series. Follow the pipe-separated format in [drivers.tsv](data/drivers.tsv). Leave unknown values empty.
- **Bug fixes** — Describe the expected and observed behavior, Proxmox version, running kernel and driver release. Add a regression test when possible. For sensitive reports, follow the [security policy](SECURITY.md).

Keep each pull request focused. Exclude driver binaries, license files, signing keys and unredacted host logs.

## Test your change

From the repository root, run the container wrapper with Docker available.

```bash
tests/docker-test.sh
```

The wrapper runs ShellCheck and exercises the installer with mocked Proxmox commands. Run the suite in disposable containers because it writes to `/etc`. In your pull request, list the checks you ran and identify any results from physical hardware separately.

Please follow the [code of conduct](CODE_OF_CONDUCT.md). Contributions are covered by the [MIT license](LICENSE).
