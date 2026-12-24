---
name: vmctl-dev
description: Change, build and test vmctl (the SwiftUI app for Virtualization.framework + QEMU VMs), qemuctl's CLI/TUI, and their MacPorts ports (vmctl, qemuctl, vmnet-helper, py-virt-firmware) without touching the user's real VMs. Use for any vmctl/qemuctl change, a port bump, or testing the app on the test Mac.
---

# vmctl / qemuctl development

> **Machines and paths.** This names roles, not machines: **the test Mac** (Apple silicon, macOS 27, Xcode 27, reached with `ssh $TEST_MAC`) and **the Intel Mac** (macOS 26, Xcode 26.3, where Claude's shell runs). `$SRC` is where the repositories are checked out, `$BENCH` the engine test bench on the test Mac, `$GLTEST` the GL test directory (test disk images, `run*.sh`, `tools/winid`, a CGWindowList helper that prints window ids) and `$W11D_TOOLS` the Windows debugging tools. Keep your own host names, paths and addresses in your Claude memory or a `CLAUDE.local.md`, not in this repository.

Repos: `$SRC/vmctl` (app in `vmctl/Sources`, CLI in `vmctl-cli`, VMCtlKit shared via symlink), `$SRC/qemuctl` (`Python/qemuctl.py`), `$SRC/macports-custom` (ports `emulators/vmctl`, `sysutils/qemuctl`, `net/vmnet-helper`, `python/py-virt-firmware`, `emulators/qemu-hvdbt`). Every change: branch + `tea pr create --repo brad/<repo>` (qemuctl's remote is http://, so tea needs `--repo`). The user merges.

## Rules
- The app never builds QEMU command lines: add what it needs to qemuctl's CLI (JSON, non-interactive flags) and call that.
- Never test against the user's VMs (`~/.vmctl`, shared by qemuctl and vmctl since 2026-12-07): use a temporary base path (`qemuctl -b /tmp/x ...`, and `VMCTL_HOME=/tmp/x/vms` for the app). Copying their vm.yml/vm.yaml files (configs only, no disks) into /tmp/x is fine for realistic test data.
- No firmware from UTM.app. No Apple ID: build unsigned, `codesign --force --sign - --entitlements vmctl/vmctl.entitlements`.

## Test qemuctl changes
- the Intel Mac (macOS 26) or the test Mac (`ssh $TEST_MAC`, M2, macOS 27; prefix commands with `export PATH=/opt/local/bin:$PATH` over ssh).
- Run the branch file directly with the Python the installed qemuctl uses (the `exec` line of `$(which qemuctl)`; MacPorts: `/opt/local/bin/python3.14`): `/opt/local/bin/python3.14 <path>/qemuctl.py -b /tmp/x <cmd>`; on the test Mac scp it to /tmp first.
- Write multi-step tests as a bash script (zsh doesn't word-split `$VAR` commands).
- To see the QEMU command/env without a VM: `QEMU_CUSTOM_BINARY: /tmp/x/fake` in a throwaway vm.yml (script writing each of `"$@"` on its own line, so a split argument shows); throwaway vm.yml needs UUID and VNC_PORT.
- Regression check for any change to how the command line is built: copy every real vm.yml from both Macs (configs only) into /tmp, set `QEMU_CUSTOM_BINARY` to the fake in each, `start` each with master's qemuctl.py and with the branch's, and diff the recorded argv; they must be identical unless the change means them to differ.
- QEMU starts without a shell (`shlex.split` of the built string): every path or name in it goes through `qemu_cmd_arg()` (`shlex.quote`). Names may contain spaces.
- Real boots: overlay the test disks, never the originals: `qemu-img create -f qcow2 -b $GLTEST/disk-amd64.qcow2 -F qcow2 /tmp/x/VM/root` (x86, BIOS boot, cloud-init user `tester`, provisioned for MAC "52:54:00:12:34:56" — quote it in YAML). Guest IP on vmnet: `arp -an | grep <subnet>` (leases are keyed by client-id). `qemuctl screenshot` shows the screen.
- Clean up `/tmp/x` and processes afterwards (`pgrep -fl /tmp/x`).
- A throwaway vm.yml with both `NETWORKS` and `NETWORK_MODE` is rejected: drop both (or keep only `NETWORKS`). Older VMs use `<name>.yml` instead of `vm.yml`.
- Per-VM settings run through the same places as `HVDBT_ENGINE` / `RTC_BASE`: `optional_fields` (create), `scalar_map` (edit), the argparse flags of both, and the TUI (options list, row, picker, form defaults, state from the config, argv, `a.<field>`).

## Build and test the app
- The sidebar is one folder tree for both kinds (VZ VMs are directories with `vm.yaml`, QEMU VMs come from `qemuctl list --json`), each row badged VZ / QEMU-HVF / QEMU-HVDBT / QEMU-TCG (`Hypervisor` in SidebarFolders.swift). The sidebar is at least 250 pt wide; check long names still fit after row changes.
- Build on the Intel Mac (Xcode 26.3): `xcodebuild -project vmctl.xcodeproj -scheme vmctl -configuration Debug -derivedDataPath <scratch>/dd CODE_SIGN_IDENTITY=- CODE_SIGNING_REQUIRED=NO build`. The test Mac's Xcode 27 can't resolve packages (components out of date).
- Ghostty on the Intel Mac has no Screen Recording, so test visually on the test Mac: codesign the .app (above), `rsync` it to the test Mac's /tmp, make a wrapper `printf '#!/bin/sh\nexport PATH=/opt/local/bin:/opt/local/sbin:$PATH\nexec /opt/local/bin/python3.14 /tmp/x/qemuctl.py -b /tmp/x/vms "$@"\n'` (without PATH, qemuctl run over ssh can't find QEMU) (or `exec /opt/local/bin/qemuctl -b /tmp/x/vms` to test only the app), and launch in the GUI session: `sudo -n launchctl asuser $(id -u) sudo -n -u $(id -un) /usr/bin/env VMCTL_HOME=/tmp/x/vms QEMUCTL_PATH=/tmp/x/qemuctl /tmp/x/vmctl.app/Contents/MacOS/vmctl &`. The app restores the sidebar width the user last had, so a changed default width only shows through a raised minimum.
- Screenshot: `$GLTEST/tools/winid vmctl` → id of the `[vmctl]` window → `screencapture -x -o -l <id> f.png; sips -Z 1100 f.png`, scp back, Read it. `-l` captures the window even when it isn't on screen (another app full screen, another Space). The app's own PID: `ps -axo pid=,command= | awk '$2=="/tmp/x/vmctl.app/Contents/MacOS/vmctl"{print $1}'` (`pgrep -f … | tail -1` can return the sudo wrapper).
- VMCtlKit code without a CLI command (e.g. `VMCtl.rename`): build the CLI with a temporary hook at the top of main.swift (an env var that calls the function inside `MainActor.assumeIsolated` and exits), codesign it with the entitlements, test against a `VMCTL_HOME` under /tmp, then restore main.swift. A VZ VM looks running to VMCtlKit when its `vm.state` names a live `host_pid`. On the Intel Mac a VZ VM with an empty disk stops at once ("Internal Virtualization error"), so it can't be kept running there.
- No clicking over ssh (no UI scripting): drive state with the CLI (e.g. `start --detach -g` in the GUI session with PATH set, `mvdir`), restart the app to change selection (it selects the first VZ VM, else the first QEMU VM by name). Kill with `sudo -n pkill -f /tmp/x/vmctl.app`.
- The app auto-refreshes every 10 s.

## Test ports
- `port lint --nitpick` in the port dir; unknown-dependency errors for not-yet-indexed sibling ports are expected.
- To build ports that depend on each other: push the branch, then in the MacPorts source clone (`/opt/local/var/macports/sources/macports-custom`, brad-owned) `git switch -c <x>-test origin/<branch> && portindex`, `sudo -n port -N destroot <port>`, then restore: `git restore` any copied files, `git switch master && git branch -D <x>-test && git pull --ff-only && portindex`, remove the `work` symlinks MacPorts leaves in port dirs.
- `port destroot` INSTALLS the run dependencies — tell the user what got installed. Destrooting vmctl installs AND activates the branch's qemuctl: afterwards `sudo port -f activate qemuctl @<previous>` and `sudo port uninstall qemuctl @<test version>` so the user's Mac is as it was.
- SwiftPM inside MacPorts: `CFFIXED_USER_HOME`/`HOME` into the work dir, `-packageCachePath`, `-IDEPackageSupportDisableManifestSandbox=YES` (xcodebuild) / `--disable-sandbox` (swift build).
- Xcode 27 (the test Mac): swiftc's macro plugin sandbox (SwiftUI @State) also can't nest in MacPorts' → `OTHER_SWIFT_FLAGS=-disable-sandbox`; SwiftPM multi-arch output moved to .build/out (use --show-bin-path); Xcode 27 resolves vmctl-cli as a local package with the app, so their package versions must agree. Test port builds on BOTH Macs (Xcode 26.3 on the Intel Mac, 27 on the test Mac).
- vmnet-helper must be signed with upstream's `building/entitlements.plist` or it fails as a user on macOS 26+ (`VMNET_FAILURE`).
- When qemuctl or vmctl change, bump `git.branch` (commit) and `version` in their ports, and the formula's `revision:`/`version` in homebrew-custom (both package managers, every time). A second bump on the same date keeps the version and raises `revision` (port) / adds `revision N` (formula).
