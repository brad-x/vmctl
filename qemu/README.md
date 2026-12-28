# The QEMU in vmctl.app

vmctl.app brings its own QEMU, so that nothing else has to be installed. `../package.sh <version>` makes a release: the installer, a zip, and the source of everything in them.

## The scripts

Each one runs those that it needs, and doesn't repeat what is done. Everything they make is in `.work/`, which git ignores. One Mac builds for both processors.

- `sources.list` names every library, with its version, checksum and address. `fetch.sh` downloads them.
- `libraries.sh arm64|x86_64` builds the libraries, and the programs beside QEMU: `swtpm` and `vmnet-helper`. Our patches for them are in `patches/`.
- `source.sh` fetches QEMU and the HybridHypervisor engine. The patches are those of the qemu-hvdbt port, from one commit of macports-custom, and then ours in `display/`.
- `build.sh arm64|x86_64` builds QEMU. The engine is in the one for Apple silicon.
- `bundle.sh universal` puts together what goes into the app, and checks that it needs nothing from elsewhere and no newer macOS.
- `licenses.sh` and `sources.sh` collect the licences and make the source archive.

`display/` is `-display vmctl`: QEMU shares the VM's screen with vmctl, which shows it in a window of its own. How the two talk is in `vmctl-display.h`. `test/build-and-run` tests it without a window.

## What it takes

- Xcode 26 or newer, with the Metal toolchain (`xcodebuild -downloadComponent MetalToolchain`).
- Tools from MacPorts. No library of MacPorts gets into the app:

      sudo port install autoconf automake bison cmake gmake gn libtool meson ninja \
          pkgconfig python314 py314-yaml py314-virt-firmware

## A new version of something

Change its line in `sources.list`. `libraries.sh` then builds that one again. If others depend on it, name them too: `./libraries.sh arm64 glib libslirp`. For QEMU and the engine, change `PORTS_COMMIT` in `source.sh` and remove `.work/qemu`, `.work/engine.tar.gz`, `.work/arm64/engine` and `.work/*/build/qemu`.

## The licences

QEMU is under the GPL, version 2, and several libraries are under the LGPL. Whoever gets the app must be able to get the complete source from the same place, so **publish the source archive wherever the installer or the zip is**. The libraries stay separate files in the app, as the LGPL asks.

## To do

- Vulkan guests on Intel Macs end QEMU 11.2 with `HV_ERROR` in `accel/hvf/hvf-all.c`, with `-display cocoa` too.
- Clipboard sharing, several screens, and a Retina setting for the window.
