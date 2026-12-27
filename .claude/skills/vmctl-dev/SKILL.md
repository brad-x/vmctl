---
name: vmctl-dev
description: Change, build and test vmctl (the SwiftUI app and the command line for Virtualization.framework and QEMU VMs, on macOS and Linux) and its packages (vmctl, vmnet-helper, py-virt-firmware) without touching the user's real VMs. Use for any vmctl change, a package bump, or testing the app on the test Mac.
---

# vmctl development

> **Machines and paths.** This names roles, not machines: **the test Mac** (Apple silicon, macOS 27, Xcode 27, reached with `ssh $TEST_MAC`) and **the Intel Mac** (macOS 26, Xcode 26.3, where Claude's shell runs). `$SRC` is where the repositories are checked out, `$BENCH` the engine test bench on the test Mac, `$GLTEST` the GL test directory (test disk images, `run*.sh`, `tools/winid`, a CGWindowList helper that prints window ids) and `$W11D_TOOLS` the Windows debugging tools. Keep your own host names, paths and addresses in your Claude memory or a `CLAUDE.local.md`, not in this repository.

Repos: `$SRC/vmctl` and `$SRC/macports-custom` (ports `emulators/vmctl`, `net/vmnet-helper`, `python/py-virt-firmware`, `emulators/qemu-hvdbt`). Every change: branch + `tea pr create --repo brad/<repo>`. The user merges. qemuctl and qemu-netctl were retired on 2026-12-27: vmctl does what they did.

## Layout
- `vmctl/Sources/VMCtlKit` is the shared code; the CLI's `vmctl-cli/Sources/VMCtlKit` is a symlink to it. The app compiles it into itself (no separate module), so type names must not clash with the app's.
  - `QEMU/`: settings (QEMUConfig, QEMUSettings, QEMUConfigFile), the command (QEMUCommandBuilder and its extensions), the running VM (QEMUVM, QMPClient, QEMURunner). `Mac/`: Virtualization.framework, left out on Linux by Package.swift. `Linux/`: shared networks; builds everywhere, so its tests run on a Mac.
- `vmctl-cli/Sources/vmctl-cli`: the commands. **Declare each command once**, with `#if os(macOS)` only around the Virtualization part; never one copy per platform.
- A QEMU VM has a `vmctl start NAME --foreground` process that stays with it, starts vmnet-helper, swtpm and virtiofsd, and cleans up. The app starts it through `Contents/MacOS/vmctl-cli` in its bundle.
- The app target's default actor isolation is `nonisolated`, as in the package. Slow work goes through `inBackground` / `QEMUManager.withVM`.

## Rules
- Code should be readable for someone with 1-3 years of Swift: small well-named types and functions, comments that say why.
- **QMP only**, never QEMU's text monitor. A QMP socket serves one client; macOS refuses a second one (`ECONNREFUSED`), which doesn't mean that QEMU is shutting down. Only a missing socket does.
- State is evaluated, never timed: the lock on `vm.pid` says whether QEMU lives, `qmp.sock` whether the guest does, an answer to `query-status` whether it's ready.
- Never test against the user's VMs in `~/.vmctl`: set `VMCTL_HOME=/tmp/x`. Copies of their vm.yml/vm.yaml (configs only) are fine as test data.
- `vm.yml` is edited in place (QEMUConfigFile), so settings that vmctl doesn't know stay. Test values that YAML could misread, such as an all-digit MAC address.
- No firmware from UTM.app. No Apple ID: build unsigned, `codesign --force --sign - --entitlements vmctl/vmctl.entitlements`.

## Build and unit tests
- macOS: `cd vmctl-cli && swift build && swift test`. The binary is `$(swift build --show-bin-path)/vmctl-cli`.
- App, on the Intel Mac: `xcodebuild -project vmctl.xcodeproj -scheme vmctl -configuration Debug -derivedDataPath <scratch>/dd CODE_SIGN_IDENTITY=- CODE_SIGNING_REQUIRED=NO build`. For both architectures add `ARCHS="arm64 x86_64" ONLY_ACTIVE_ARCH=NO`, after a universal release build of the CLI in `vmctl-cli/.build/apple/Products/Release` (see `build.sh`), which the app embeds.
- Linux: `./build-linux.sh` (a Swift container with the static SDK, needs Docker) runs the tests and writes static binaries to `Release/linux`. Try them in a Debian container; one with VMs on shared networks needs `--privileged`, `/dev/net/tun` and a setuid `qemu-bridge-helper`.
- Don't edit files while a build runs, and check which binary a test really used.

## Test QEMU VMs
- On the test Mac, put MacPorts on the PATH first (`export PATH=/opt/local/bin:$PATH`). When you replace a binary there, `rm` the old one first: macOS kills a program whose file was overwritten in place, without a message.
- `vmctl qemu-command NAME [--gui]` shows a VM's QEMU command without starting it. After a change to the command builder, compare its output with that of the last release for copies of all real configs.
- Real boots: overlay the test disks, never the originals: `qemu-img create -f qcow2 -b $GLTEST/disk-amd64.qcow2 -F qcow2 /tmp/x/VM/root` (x86, BIOS boot, cloud-init user `tester`, provisioned for MAC "52:54:00:12:34:56"). `vmctl list` shows a guest's IP address, `vmctl screenshot` its screen.
- Write multi-step tests as a bash or Python script (zsh doesn't word-split `$VAR`).
- 68k VMs need a `Quadra800.ROM` in their folder. Work with copies of the user's.
- Clean up `/tmp/x` and processes afterwards (`pgrep -fl /tmp/x`).

## Test the app
- The sidebar is one folder tree for both kinds of VM, each row badged VZ / QEMU-HVF / QEMU-HVDBT / QEMU-TCG. It is at least 250 pt wide; check long names after row changes. The app refreshes every 10 s.
- Test visually on the test Mac (Ghostty on the Intel Mac has no Screen Recording): codesign the .app, `rsync` it to /tmp/x, and launch it in the GUI session with a bare environment, as Finder would: `sudo -n launchctl asuser $(id -u) sudo -n -u $(id -un) /usr/bin/env -i HOME=$HOME USER=$USER PATH=/usr/bin:/bin:/usr/sbin:/sbin VMCTL_HOME=/tmp/x/vms /tmp/x/vmctl.app/Contents/MacOS/vmctl &`.
- Screenshot: `$GLTEST/tools/winid vmctl` → id of the `[vmctl]` window → `screencapture -x -o -l <id> f.png; sips -Z 1100 f.png`, scp back, Read it. `-l` also captures a window that isn't on screen.
- No clicking over ssh. To run the app's own actions, build it with a temporary file that is never committed: a function called from ContentView's `.onAppear` when an environment variable is set, which calls QEMUManager, VMLibrary and VMManager and writes a log. Remove it before committing, and say in the PR that no buttons were clicked.
- On the Intel Mac a Virtualization VM with an empty disk stops at once ("Internal Virtualization error").

## Open release pull requests

- Fetch the current default branches and confirm the intended source PRs are merged before pinning their merge commits. Use separate PRs for MacPorts and Homebrew. Bump only the packages whose source changed.
- Use the signed-in `tea` profile for Gitea and `gh pr create --repo <owner>/homebrew-custom --body-file <file>` for GitHub. For an HTTPS checkout that does not already use GitHub CLI credentials, use `git -c credential.helper= -c 'credential.helper=!gh auth git-credential' push -u origin <branch>` to limit the helper to that push.
- If Gitea DNS fails in a restricted Codex session, try the authorized outside-sandbox route before changing DNS or credentials. `tea issues list` can expose the lookup failure when the issue-detail command panics.
- Run `port lint --nitpick` and `ruby -c` on the changed package files. Record build and install results separately from syntax and lint checks.

## Test ports
- `port lint --nitpick` in the port dir; unknown-dependency errors for not-yet-indexed sibling ports are expected.
- To build ports that depend on each other: push the branch, then in the MacPorts source clone (`/opt/local/var/macports/sources/macports-custom`, brad-owned) `git switch -c <x>-test origin/<branch> && portindex`, `sudo -n port -N destroot <port>`, then restore: `git restore` any copied files, `git switch master && git branch -D <x>-test && git pull --ff-only && portindex`, remove the `work` symlinks MacPorts leaves in port dirs.
- `port destroot` INSTALLS the run dependencies — tell the user what got installed. A copy of the port directory in `/Users/Shared/<x>/vmctl` is enough to destroot vmctl (`port` drops to the `macports` user, who can't read your home). Then create, start and stop a VM with the binary in the destroot.
- SwiftPM inside MacPorts: `CFFIXED_USER_HOME`/`HOME` into the work dir, `-packageCachePath`, `-IDEPackageSupportDisableManifestSandbox=YES` (xcodebuild) / `--disable-sandbox` (swift build).
- Xcode 27 (the test Mac): swiftc's macro plugin sandbox (SwiftUI @State) also can't nest in MacPorts' → `OTHER_SWIFT_FLAGS=-disable-sandbox`; SwiftPM multi-arch output moved to .build/out (use --show-bin-path); Xcode 27 resolves vmctl-cli as a local package with the app, so their package versions must agree. Test port builds on BOTH Macs (Xcode 26.3 on the Intel Mac, 27 on the test Mac).
- vmnet-helper must be signed with upstream's `building/entitlements.plist` or it fails as a user on macOS 26+ (`VMNET_FAILURE`).
- When vmctl changes, bump `git.branch` (commit) and `version` in its port, and the formula's `revision:`/`version` in homebrew-custom (both package managers, every time). A second bump on the same date keeps the version and raises `revision` (port) / adds `revision N` (formula).
