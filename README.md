# vmctl

A Mac app and command line tool that runs Virtualization.framework and QEMU virtual machines side by side. Both use the same VMs, the same folders and the same controls. The command line also runs QEMU VMs on Linux.

[![vmctl's window, with VMs in folders in the sidebar](https://brad-x.com/vmctl/vmctl-window.png)](https://brad-x.com/vmctl/)

There's a tour of the features at [brad-x.com/vmctl](https://brad-x.com/vmctl/).

## What runs a VM

A badge on each VM in the app says what runs it:

| Badge | What it is | Good for |
|---|---|---|
| **VZ** | Apple's Virtualization.framework | Linux, and macOS guests on Apple silicon |
| **QEMU-HVF** | QEMU on Hypervisor.framework | Guests with the same architecture as the Mac |
| **QEMU-HVDBT** | QEMU with the [HybridHypervisor](#credits) x86 engine | x86 guests on Apple silicon, Windows 11 included |
| **QEMU-TCG** | QEMU's own emulation | Everything else, such as PowerPC and 68k Macs |

## Features

- 3D graphics in QEMU guests: OpenGL (virgl) and Vulkan (Venus)
- UEFI with Secure Boot, and TPM 2.0
- Shared (NAT) and bridged networks
- Shared folders, and a shared clipboard for text
- Discs, disks and network interfaces that can be added and removed
- A Docker host on Fedora CoreOS that starts when a `docker` command needs it

## Install

You need macOS 26 or later, on Apple silicon or Intel. The released app brings its own QEMU, so there's nothing else to install.

**Homebrew:**

```sh
brew tap brad-x/custom
brew trust brad-x/custom
brew install --cask brad-x/custom/vmctl-app
```

**Installer:** get the `.pkg` from the [releases page](https://git.brad-x.com/brad/vmctl/releases). It installs the app and, if you want it, the `vmctl` command. Apple hasn't notarised the releases yet, so open the installer once, close the warning, then choose **Open Anyway** in System Settings > Privacy & Security.

**MacPorts:** the port in [macports-custom](https://git.brad-x.com/brad/macports-custom) builds vmctl from source and uses QEMU from MacPorts. The [product page](https://brad-x.com/vmctl/#install) has the steps.

**Linux:** there are no packages yet. [Build it](#build) and install QEMU from your distribution.

## Use the command line

The app and the command work on the same VMs.

```sh
# A Linux VM on Virtualization.framework, with an installer disc to boot from
vmctl create debian --disk 32G --cdrom path=debian.iso,boot=on

# An x86 VM on QEMU, in a folder called Linux
vmctl create Linux/debian-x86 --qemu --architecture x86_64 --memory 8G --disk 32G

# Windows 11 wants Secure Boot, a TPM and a clock in local time
vmctl create Windows/win11 --qemu --architecture x86_64 --memory 8G --disk 80G \
    --secure-boot --tpm --clock localtime

vmctl list
vmctl start debian
vmctl status debian
vmctl stop debian
```

`vmctl help` lists every command, and `vmctl help create` explains the options of one. `vmctl start NAME --gui` shows the VM in a window. On a Mac, you can close the window of a QEMU VM while it runs, and `vmctl show NAME` opens it again.

## Where VMs live

Each VM is a directory in `~/.vmctl` with its settings, disks and logs. Other directories there are folders for VMs. Set `VMCTL_HOME` to use another place.

- `vm.yaml` holds the settings of a Virtualization.framework VM.
- `vm.yml` holds those of a QEMU VM.

## Build

On a Mac, with macOS 26 and Xcode 26 or later:

```sh
cd vmctl-cli
swift build
swift test
```

| Script | What it makes |
|---|---|
| `build.sh` | The app, which uses the QEMU that's installed on your Mac |
| `package.sh <version>` | A release: the installer, a zip and the source archive, with QEMU inside. [qemu/README.md](qemu/README.md) says what it takes |
| `build-linux.sh` | Self-contained Linux binaries for x86_64 and aarch64 in `Release/linux`. It needs Docker |

| Directory | What's in it |
|---|---|
| `vmctl/Sources` | The app |
| `vmctl/Sources/VMCtlKit` | The code that the app and the command share |
| `vmctl-cli` | The `vmctl` command and the tests |
| `qemu` | The scripts that build the QEMU inside the app |

## Contribute

Report bugs and suggest features in the [issues](https://git.brad-x.com/brad/vmctl/issues), or send a [pull request](https://git.brad-x.com/brad/vmctl/pulls). You can sign in with GitHub. Changes to QEMU itself go to [brad/qemu](https://git.brad-x.com/brad/qemu).

## Credits

Fast x86 guests on Apple silicon are possible because of two people's work:

- **[nfzerox](https://github.com/nfzerox)** created HybridHypervisor, the x86 engine, for [VirtualIntelMacOnAppleSilicon](https://github.com/nfzerox/VirtualIntelMacOnAppleSilicon).
- **[AotianNeo](https://github.com/AotianNeo)** develops it further in [a fork of that project](https://github.com/AotianNeo/VirtualIntelMacOnAppleSilicon). The engine in vmctl is based on that version.

Both projects are under the MIT licence. [Our copy of the engine](https://git.brad-x.com/brad/HybridHypervisor) adds fixes and the changes that vmctl's QEMU needs.

## Licence

vmctl is under the [MIT licence](LICENSE). The QEMU inside the released app is under the GPL, version 2. The HybridHypervisor engine is under the MIT licence, and the libraries have licences of their own. Their source is in the archive next to each release.
