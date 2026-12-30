import Foundation

/// The home disk (docs/adr/0077): a second sparse raw file in the VM's
/// folder, data.img, for a VM whose vm.env has HOME_GB (the setup's Home
/// disk row, `omacvm build --home-gb`). Omarchy has /home on it, on xfs: the
/// system disk's btrfs copies on write and compresses, which costs most
/// where a home's files change in place (databases, VM images).
/// Every other VM keeps /home on disk.img and starts as before.
public enum HomeDisk {
    public static let file = "data.img"
    /// The VM finds the disk by it, wherever it is (src/vm/base-install.sh).
    public static let serial = "omacvm-home"

    /// Its queues at most. Linux asks for one per vCPU, and each takes one of
    /// the machine's few interrupt vectors: from 16 vCPUs on the graphics card
    /// then had to share an old-style line. 2 are as fast (docs/adr/0077).
    public static let queues = 2

    /// QEMU's arguments for a start: an NVMe disk with the system disk's
    /// options (docs/adr/0039), never a boot device. `path` is data.img with
    /// QEMU's commas doubled; nil (no home disk): nothing.
    public static func arguments(path: String?) -> [String] {
        guard let path else { return [] }
        return ["-drive", "if=none,id=home,file=\(path),format=raw,cache=writeback,discard=unmap",
                "-device", "nvme,serial=\(serial),drive=home,max_ioqpairs=\(queues)"]
    }

    /// Why Disk › Change… only makes it larger (DiskSize.bounds' unknownWhy).
    public static let onlyLarger = "xfs, the home disk's file system, cannot shrink."

    /// The sizes the setup offers besides Off, in GB (as its Disk row's),
    /// with the size of a stopped `omacvm build` that is none of them.
    public static func choices(current: Int?) -> [Int] {
        let usual = [64, 128, 256, 512]
        guard let current, !usual.contains(current) else { return usual }
        return (usual + [current]).sorted()
    }

    /// vm.env's HOME_GB: the home disk's size; nil without one, also for 0.
    /// The VM's scripts take the same (vm-common.sh: 1 to 5 digits).
    public static func gb(env value: String?) -> Int? {
        digits(value).flatMap { $0 == 0 ? nil : $0 }
    }

    private static func digits(_ value: String?) -> Int? {
        guard let value, (1...5).contains(value.utf8.count), value.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
        return Int(value)
    }

    /// A HOME_GB that is no size (vm.env edited by hand): why the VM does
    /// not start. Without the home disk it would only stop at boot.
    public static func problem(env value: String?) -> String? {
        guard let value, !value.isEmpty, digits(value) == nil else { return nil }
        return "HOME_GB in vm.env is not a size in GB. Write it as HOME_GB=200, with nothing after it, then start again."
    }

    /// data.img shorter than HOME_GB says (`bytes`: its length): a copy that
    /// stopped half way. Why the VM does not start; it would only stop at
    /// boot. The app and its scripts make the file long before anything
    /// reads HOME_GB, so a whole one is never refused (vm-common.sh's
    /// home_disk_whole says the same).
    public static func cutShort(bytes: Int64, gb: Int, folder: String) -> String? {
        guard bytes < Int64(gb) * DiskSize.gib else { return nil }
        return "The home disk is cut short: \(file) in \(folder) is shorter than HOME_GB=\(gb) in vm.env says. "
            + "Put the whole file back, then start again."
    }

    /// vm.env's line for a new VM: none without a home disk, so such a VM's
    /// vm.env is as it always was.
    public static func envLine(gb: Int?) -> String {
        gb.map { "HOME_GB=\($0)\n" } ?? ""
    }

    /// The setup's line under Home disk. A VM downloaded ready made has its
    /// home on its system disk: the row is for a VM built here.
    public static func setupNote(download: Bool) -> String {
        download ? "Only for a VM built here: choose Build Here above."
                 : "A second disk for your home folder, faster for databases and VM images."
    }

    /// The setup row's (i).
    public static let setupHelp = """
        Experimental. Your home folder gets a second disk with the xfs file system. Files that change in place are faster: \
        databases, container and VM images. Compiling takes the same. The system stays on btrfs for update snapshots. \
        The disk takes Mac space only as it fills and frees deleted space. Add it only to a new VM. \
        You can grow it later in settings, never shrink or remove it.
        """
}
