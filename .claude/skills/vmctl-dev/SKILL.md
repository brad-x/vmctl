---
name: vmctl-dev
description: Change, build, test and release vmctl (the SwiftUI app and the command line for Virtualization.framework and QEMU VMs, on macOS and Linux), with the QEMU it brings along, its MacPorts port and its Homebrew cask, without touching the user's real VMs. Use for any vmctl change, a new release, a package bump, or testing the app on the test Mac.
---

# vmctl development

> **Machines and paths.** This names roles, not machines: **the test Mac** (Apple silicon, macOS 27, Xcode 27, reached with `ssh $TEST_MAC`) and **the Intel Mac** (macOS 26, Xcode 26.3, where Claude's shell runs). `$SRC` is where the repositories are checked out, `$BENCH` the engine test bench on the test Mac, `$GLTEST` the GL test directory (test disk images, `run*.sh`, `tools/winid`, a CGWindowList helper that prints window ids) and `$W11D_TOOLS` the Windows debugging tools. Keep your own host names, paths and addresses in your Claude memory or a `CLAUDE.local.md`, not in this repository.

| What | Where |
|---|---|
| vmctl: the app, the command, and the scripts for the QEMU inside the app (`qemu/`) | `$SRC/vmctl`, github.com/brad-x/vmctl |
| Changes to QEMU, and the x86 engine | github.com/brad-x/qemu and brad-x/HybridHypervisor (`qemu-hvdbt` skill) |
| Port `emulators/vmctl`, and those it uses: `emulators/qemu-hvdbt`, `net/vmnet-helper`, `python/py-virt-firmware` | `$SRC/macports-custom` |
| Cask `vmctl-app` | homebrew-custom on GitHub, `Casks/vmctl-app.rb` |
| Product page | brad/brad-x.com, `static/vmctl/` (`vmctl-product-page` skill) |

Every change: branch + `gh pr create --repo brad-x/<repo>`; macports-custom and brad-x.com are on Gitea (`tea pr create --repo brad/<repo>`), which only the internal network reaches. The user merges. qemuctl and qemu-netctl were retired on 2026-12-27: vmctl does what they did.

## Layout
- `vmctl/Sources/VMCtlKit` is the shared code; the CLI's `vmctl-cli/Sources/VMCtlKit` is a symlink to it. The app compiles it into itself (no separate module), so type names must not clash with the app's.
  - `QEMU/`: settings (QEMUConfig, QEMUSettings, QEMUConfigFile), the command (QEMUCommandBuilder and its extensions), the running VM (QEMUVM, QMPClient, QEMURunner). `Mac/`: Virtualization.framework, left out on Linux by Package.swift. `Linux/`: shared networks; builds everywhere, so its tests run on a Mac.
- `vmctl-cli/Sources/vmctl-cli`: the commands. **Declare each command once**, with `#if os(macOS)` only around the Virtualization part; never one copy per platform.
- A QEMU VM has a `vmctl start NAME --foreground` process that stays with it, starts vmnet-helper, swtpm and virtiofsd, and cleans up. The app starts it through `Contents/MacOS/vmctl-cli` in its bundle.
- The app target's default actor isolation is `nonisolated`, as in the package. Slow work goes through `inBackground` / `QEMUManager.withVM`.
- The self-contained app has its own programs in `Contents/Resources/qemu` (`BundledPrograms.swift`). They come before MacPorts' and Homebrew's; `VMCTL_PROGRAMS=<folder>` overrides them and an empty value turns them off; a VM's `QEMU_CUSTOM_BINARY` wins over all. The MacPorts port builds without it and uses other ports; Homebrew has only the cask, which installs the released app.
- vmctl's own window for QEMU VMs: `QEMUDisplay*.swift` and QEMU's `-display vmctl` (in brad/qemu). `retina=off` in `DISPLAY_TYPE` is vmctl's own option and never reaches QEMU.
  - `VMWindowToolbar` holds the title-bar buttons of both kinds of VM. A window shows those whose action its `VMWindowControls` has.
  - Only the app opens these windows: `vmctl start NAME --gui` starts the VM without one. A test that must show a window has to go through the app.
  - `GuestResizing` decides whether the window follows the guest or the other way round. It must never snap back while a Linux guest is still adapting (user's condition).
- **Clipboard** (text only): on by default, but only while the VM's window is in front (user's condition: a guest mustn't see what is copied for other apps). `SharedClipboard` has these rules for both kinds of VM, and the guest gets the Mac's text only when it asks. The guest needs SPICE's agent. QEMU VMs: messages of `-display vmctl` and a `qemu-vdagent` chardev. Virtualization VMs: `SpiceAgent` speaks the agent's protocol itself, because Apple's `VZSpiceAgentPortAttachment` ignores a change of `sharesClipboard` in a running VM.
- **Ports of Virtualization VMs** (`ConsolePort`, `GuestAgentPort`): what Virtualization reads from us at once must be small, or the rest is lost, so the way to the guest is a datagram socket with pieces of 1 KB. The way back is a pipe: with a full socket the channel dies.
- **IP addresses** (`IPLookup.swift`): DHCP leases, then the system's ARP table, then the QEMU guest agent, which works in both kinds of VM. macOS 27 gives the table only to programs with a bundle identifier; the command has its own from `vmctl-cli/Info.plist`. An address outside of a shared network's subnet is an old one.
- **Docker hosts** run Fedora CoreOS (Fedora's `applehv` image, kept in `~/.vmctl/.coreos`). `system.img` is disposable: it's made again when `DockerSetup`, the Ignition setup that the guest fetches over vsock, comes out differently. `data.img` has everything of the user's. CoreOS updates itself for the next start (rpm-ostree `stage`; Zincati is masked, as it restarts). Downloads are announced and show their progress (user's wish).
  - A LaunchAgent starts the host for the first connection. macOS 27 also runs it as soon as it's loaded, so `docker serve` leaves when nobody connects.
- A QEMU without `-display vmctl` in `-display help` is **external**, wherever it's installed: it opens its own window or is shown over VNC, and is marked EXTERNAL.
- Secure Boot on Intel Macs uses `edk2-x86_64-secure-nosmm-code.fd`, our own firmware build (`qemu/firmware/build.sh`, needs Docker): Hypervisor.framework has no System Management Mode, and qemu.org's secure firmware stops without it. On a QEMU bump, check whether the edk2 version changed.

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
- Real boots: overlay the test disks, never the originals: `qemu-img create -f qcow2 -b $GLTEST/disk-amd64.qcow2 -F qcow2 /tmp/x/VM/root` (x86, BIOS boot, cloud-init user `tester`, provisioned for MAC "52:54:00:12:34:56"). `vmctl list` shows a guest's IP address, `vmctl screenshot NAME --output FILE` its screen. `boot-test.sh` does all of this for one VM.
- Write multi-step tests as a bash or Python script (zsh doesn't word-split `$VAR`).
- 68k VMs need a `Quadra800.ROM` in their folder. Work with copies of the user's.
- Run `boot-test.sh` with `/bin/bash` or directly, not with MacPorts' `bash`: on macOS 27, `arp` finds nothing for a program without a bundle identifier, and the guest seems not to answer.
- In a script sent to `ssh HOST bash -s`, give inner `ssh` commands `-n`, or they swallow the rest of the script.
- The first boot of a fresh Windows clone can ignore the power button; vmctl turns it off after two minutes. Test shutting down on the second.
- Is an agent running in a guest? QMP `query-chardev`: `frontend-open` of `vdagent` (clipboard) and `qga0` (guest agent).
- Docker hosts: with `VMCTL_HOME` elsewhere the LaunchAgent gets a hash in its name; `launchctl bootout` it and delete its plist and log afterwards, and check that `docker context ls` still names the user's socket. Without a docker command, talk to `docker.sock` over HTTP. A new host downloads 1 GB.
- A QEMU that hangs: see the `qemu-hvdbt` skill.
- Clean up `/tmp/x` and processes afterwards (`pgrep -fl /tmp/x`).

## Test the app
- The sidebar is one folder tree for both kinds of VM, each row badged VZ / QEMU-HVF / QEMU-HVDBT / QEMU-TCG. It is at least 250 pt wide; check long names after row changes. The app refreshes every 10 s.
- Test visually on the test Mac (Ghostty on the Intel Mac has no Screen Recording): codesign the .app, `rsync` it to /tmp/x, and launch it in the GUI session with a bare environment, as Finder would: `sudo -n launchctl asuser $(id -u) sudo -n -u $(id -un) /usr/bin/env -i HOME=$HOME USER=$USER PATH=/usr/bin:/bin:/usr/sbin:/sbin VMCTL_HOME=/tmp/x/vms /tmp/x/vmctl.app/Contents/MacOS/vmctl &`.
- Screenshot: `$GLTEST/tools/winid vmctl` → id of the `[vmctl]` window → `screencapture -x -o -l <id> f.png; sips -Z 1100 f.png`, scp back, Read it. `-l` also captures a window that isn't on screen.
- No clicking over ssh. To run the app's own actions, build it with a temporary file that is never committed: a function called from ContentView's `.onAppear` when an environment variable is set, which calls QEMUManager, VMLibrary and VMManager and writes a log. Remove it before committing, and say in the PR that no buttons were clicked. Better, keep it in a second worktree of the branch, where it can't be committed by mistake.
- Clipboard and focus can be tested this way too: a Debian guest with Xorg, openbox, `spice-vdagent` and `xclip` answers over ssh. Try large texts (60 KB, 900 KB), a restart of the agent, and the window in the background.
- A SwiftUI sheet can be pictured without clicking: put it into an `NSHostingView` in an off-screen window and use `cacheDisplay`.
- On the Intel Mac a Virtualization VM with an empty disk stops at once ("Internal Virtualization error").

## Three kinds of build

| Build | Made with | QEMU |
|---|---|---|
| Released app: pkg, zip | `./package.sh <version>` on the Intel Mac, for both processors | its own, in `Contents/Resources/qemu` |
| MacPorts port | `port`, on the user's Mac | the ports `qemu-hvdbt`, `swtpm`, `vmnet-helper` |
| Development | `build.sh`, `swift build` or `xcodebuild` | whatever is installed, or `VMCTL_PROGRAMS` |

On a Mac, all need macOS 26 or later. The cask installs the released pkg. There is no Homebrew formula any more: `tap_migrations.json` in homebrew-custom leads from its name to the cask.

`qemu/README.md` has the tools it takes and how the QEMU part is built. Everything in it comes from `qemu/sources.list`, by version and checksum: a new QEMU patch file, engine or library reaches the app's users only with a line changed there **and** a new vmctl release.

## Release

The user decides when, and which version. Publishing, and each merge, needs their word.

1. **Prepare.** If QEMU or the engine changed, release those first (`qemu-hvdbt` skill), then change `qemu/sources.list` through a PR. Once all PRs are merged, check out `origin/main` in a clean tree. If QEMU's source in `qemu/.work/qemu` was patched by hand for a trial, delete it and both `build/qemu` folders, so that the release is built from the released patch.
2. **Trial.** `./package.sh <version>-trial1` (`TRIAL=1` allows uncommitted changes) and let the user install the pkg. On both kinds of Mac: a QEMU VM and a Virtualization VM start, vmctl's window shows the guest, 3D works, and on Apple silicon an x86 VM runs with the engine.
3. **Build.** `./package.sh <version>`. `Release/<version>` gets the pkg, the zip (app only), the source archive and `SHA256SUMS`. The version in the app comes from the argument, nothing in the repository needs a bump.
4. **Tag** that commit `v<version>` (annotated) and push the tag.
5. **Upload as a draft**, with **all four files**: `gh release create v<version> --repo brad-x/vmctl --verify-tag --title "vmctl <version>" --notes-file <notes> --draft Release/<version>/*`. The source archive is a licence obligation: never publish the app without it.
6. **Publish**: `gh release edit v<version> --repo brad-x/vmctl --draft=false --latest`. Download the files again and check them with `SHA256SUMS`.
7. **Cask**: `version`, and `sha256` of the **pkg**, in a PR. In a disposable macOS VM (check first that its tap points at GitHub, `git remote -v`; after changing that, `brew trust` again): `brew style`, `brew audit --cask`, `brew livecheck`, install from the real URL, install over the previous version, uninstall.
8. **Port**: `version`, `git.branch` (`git rev-parse v<version>^{commit}`), no `revision`, in a PR. Test as under "Test ports". A change to the port alone raises `revision`.
9. **Product page**: `vmctl-product-page` skill, after the packages are merged, as it describes them. Merging doesn't publish it.
10. Afterwards: remove the trials from `Release/` with the user's OK, and note the release in memory.

**Release notes** (the last release is the model): what's new for a user, how to install with Homebrew, the pkg and the zip, known limits, and where the source is. Say what the reader has to do. Don't write that macOS "doesn't block the app": the user finds that sketchy. The notes can be changed later with `gh release edit --notes-file`, which leaves the files alone.

**Gatekeeper:** the release is signed ad hoc and isn't notarised.
- The cask uses `pkg`, not `app`: Homebrew runs Apple's `installer`, which isn't blocked and leaves no quarantine mark. As an `app` cask, macOS blocked the app and killed the `vmctl` command without a message.
- A pkg from a browser must be allowed once (System Settings > Privacy & Security > Open Anyway). The zip needs `xattr -dr com.apple.quarantine` on the app.
- A locally built pkg shows none of this. To test, copy it to the VM and set `com.apple.quarantine` yourself.

## Package pull requests

- Fetch the current default branches, and pin only a merged and tagged commit. Use separate PRs for MacPorts and Homebrew.
- Use the signed-in `tea` profile for Gitea and `gh pr create --repo <owner>/homebrew-custom --body-file <file>` for GitHub. For an HTTPS checkout that does not already use GitHub CLI credentials, use `git -c credential.helper= -c 'credential.helper=!gh auth git-credential' push -u origin <branch>` to limit the helper to that push.
- If Gitea DNS fails in a restricted Codex session, try the authorized outside-sandbox route before changing DNS or credentials. `tea issues list` can expose the lookup failure when the issue-detail command panics.
- Run `port lint --nitpick` and `ruby -c` on the changed package files. Record build and install results separately from syntax and lint checks.

## Test ports
- `port lint --nitpick` in the port dir; unknown-dependency errors for not-yet-indexed sibling ports are expected.
- To build ports that depend on each other: push the branch, then in the MacPorts source clone (`/opt/local/var/macports/sources/macports-custom`, brad-owned) `git switch -c <x>-test origin/<branch> && portindex`, `sudo -n port -N destroot <port>`, then restore: `git restore` any copied files, `git switch master && git branch -D <x>-test && git pull --ff-only && portindex`, remove the `work` symlinks MacPorts leaves in port dirs.
- `port destroot` INSTALLS the run dependencies — tell the user what got installed. A copy of the port directory in `/Users/Shared/<x>/vmctl` is enough to destroot vmctl (`port` drops to the `macports` user, who can't read your home). Then run `boot-test.sh` (this directory) with the `vmctl` in the destroot: it creates, boots and stops a throwaway VM. Check the app's version and signature there too.
- The port takes any QEMU port that has `qemu-img`, and installs `qemu-hvdbt` when there is none. Only that one can show VMs in vmctl's own window; `qemu-utm10` conflicts with it. Clean up with `port clean --all` and remove the `/Users/Shared` copy.
- SwiftPM inside MacPorts: `CFFIXED_USER_HOME`/`HOME` into the work dir, `-packageCachePath`, `-IDEPackageSupportDisableManifestSandbox=YES` (xcodebuild) / `--disable-sandbox` (swift build).
- Xcode 27 (the test Mac): swiftc's macro plugin sandbox (SwiftUI @State) also can't nest in MacPorts' → `OTHER_SWIFT_FLAGS=-disable-sandbox`; SwiftPM multi-arch output moved to .build/out (use --show-bin-path); Xcode 27 resolves vmctl-cli as a local package with the app, so their package versions must agree. Test port builds on BOTH Macs (Xcode 26.3 on the Intel Mac, 27 on the test Mac).
- vmnet-helper must be signed with upstream's `building/entitlements.plist` or it fails as a user on macOS 26+ (`VMNET_FAILURE`).
