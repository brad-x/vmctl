# vmctl

A lightweight CLI and GUI for managing [vfkit](https://github.com/crc-org/vfkit) virtual machines on macOS, with [vmnet-helper](https://github.com/lima-vm/socket_vmnet) networking and VirtioFS shared folders.

## Overview

vmctl manages the full lifecycle of vfkit-based VMs — creation, startup, shutdown, and status monitoring. Each VM is stored as a self-contained directory under `~/.vmctl/` (in folders if you like) with a YAML configuration, disk images, and persistent MAC addresses.

Key features:

- **Declarative VM configuration** via `vm.yaml`
- **Multiple network interfaces** — shared (NAT) and bridged modes via vmnet-helper
- **Stable MAC addresses** — deterministically generated per VM/interface, persisted across reboots
- **Automatic IP discovery** — reads macOS DHCP leases and ARP tables
- **VirtioFS shared folders** — share host directories with the guest
- **Extra disks** — attach additional sparse disk images
- **CD/DVD drives** — saved with the VM, changeable while it runs, one of them bootable; the same for QEMU VMs
- **Daemon monitoring** — background thread watches vfkit and cleans up on exit
- **GUI app** — native macOS SwiftUI interface using the same VMCtlKit library
- **QEMU VMs in the GUI** — the app also lists and runs [qemuctl](https://git.brad-x.com/brad/qemuctl) VMs (see below)

## QEMU VMs in the GUI app

When [qemuctl](https://git.brad-x.com/brad/qemuctl) is installed (`~/.local/bin`, `/opt/local/bin`,
`/usr/local/bin` or `/opt/homebrew/bin`), the app shows its VMs in the sidebar alongside the
Virtualization-framework VMs, in one tree: both kinds live in `~/.vmctl` and share its
folders (e.g. `Linux/Gentoo` under a Linux folder). A badge on each VM says what runs it:
**VZ** (Virtualization.framework), **QEMU-HVF** (QEMU on Hypervisor.framework, the Mac's own
architecture), **QEMU-HVDBT** (QEMU with the HybridHypervisor x86 engine) or **QEMU-TCG**
(QEMU emulating). VMs of both kinds and folders are moved by dragging them. It can create, start, stop, reset and power them off, change discs,
change their memory, CPUs, display and device settings, networks, disks, shared folders,
Secure Boot and TPM, create and rename folders, and move VMs and folders by dragging them
(not while a VM involved is running).

qemuctl stays the engine: the app runs its CLI (`list --json`, `start --detach`, `edit`,
`screenshot`, …) and never builds QEMU command lines itself, so the qemuctl TUI and CLI see
the same VMs and settings. QEMU draws its own display window; **Show Display** brings it to
the front, and the detail pane shows a live picture of the screen.

Requirements: qemuctl with JSON output, detached start, folders and Secure Boot/TPM (qemuctl PRs #32–#37),
`~/.vmctl` as its home (the app passes `-b ~/.vmctl`; qemuctl defaults to it since the PR that skips vmctl's VMs), and for
networked QEMU VMs vmnet-helper with passwordless sudo, as for vfkit VMs.
`QEMUCTL_PATH=/path/to/qemuctl` in the app's environment overrides the search (development).

### Moving from ~/.vfkit and ~/.qemuctl

Earlier versions kept vmctl's VMs in `~/.vfkit` and qemuctl's in `~/.qemuctl`. Nothing moves
them automatically. Stop every VM, quit the app, then:

```sh
mkdir -p ~/.vmctl
mv -n ~/.vfkit/* ~/.vmctl/ && rmdir ~/.vfkit
mv -n ~/.qemuctl/* ~/.vmctl/ && rmdir ~/.qemuctl
```

`mv -n` never overwrites: a VM with the same name in both stays behind (and `rmdir` fails), so rename one and move it then.
Downloaded macOS restore images move from `~/.vfkit/.ipsw` to `~/.vmctl/.ipsw` the same way
(`mv ~/.vfkit/.ipsw ~/.vmctl/` before the `rmdir`).

## Requirements

- macOS 15+
- [vfkit](https://github.com/crc-org/vfkit) installed at `/opt/vfkit/bin/vfkit`
- [vmnet-helper](https://github.com/nirs/vmnet-helper) at `/opt/vmnet-helper/bin` or `/opt/local/bin` (MacPorts: `sudo port install vmnet-helper` from macports-custom)
- macOS 15 and earlier: passwordless sudo for `vmnet-helper` (the MacPorts port installs the rule); macOS 26 and later run it without sudo

## Installation

### Build from source

```bash
git clone https://github.com/brad-x/vmctl.git
cd vmctl/vmctl-cli
swift build -c release
sudo cp .build/release/vmctl /usr/local/bin/vmctl
```

### Linux

`./build-linux.sh` builds self-contained binaries for x86_64 and aarch64 in `Release/linux`
(it needs docker). Virtualization.framework VMs are for macOS only, QEMU VMs run on both.

### From the GUI app

If you installed the vmctl GUI app, the CLI is bundled inside:

```bash
sudo ln -sf /Applications/vmctl.app/Contents/MacOS/vmctl-cli /usr/local/bin/vmctl
```

## Usage

### Create a VM

```bash
# Create with defaults (4 CPUs, 4 GB RAM, 64 GB disk, shared NAT network)
vmctl create myvm

# Create with custom resources
vmctl create myvm --cpus 8 --memory 16G --disk 128G

# Create with a bridged network
vmctl create myvm --cpus 4 --memory 8G \
  --network "name=eth0,mode=bridged,interface=en0"

# Create with custom shared network range
vmctl create myvm \
  --network "name=eth0,mode=shared,start=10.0.4.10,end=10.0.4.200,mask=255.255.255.0"

# Create with multiple networks
vmctl create myvm \
  --network "name=eth0,mode=shared,start=10.0.4.10,end=10.0.4.200,mask=255.255.255.0" \
  --network "name=eth1,mode=bridged,interface=en0"

# Create with extra disks
vmctl create myvm --cpus 4 --memory 8G \
  --extra-disk data:100G --extra-disk scratch:50G
```

### Start a VM

```bash
# Start headless
vmctl start myvm

# Start with GUI display
vmctl start myvm --gui

# Attach a disc for this start only (see CD/DVD drives for discs that stay)
vmctl start myvm --gui --iso /path/to/installer.iso
```

### QEMU VMs

QEMU VMs (directories with a `vm.yml`) are moving here from qemuctl. These commands take
them too, on macOS and Linux; for the rest, still use qemuctl:

```bash
vmctl list
vmctl start Linux/Gentoo            # in the background, with VNC
vmctl start Linux/Gentoo --gui      # in a window; --detach returns once it runs
vmctl show Linux/Gentoo             # open its window again (macOS)
vmctl stop Linux/Gentoo             # shut down; --force turns it off
vmctl reset Linux/Gentoo
vmctl qemu-command Linux/Gentoo     # show the QEMU command
```

The name alone (`Gentoo`) is enough if only one VM is called that. A `vmctl` process stays
with each running VM; its output is in `start.log` in the VM's directory.

### CD/DVD drives

A VM has one empty drive unless it's created with `--cdrom` (repeatable, up to four:
a file, `path=<file>,boot=on`, `empty`, or `none`). Drives are numbered from 0, every
change is saved, and a running VM changes at once:

```bash
vmctl attach myvm --cdrom ~/iso/debian.iso --boot   # insert; first empty drive, else 0
vmctl attach myvm --cdrom ~/iso/tools.iso --new     # in an added drive
vmctl detach myvm --drive 1                         # eject
vmctl detach myvm --drive 1 --remove                # take the drive away (stopped VMs)
vmctl boot-disc myvm --drive 0                      # or --none
```

The disc to boot from is tried before the disk at every start, until you turn that off or
eject it. macOS guests can use discs but not boot from them. The guest sees each disc as a
USB drive.

### Stop a VM

```bash
vmctl stop myvm
```

Sends `SIGTERM` to vfkit, waits up to 15 seconds, then `SIGKILL` if needed. Cleans up vmnet-helper processes automatically.

### Check VM status

```bash
vmctl status myvm

# Clear stale state if a VM didn't shut down cleanly
vmctl status myvm --clean
```

### List all VMs

```bash
# Table format
vmctl list

# JSON output (used by the GUI app)
vmctl list --json
```

Example output:

```
NAME                 STATUS     PID      CPUS   MEM MB   INTERFACE  MAC                  IP
────────────────────────────────────────────────────────────────────────────────────────────
Fedora               running    12345    8      10240    eth0       02:38:eb:e3:66:ec    10.0.4.15
                                                         eth1       02:60:c3:99:33:19    192.168.1.42
Gentoo               stopped             10     16384    eth0       02:72:f4:9c:d1:24
```

## VM Directory Structure

VMs live in `~/.vmctl` (`VMCTL_HOME` overrides it), shared with qemuctl: a directory holding
`vm.yaml` is a vmctl VM, one holding `vm.yml` a qemuctl VM, and any other directory is a
folder. A VM can be in a folder (`~/.vmctl/Linux/myvm`); `vmctl start myvm` finds it by its
name in any folder. New VMs start at the top level. Each VM looks like:

```
~/.vmctl/myvm/
├── vm.yaml              # VM configuration
├── vm.uuid              # Unique VM identifier
├── vm.state             # Runtime state (when running)
├── vm.log               # Daemon and vfkit logs
├── vfkit.img            # Root disk image (sparse)
├── efi-variable-store   # EFI NVRAM (created by vfkit)
├── data.img             # Extra disk (if configured)
└── mac_addrs/           # Persistent MAC addresses
    ├── <uuid>_eth0.mac
    └── <uuid>_eth1.mac
```

## Configuration

The `vm.yaml` file controls all VM settings:

```yaml
vm:
  name: myvm
  cpus: 8
  memory_mb: 16384
  disk: vfkit.img
  efi_store: efi-variable-store
networks:
- name: eth0
  mode: shared
  start_address: 10.0.4.10
  end_address: 10.0.4.200
  subnet_mask: 255.255.255.0
- name: eth1
  mode: bridged
  interface: en0
extra_disks:
- name: data
  path: data.img
cdroms:
- path: /Users/brad/iso/debian.iso
  boot: true
- {}                # an empty drive
shared_folders:
- path: /Users/brad/Projects
  tag: projects
- path: /Users/brad/shared
  tag: shared
```

### Network Modes

| Mode | Description | Required Fields |
|------|-------------|-----------------|
| `shared` | NAT via vmnet-helper | `start_address`, `end_address`, `subnet_mask` |
| `bridged` | Bridged to a host interface | `interface` (e.g. `en0`) |

### Shared Folders

Shared folders use VirtioFS. In the guest, mount them with:

```bash
# Linux guest
mount -t virtiofs projects /mnt/projects

# Or in /etc/fstab
projects  /mnt/projects  virtiofs  defaults  0  0
```

### Memory and Disk Sizes

Sizes accept suffixes: `M` (MiB), `G` (GiB), `T` (TiB). Plain numbers are treated as MiB.

```
512M  = 512 MiB
4G    = 4 GiB
1T    = 1 TiB
16384 = 16384 MiB
```

Disk images are created sparse — a 128G disk uses only as much space as its contents require.

## Architecture

vmctl is split into two components:

- **VMCtlKit** — a Swift library containing all VM management logic (config parsing, process management, state tracking, IP lookup). Used by both the CLI and GUI.
- **vmctl** — a CLI binary using [swift-argument-parser](https://github.com/apple/swift-argument-parser) that wraps VMCtlKit.

The GUI app (built separately in Xcode) imports VMCtlKit as a local Swift package and calls the same APIs directly — no shelling out.

### Process Management

When a VM starts, vmctl:

1. Launches `vmnet-helper` for each network interface (via `sudo`)
2. Waits for each vmnet socket to appear
3. Launches `vfkit` with all devices configured
4. Writes a state file (`vm.state`) with PIDs
5. Monitors vfkit on a background thread
6. On vfkit exit, terminates vmnet-helpers and clears state

### MAC Address Generation

MAC addresses are deterministic — generated from a UUID v5 hash of `<vm-uuid>:<interface-name>`, prefixed with `02:` (locally administered). Once generated, they're persisted to disk and reused on every boot, ensuring stable DHCP leases.

## License

MIT
