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

- The self-contained app has its own programs in `Contents/Resources/qemu` (`BundledPrograms.swift`). They come before MacPorts' and Homebrew's; `VMCTL_PROGRAMS=<folder>` overrides them and an empty value turns them off; a VM's `QEMU_CUSTOM_BINARY` wins over all. The MacPorts port builds without it and uses other ports; Homebrew has only the cask, which installs the released app.
- vmctl's own window for QEMU VMs: `QEMUDisplay*.swift` and QEMU's `-display vmctl` (in brad/qemu). `retina=off` in `DISPLAY_TYPE` is vmctl's own option and never reaches QEMU.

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

## Release the self-contained app

Minimum macOS 26. Made on the Intel Mac for both processors; `qemu/README.md` explains the QEMU part.
1. Once the PRs are merged, check out `origin/main` in a clean tree and run `./package.sh <version>`. `Release/<version>` gets the pkg, the zip (app only), the source archive and `SHA256SUMS`. `TRIAL=1` allows uncommitted changes for a trial.
2. Tag that commit `v<version>` (annotated) and push the tag.
3. Create a **draft** release and attach **all four files**: `tea release create v<version> --repo brad/vmctl --title "vmctl <version>" --note-file <notes> --draft -a <file> …`; add a missing one with `tea release assets create`. The source archive is a licence obligation: never publish the app without it. It's over 400 MB, and Gitea needs the memory and `/tmp` space for it.
4. Publish: `tea api -X PATCH --data '{"draft": false}' /repos/brad/vmctl/releases/<id>`. Download the files again and check them with `SHA256SUMS`.
5. Bump `version` and `sha256` (of the **pkg**) in `homebrew-custom/Casks/vmctl-app.rb`. In a disposable macOS VM: `brew style`, `brew audit --cask`, install, install over an existing copy, uninstall.

Gatekeeper: the release is signed ad hoc and isn't notarised.
- The cask uses `pkg`, not `app`: Homebrew runs Apple's `installer`, which isn't blocked and leaves no quarantine mark. As an `app` cask, macOS blocked the app and killed the `vmctl` command without a message.
- A pkg from a browser must be allowed once (System Settings > Privacy & Security > Open Anyway). The zip needs `xattr -dr com.apple.quarantine` on the app.
- A locally built pkg shows none of this. To test, copy it to the VM and set `com.apple.quarantine` yourself.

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
- With every vmctl release, bump both package managers: `git.branch` (the tag's commit) and `version` in the port, and `version` and `sha256` in the cask `vmctl-app` (see "Release the self-contained app"). There is no vmctl formula any more: `tap_migrations.json` in homebrew-custom leads from its name to the cask. A change to the port alone raises `revision`.
