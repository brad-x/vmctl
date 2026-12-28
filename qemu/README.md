# The QEMU in vmctl.app

vmctl.app is to bring its own QEMU, so that nothing else has to be installed.

- `source.sh` fetches QEMU and applies the qemu-hvdbt port's patches, from one commit of macports-custom, and then ours in `display/`.
- `build.sh` builds it for this Mac, with MacPorts' libraries. Everything ends up in `.work/`, which git ignores.
- `display/` is `-display vmctl`: QEMU shares the VM's screen with vmctl, which shows it in a window of its own. How the two talk is in `vmctl-display.h`. `test/build-and-run` tests it without a window.

A VM uses it with `DISPLAY_TYPE: vmctl` (in the app: Console, "Window") and `QEMU_CUSTOM_BINARY` naming the QEMU built here.

## To do

- Bundle QEMU, its libraries and firmware in the app, for Apple silicon and Intel, and make the installer package.
- Vulkan guests on Intel Macs end QEMU 11.2 with `HV_ERROR` in `accel/hvf/hvf-all.c`, with `-display cocoa` too.
- Clipboard sharing, several screens, and a Retina setting for the window.
