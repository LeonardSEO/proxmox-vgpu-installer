# Security policy

## Report a vulnerability privately

[Open a private security advisory](https://github.com/LeonardSEO/proxmox-vgpu-installer/security/advisories/new) for this repository. You can also select **Security → Report a vulnerability** on GitHub. Keep sensitive details out of public pull requests and comments.

Include the following information when available.

- Installer version or commit, Proxmox VE version and kernel series
- Affected component and the conditions required to trigger the problem
- Expected behavior, observed behavior and impact on the host or guests
- A minimal reproduction using synthetic data and redacted output

Remove hostnames, public IPs, tokens, private keys, license data and signed download URLs. Review diagnostic reports before sharing them.

## Scope and follow-up

Reports about the installer, bundled scripts and repository workflows are welcome. Indicate whether the behavior occurs on the current `main` branch if you already know. You do not need to reproduce a problem on a production host.

Use the private advisory to discuss the report, coordinate a fix and agree on disclosure timing. For routine driver or kernel compatibility problems, start with the [troubleshooting guide](docs/TROUBLESHOOTING.md).
