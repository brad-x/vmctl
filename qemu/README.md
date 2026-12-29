# The QEMU in vmctl.app

vmctl.app brings its own QEMU, so that nothing else has to be installed. `../package.sh <version>` makes a release: the installer, a zip, and the source of everything in them.

## The scripts

Each one runs those that it needs, and doesn't repeat what is done. Everything they make is in `.work/`, which git ignores. One Mac builds for both processors.

- `sources.list` names every library, with its version, checksum and address. `fetch.sh` downloads them.
- `libraries.sh arm64|x86_64` builds the libraries, and the programs beside QEMU: `swtpm` and `vmnet-helper`. Our patches for them are in `patches/`.
- `source.sh` unpacks QEMU with our changes, and the HybridHypervisor engine.
- `build.sh arm64|x86_64` builds QEMU. The engine is in the one for Apple silicon.
- `bundle.sh universal` puts together what goes into the app, and checks that it needs nothing from elsewhere and no newer macOS.
- `licenses.sh` and `sources.sh` collect the licences and make the source archive.

Our changes to QEMU are in a repository of their own, [brad/qemu](https://git.brad-x.com/brad/qemu), which the qemu-hvdbt port and formula use too. One of them is `-display vmctl`: QEMU shares the VM's screen with vmctl, which shows it in a window of its own. How the two talk is in `include/ui/vmctl-display.h` there. `test/build-and-run` tests it without a window.

## What it takes

- Xcode 26 or newer, with the Metal toolchain (`xcodebuild -downloadComponent MetalToolchain`).
- Tools from MacPorts. No library of MacPorts gets into the app:

      sudo port install autoconf automake bison cmake gmake gn libtool meson ninja \
          pkgconfig python314 py314-yaml py314-virt-firmware

## A new version of something

Change its line in `sources.list`. `libraries.sh` then builds that one again. If others depend on it, name them too: `./libraries.sh arm64 glib libslirp`. For QEMU, its patch or the engine, also remove `.work/qemu`, `.work/arm64/engine` and `.work/*/build/qemu`.

A new version of QEMU often has new UEFI firmware. `firmware/build.sh` then builds our own variant of it, for Secure Boot on Intel Macs, from the source in QEMU's archive.

To try a change to QEMU before it's released: `QEMU_SOURCE=~/qemu ./build.sh arm64`, with a checkout of brad/qemu, and `HVDBT_ENGINE` for one of the engine.

## The licences

QEMU is under the GPL, version 2, and several libraries are under the LGPL. Whoever gets the app must be able to get the complete source from the same place, so **publish the source archive wherever the installer or the zip is**. The libraries stay separate files in the app, as the LGPL asks.

## To do

- Clipboard sharing and several screens.
