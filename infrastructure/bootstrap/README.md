# Bootstrap

One paste takes a Windows PC (Hyper-V) or a freshly installed Proxmox VE host to a working single-node Kubernetes
(K3s) cluster that Claude can drive, with [Cilium](../cilium/) as its network. It is the first component of
[Continuo](../../README.md)'s infrastructure layer.
`src/` holds the built script, `kit-bootstrap.ps1`, and its `SHA256SUMS`; `tests/check-sums.sh` checks one against
the other. Each release (tag `bootstrap-v<n>`) is made by this repo's own workflow, which fills in the paste below
with the hash of the file it uploaded. What changed: [CHANGELOG.md](CHANGELOG.md).

Release: `bootstrap-v17`

## Hyper-V, on this PC
Windows 11 Pro, Enterprise or Education (Home has no Hyper-V). Open **Windows PowerShell** (not as administrator)
and paste:

```powershell
$f="$env:TEMP\kit-bootstrap.ps1"; iwr -UseBasicParsing https://github.com/JeffBasso/continuo/releases/download/bootstrap-v17/kit-bootstrap.ps1 -OutFile $f; if ((Get-FileHash $f).Hash -ne '26170E9DB593B53A7B6B8CE302757A0DEC10B53F79060CC23F1E07DFD434DACF') { throw 'kit-bootstrap.ps1: hash mismatch, not run' }; powershell -NoProfile -ExecutionPolicy Bypass -File $f -Target hyperv
```

## Proxmox VE 8 or 9, from this PC
The script runs on the PC and reaches the host over SSH as `root`. Put your host's name or address in place of
`<name or IP>`:

```powershell
$f="$env:TEMP\kit-bootstrap.ps1"; iwr -UseBasicParsing https://github.com/JeffBasso/continuo/releases/download/bootstrap-v17/kit-bootstrap.ps1 -OutFile $f; if ((Get-FileHash $f).Hash -ne '26170E9DB593B53A7B6B8CE302757A0DEC10B53F79060CC23F1E07DFD434DACF') { throw 'kit-bootstrap.ps1: hash mismatch, not run' }; powershell -NoProfile -ExecutionPolicy Bypass -File $f -Target proxmox -ProxmoxHost <name or IP>
```

The paste checks the file's SHA-256 before it runs anything. If the hash doesn't match, it stops and runs nothing.

## What it asks you
- **Hyper-V:** one UAC prompt. If Hyper-V is off, it turns it on and asks "restart now? (Y/n)"; after you sign in
  again it carries on by itself. A later run asks for none when your account is in Hyper-V Administrators (sign out
  and in after adding it), has Modify on `C:\ProgramData\pcb-kit\bootstrap\vms`, and the `kit-nat` switch is there;
  it says which of these is missing when it does ask.
- **Proxmox:** no UAC. On first contact it prints the host's key fingerprint and pins it, then `ssh` asks for the
  host's root password once, to add the script's own SSH key. Later runs don't ask. If the host's key ever changes,
  the run stops and names the `known_hosts` file; it never accepts a changed key.

Each run prints a line per step (done, changed or failed) and a summary. A second run changes nothing.

## Keep the Proxmox VM's address
On Proxmox the VM gets its address by DHCP, with its MAC address as the client id. Give that MAC a **DHCP reservation**
in your router, so the VM keeps the same address after a reboot or a lease change. The script copes with a new
address (it rewrites the kubeconfig's `server:`), but a reserved one is simpler. For a fixed address with no DHCP,
add `-ProxmoxIp <ip>/<prefix>,gw=<gateway>` to the end of the paste.

The Hyper-V VM needs nothing: it sits on its own NAT network at `10.47.0.30`.

## Flux and your own repo
The last step installs [Flux](../flux/) and points it at Git, then waits until it has synced and the
[hello](../../apps/hello/) app is Ready. With nothing added, Flux watches this repo's `infrastructure/flux/standalone`
folder: no account, no keys, no prompts.

To have it watch a private repo of your own instead, add `-Temperament <owner>/<name>` to the end of the paste. It
watches that repo's `clusters/test` folder; add `-Environment prod` for `clusters/prod`. It reads the repo's read-only
deploy key and the environment's age key from 1Password (vaults `continuo-test` and `continuo-prod`), asks once for
each vault's service account token and keeps it encrypted to your Windows account. A throwaway VM (`-Throwaway`, its own VM
`kit-test-<name>` next to the kept one, on Hyper-V or Proxmox) is always `test`. A cluster that already watches one folder is never moved to another by a rerun: the run stops and
says what it watches now.

## Afterwards
`kubectl get nodes` works in a new terminal, `kubectl -n flux-system get kustomizations` shows what Flux applied, and
Claude Code and Claude Desktop have a Kubernetes MCP server for the cluster (`k8s-hyperv` or `k8s-proxmox`). Restart Claude Desktop when the run asks you to. To take it all out again,
run the same paste with `-Remove` added to the end.

## Licence
MIT; see the repo's [LICENSE](../../LICENSE).
