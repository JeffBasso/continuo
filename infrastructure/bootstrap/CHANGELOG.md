# Changelog: bootstrap

Releases are tagged `bootstrap-v<n>`; each one's files and hash are on its GitHub Release.

## Unreleased
- First public release: `kit-bootstrap.ps1` for Hyper-V and Proxmox VE 8 or 9, to a single-node K3s cluster with a
  Kubernetes MCP server for Claude Code and Claude Desktop.
- Hyper-V: no UAC prompt once the PC is set up for it (your account in Hyper-V Administrators, Modify on the VMs'
  folder, Hyper-V on and `kit-nat` there); when it does ask, it says which of these is missing.
