import Foundation

/// What vmctl adds to Fedora CoreOS to make a Docker host of it. The guest gets
/// it as an Ignition configuration at its first start.
/// See https://coreos.github.io/ignition/configuration-v3_4/
struct DockerSetup {
    var hostName: String
    /// The Mac's home folder, if containers may use it. It has the same path in
    /// the guest, so that `docker run -v` works with paths of the Mac.
    var homeFolder: String?
    var hasRosetta: Bool

    static let dataDiskID = "docker-data"
    /// Where Docker has images on the data disk if it runs containerd itself, as
    /// it did in the Docker hosts of vmctl 0.4 and older
    private static let imageFolder = "/var/lib/docker/containerd/daemon"
    private static let dataDisk = "/dev/disk/by-id/virtio-" + dataDiskID

    func ignition() throws -> Data {
        var files = [
            file("/etc/hostname", hostName + "\n"),
            // Updates are downloaded in the background and used from the next
            // start on. CoreOS's own way, Zincati, would restart the VM.
            file("/etc/rpm-ostreed.conf", "[Daemon]\nAutomaticUpdatePolicy=stage\n"),
            file("/etc/vmctl/folders.sh", foldersScript),
        ]
        if hasRosetta { files.append(file("/etc/vmctl/rosetta.binfmt", VMCtl.rosettaBinfmt)) }
        let configuration: [String: Any] = [
            "ignition": ["version": "3.4.0"],
            // The root folder can't be changed otherwise, not even for a mount
            // point such as /Users. The console goes to the VM's log.
            "kernelArguments": ["shouldExist": ["ostree.prepare-root.composefs=0", "console=hvc0"]],
            "storage": [
                "files": files,
                // Only formatted if it's empty
                "filesystems": [["device": Self.dataDisk, "path": "/var/lib/docker",
                                 "format": "ext4", "wipeFilesystem": false]],
                "directories": [["path": Self.imageFolder, "mode": 0o700]],
            ],
            "systemd": ["units": units],
        ]
        return try JSONSerialization.data(withJSONObject: configuration, options: [.sortedKeys])
    }

    private func file(_ path: String, _ text: String) -> [String: Any] {
        ["path": path, "overwrite": true, "mode": 0o644,
         "contents": ["source": "data:;base64," + Data(text.utf8).base64EncodedString()]]
    }

    private var units: [[String: Any]] {
        [
            ["name": "zincati.service", "mask": true],
            ["name": "rpm-ostreed-automatic.timer", "enabled": true, "dropins": [[
                // The VM may only run for minutes at a time
                "name": "vmctl.conf", "contents": "[Timer]\nOnBootSec=\nOnBootSec=2min\n",
            ]]],
            ["name": "var-lib-docker.mount", "enabled": true, "contents": """
                [Unit]
                Description=The disk for images, containers and volumes
                Wants=systemd-growfs@var-lib-docker.service
                [Mount]
                What=\(Self.dataDisk)
                Where=/var/lib/docker
                Type=ext4
                [Install]
                WantedBy=multi-user.target

                """],
            // containerd is a service of its own in Fedora. It keeps the images,
            // which belong on the data disk too.
            ["name": "var-lib-containerd.mount", "enabled": true, "contents": """
                [Unit]
                Description=The images on the data disk
                Requires=var-lib-docker.mount
                After=var-lib-docker.mount
                [Mount]
                What=\(Self.imageFolder)
                Where=/var/lib/containerd
                Type=none
                Options=bind
                [Install]
                WantedBy=multi-user.target

                """],
            ["name": "containerd.service", "dropins": [["name": "vmctl.conf", "contents": """
                [Unit]
                Requires=var-lib-containerd.mount
                After=var-lib-containerd.mount

                """]]],
            ["name": "vmctl-folders.service", "enabled": true, "contents": """
                [Unit]
                Description=Folders shared by the Mac
                Before=docker.service
                [Service]
                Type=oneshot
                RemainAfterExit=yes
                ExecStart=/bin/bash /etc/vmctl/folders.sh
                [Install]
                WantedBy=multi-user.target

                """],
            ["name": "docker.service", "enabled": true, "dropins": [["name": "vmctl.conf", "contents": """
                [Unit]
                Requires=var-lib-docker.mount
                After=var-lib-docker.mount vmctl-folders.service
                [Service]
                # Fedora's, without --selinux-enabled: containers couldn't use the
                # Mac's folders. The VM is what keeps them apart from the Mac.
                ExecStart=
                ExecStart=/usr/bin/dockerd -H fd:// --containerd=/run/containerd/containerd.sock --userland-proxy-path /usr/bin/docker-proxy \
                --init-path /usr/bin/tini-static

                """]]],
            ["name": "vmctl-docker.service", "enabled": true, "contents": """
                [Unit]
                Description=Docker for the Mac
                Requires=docker.socket
                After=docker.socket
                [Service]
                ExecStart=/usr/bin/socat -t 86400 VSOCK-LISTEN:\(VMCtl.dockerVsockPort),fork UNIX-CONNECT:/run/docker.sock
                Restart=always
                [Install]
                WantedBy=multi-user.target

                """],
        ]
    }

    private var foldersScript: String {
        var script = "set -e\n"
        if let homeFolder {
            script += """
                home=\(VMCtl.shellValue(homeFolder))
                if [ ! -d "$home" ]; then
                    chattr -i /
                    mkdir -p "$home"
                    chattr +i /
                fi
                mountpoint -q "$home" || mount -t virtiofs \(VMCtl.dockerHomeTag) "$home"

                """
        }
        if hasRosetta {
            script += """
                mkdir -p /var/mnt/rosetta
                mountpoint -q /var/mnt/rosetta || mount -t virtiofs -o ro \(VMCtl.rosettaTag) /var/mnt/rosetta
                [ -e /proc/sys/fs/binfmt_misc/rosetta ] || cat /etc/vmctl/rosetta.binfmt > /proc/sys/fs/binfmt_misc/register

                """
        }
        return script
    }
}
