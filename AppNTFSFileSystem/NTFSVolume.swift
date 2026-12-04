import FSKit

/// A file or directory, identified by its MFT record number.
///
/// `parent` is the directory it was reached through. NTFS records a parent in
/// each FILE_NAME attribute, but a hard-linked file has several; the one the
/// caller walked through is the one `..` and `parentID` should report.
/// Changed only on the volume's queue, by rename.
final class NTFSItem: FSItem {
    let inode: UInt64
    var parent: UInt64
    /// Between openItem and the closeItem that leaves no modes open.
    var isOpen = false
    /// Removed while open: its last name was swapped for `orphanName` so the
    /// data outlives the removal until it's closed, as unlink(2) promises.
    var isOrphan = false

    init(inode: UInt64, parent: UInt64) {
        self.inode = inode
        self.parent = parent
        super.init()
    }
}

/// NTFS volume over libntfs-3g, read-write unless mounted read-only.
final class NTFSVolume: FSVolume, FSVolume.Operations, FSVolume.OpenCloseOperations,
                        FSVolume.ReadWriteOperations, FSVolume.XattrOperations, @unchecked Sendable {
    private let device: BlockDevice
    private var handle: NTFSHandle?
    /// One FSItem per live inode, so FSKit sees the same object for the same
    /// file until it reclaims it. Touched only on the handle's queue.
    private var items: [UInt64: NTFSItem] = [:]

    init(device: BlockDevice, serial: UUID) {
        self.device = device
        super.init(volumeID: FSVolume.Identifier(uuid: serial), volumeName: FSFileName(string: ""))
    }

    // MARK: - Serialisation

    /// Runs `body` on the volume's queue with the mounted handle, failing with
    /// ENODEV if the volume isn't active.
    private func perform(_ fail: @escaping (any Error) -> Void, _ body: @escaping (NTFSHandle) -> Void) {
        guard let handle else {
            fail(Self.error(ENODEV))
            return
        }
        handle.queue.async { body(handle) }
    }

    /// `perform` for operations that change the volume: EROFS up front on a
    /// read-only mount.
    private func performWrite(_ fail: @escaping (any Error) -> Void, _ body: @escaping (NTFSHandle) -> Void) {
        guard handle?.readOnly != true else {
            fail(Self.error(EROFS))
            return
        }
        perform(fail, body)
    }

    private static func error(_ code: Int32) -> any Error {
        fs_errorForPOSIXError(code)
    }

    private func item(inode: UInt64, parent: UInt64) -> NTFSItem {
        if let existing = items[inode] { return existing }
        let item = NTFSItem(inode: inode, parent: parent)
        items[inode] = item
        return item
    }

    /// Drops the cached item for `inode` once its name is gone: NTFS reuses
    /// freed MFT records, and a new file must not inherit the old FSItem.
    private func forget(_ inode: UInt64) {
        items[inode] = nil
    }

    // MARK: - Orphans

    /// Hidden name in the root for files removed while open. Any left by a
    /// crash are removed at the next read-write mount.
    private static let orphanPrefix = ".appntfs-deleted-"
    private static let root = UInt64(APPNTFS_ROOT_INODE)

    private static func orphanName(_ item: NTFSItem) -> String { orphanPrefix + String(item.inode) }

    /// When `item` is an open file about to lose its last name, moves that name
    /// to a hidden one instead, which nil says isn't the case.
    private func orphanIfOpen(_ item: NTFSItem, in directory: UInt64, named name: String, _ handle: NTFSHandle) -> Int32? {
        var source = appntfs_attributes()
        guard item.isOpen, !item.isOrphan, appntfs_getattr(handle.pointer, item.inode, &source) == 0,
              source.is_directory == 0, source.link_count <= 1 else { return nil }
        let result = appntfs_rename(handle.pointer, directory, name, Self.root, Self.orphanName(item))
        guard result == 0 else { return result }
        _ = appntfs_set_hidden(handle.pointer, item.inode, 1)
        item.isOrphan = true
        item.parent = Self.root
        return 0
    }

    /// Removes an orphan's hidden name, freeing its data.
    private func reap(_ item: NTFSItem, _ handle: NTFSHandle) {
        guard item.isOrphan, handle.readOnly == false else { return }
        item.isOrphan = false
        let result = appntfs_remove(handle.pointer, Self.root, Self.orphanName(item))
        if result != 0 { log.error("removing orphan inode \(item.inode) failed: \(result)") }
    }

    /// Orphans a crash left behind; their files were already removed.
    private static func removeOrphans(_ handle: NTFSHandle) {
        let list = EntryList()
        _ = appntfs_readdir(handle.pointer, root, Unmanaged.passUnretained(list).toOpaque()) { context, name, inode, isDirectory in
            let list = Unmanaged<EntryList>.fromOpaque(context!).takeUnretainedValue()
            list.entries.append((String(cString: name!), inode, isDirectory != 0))
            return 0
        }
        for entry in list.entries where entry.name.hasPrefix(orphanPrefix) && !entry.isDirectory {
            let result = appntfs_remove(handle.pointer, root, entry.name)
            log.info("removed leftover orphan \(entry.name, privacy: .public): \(result)")
        }
    }

    /// FSKit reserves 0–2; NTFS's root is record 5, and records 0–15 are
    /// metadata files that are never exposed, so nothing else collides.
    private static func identifier(_ inode: UInt64) -> FSItem.Identifier {
        inode == UInt64(APPNTFS_ROOT_INODE) ? .rootDirectory : FSItem.Identifier(rawValue: inode)!  // NS_ENUM: never nil; init(_:) is SDK 27-only
    }

    // MARK: - PathConf

    var maximumLinkCount: Int { 1024 }
    var maximumNameLength: Int { 255 }
    var restrictsOwnershipChanges: Bool { false }
    var truncatesLongNames: Bool { false }
    // libntfs-3g sizes are s64, as on most file systems (_PC_FILESIZEBITS).
    var maximumFileSizeInBits: Int { 64 }
    // Named streams can be larger; 4 GB is plenty for an extended attribute.
    var maximumXattrSizeInBits: Int { 32 }

    // MARK: - Common

    var supportedVolumeCapabilities: FSVolume.SupportedCapabilities {
        let capabilities = FSVolume.SupportedCapabilities()
        capabilities.supportsHardLinks = true
        capabilities.supportsPersistentObjectIDs = true
        capabilities.supports64BitObjectIDs = true
        capabilities.caseFormat = .insensitiveCasePreserving
        return capabilities
    }

    var volumeStatistics: FSStatFSResult {
        let result = FSStatFSResult(fileSystemTypeName: "appntfs")
        guard let handle else { return result }
        var clusterSize: UInt64 = 0, total: UInt64 = 0, free: UInt64 = 0
        handle.queue.sync { appntfs_space(handle.pointer, &clusterSize, &total, &free) }
        result.blockSize = Int(clusterSize)
        // The kernel sizes its read/write requests from this. Each request is
        // a full libntfs-3g call, so cluster-sized ones (4 KB) cap writes near
        // 460 MB/s in the bridge alone; 1 MB ones don't register
        // (dev-tools: ntfs-bridge-check bench).
        result.ioSize = 1 << 20
        result.totalBlocks = total
        result.freeBlocks = free
        result.availableBlocks = free
        result.usedBlocks = total - free
        result.totalBytes = total * clusterSize
        result.freeBytes = free * clusterSize
        result.availableBytes = free * clusterSize
        result.usedBytes = (total - free) * clusterSize
        return result
    }

    func mount(options: FSTaskOptions, replyHandler: @escaping ((any Error)?) -> Void) { replyHandler(nil) }
    func unmount(replyHandler: @escaping () -> Void) { replyHandler() }
    // libntfs-3g writes each MFT record back when the inode is closed, which
    // every bridge call does before returning; there is nothing held to flush.
    func synchronize(flags: FSSyncFlags, replyHandler: @escaping ((any Error)?) -> Void) { replyHandler(nil) }

    func reclaimItem(_ item: FSItem, replyHandler: @escaping ((any Error)?) -> Void) {
        guard let item = item as? NTFSItem else { return replyHandler(nil) }
        perform(replyHandler) { [self] handle in
            reap(item, handle)
            // A newer item may already hold this inode (see `forget`).
            if items[item.inode] === item {
                items[item.inode] = nil
            }
            replyHandler(nil)
        }
    }

    // MARK: - Lifecycle

    /// Read-only when the device is (a locked SD card, a read-only disk
    /// image) or when mounted with `-r` / `-o rdonly`.
    private func wantsReadOnly(_ options: FSTaskOptions) -> Bool {
        guard device.resource.isWritable else { return true }
        let words = options.taskOptions.flatMap { $0.split(separator: ",").map(String.init) }
        return words.contains { $0 == "-r" || $0 == "rdonly" || $0 == "ro" }
    }

    func activate(options: FSTaskOptions, replyHandler: @escaping (FSItem?, (any Error)?) -> Void) {
        do {
            // A volume Windows left hibernated or unclean fails here with
            // EPERM for a read-write mount; the app offers to repair it.
            let handle = try NTFSHandle(device: device, readOnly: wantsReadOnly(options))
            self.handle = handle
            handle.queue.sync {
                if !handle.readOnly { Self.removeOrphans(handle) }
                name = FSFileName(string: handle.label)
                replyHandler(item(inode: UInt64(APPNTFS_ROOT_INODE), parent: UInt64(APPNTFS_ROOT_INODE)), nil)
            }
            log.info("activated '\(handle.label, privacy: .public)' \(handle.readOnly ? "read-only" : "read-write", privacy: .public)")
        } catch {
            log.error("activate failed: \(error.localizedDescription, privacy: .public)")
            replyHandler(nil, error)
        }
    }

    func deactivate(options: FSDeactivateOptions = [], replyHandler: @escaping ((any Error)?) -> Void) {
        guard let handle else { return replyHandler(nil) }
        handle.queue.async { [self] in
            items.removeAll()
            self.handle = nil
            // Marks the volume clean; until this runs Windows sees it as
            // not shut down properly.
            let result = handle.unmount()
            replyHandler(result == 0 ? nil : Self.error(result))
        }
    }

    // MARK: - Reading

    func lookupItem(named name: FSFileName, inDirectory directory: FSItem,
                    replyHandler: @escaping (FSItem?, FSFileName?, (any Error)?) -> Void) {
        guard let directory = directory as? NTFSItem, let string = name.string else {
            return replyHandler(nil, nil, Self.error(ENOENT))
        }
        perform({ replyHandler(nil, nil, $0) }) { [self] handle in
            var inode: UInt64 = 0
            let result = appntfs_lookup(handle.pointer, directory.inode, string, &inode)
            guard result == 0 else { return replyHandler(nil, nil, Self.error(result)) }
            replyHandler(item(inode: inode, parent: directory.inode), name, nil)
        }
    }

    func getAttributes(_ desiredAttributes: FSItem.GetAttributesRequest, of item: FSItem,
                       replyHandler: @escaping (FSItem.Attributes?, (any Error)?) -> Void) {
        guard let item = item as? NTFSItem else { return replyHandler(nil, Self.error(EINVAL)) }
        perform({ replyHandler(nil, $0) }) { handle in
            let result = Self.attributes(of: item, handle)
            replyHandler(result.attributes, result.error)
        }
    }

    private static func attributes(of item: NTFSItem, _ handle: NTFSHandle) -> (attributes: FSItem.Attributes?, error: (any Error)?) {
        var source = appntfs_attributes()
        let result = appntfs_getattr(handle.pointer, item.inode, &source)
        guard result == 0 else {
            log.error("getattr of inode \(item.inode) failed: \(result)")
            return (nil, error(result))
        }
        let attributes = attributes(source, parent: item.parent)
        if item.isOrphan { attributes.linkCount = 0 }
        return (attributes, nil)
    }

    private static func attributes(_ source: appntfs_attributes, parent: UInt64) -> FSItem.Attributes {
        let attributes = FSItem.Attributes()
        let isDirectory = source.is_directory != 0
        attributes.type = isDirectory ? .directory : .file
        // NTFS ACLs aren't mapped: everything shows as owned and writable by
        // whoever looks, as with any USB drive formatted on Windows.
        attributes.mode = UInt32(isDirectory ? S_IFDIR | 0o755 : S_IFREG | 0o644)
        attributes.linkCount = isDirectory ? 2 : max(source.link_count, 1)
        attributes.uid = 99
        attributes.gid = 99
        attributes.fileID = identifier(source.inode)
        attributes.parentID = source.inode == UInt64(APPNTFS_ROOT_INODE) ? .parentOfRoot : identifier(parent)
        attributes.size = source.size
        attributes.allocSize = source.allocated_size
        attributes.flags = source.is_hidden != 0 ? UInt32(UF_HIDDEN) : 0
        attributes.birthTime = source.birth_time
        attributes.modifyTime = source.modify_time
        attributes.changeTime = source.change_time
        attributes.accessTime = source.access_time
        return attributes
    }

    /// Entries as libntfs-3g returns them, collected whole on every call. The
    /// cookie is an index into that list, which is stable while the directory
    /// is unchanged — and the verifier (its modification time) says when not.
    private final class EntryList {
        var entries: [(name: String, inode: UInt64, isDirectory: Bool)] = []
    }

    func enumerateDirectory(_ directory: FSItem, startingAt cookie: FSDirectoryCookie,
                            verifier: FSDirectoryVerifier, attributes: FSItem.GetAttributesRequest?,
                            packer: FSDirectoryEntryPacker,
                            replyHandler: @escaping (FSDirectoryVerifier, (any Error)?) -> Void) {
        guard let directory = directory as? NTFSItem else { return replyHandler(verifier, Self.error(ENOTDIR)) }
        perform({ replyHandler(verifier, $0) }) { [self] handle in
            var directoryAttributes = appntfs_attributes()
            let statResult = appntfs_getattr(handle.pointer, directory.inode, &directoryAttributes)
            guard statResult == 0 else { return replyHandler(verifier, Self.error(statResult)) }
            let time = directoryAttributes.modify_time
            let current = FSDirectoryVerifier(max(1, UInt64(time.tv_sec) &* 1_000_000_000 &+ UInt64(time.tv_nsec)))
            if cookie != FSDirectoryCookie.initial, verifier != current {
                return replyHandler(current, FSError(.invalidDirectoryCookie))
            }

            let list = EntryList()
            let result = appntfs_readdir(handle.pointer, directory.inode, Unmanaged.passUnretained(list).toOpaque()) {
                context, name, inode, isDirectory in
                let list = Unmanaged<EntryList>.fromOpaque(context!).takeUnretainedValue()
                list.entries.append((String(cString: name!), inode, isDirectory != 0))
                return 0
            }
            guard result == 0 else { return replyHandler(verifier, Self.error(result)) }

            // "." and ".." only for plain readdir; FSKit forbids them when
            // attributes are requested (getattrlistbulk).
            let entries = list.entries.filter { attributes == nil || ($0.name != "." && $0.name != "..") }
            var index = Int(cookie.rawValue)
            while index < entries.count {
                let entry = entries[index]
                let isDot = entry.name == "." || entry.name == ".."
                // ".." of the root is the root itself, which `parent` already says.
                let inode = entry.name == ".." ? directory.parent : entry.inode
                var entryAttributes: FSItem.Attributes?
                if attributes != nil, !isDot {
                    var source = appntfs_attributes()
                    if appntfs_getattr(handle.pointer, inode, &source) == 0 {
                        entryAttributes = Self.attributes(source, parent: directory.inode)
                    }
                }
                let packed = packer.packEntry(
                    name: FSFileName(string: entry.name),
                    itemType: entry.isDirectory ? .directory : .file,
                    itemID: Self.identifier(inode),
                    nextCookie: FSDirectoryCookie(UInt64(index + 1)),
                    attributes: entryAttributes
                )
                if !packed { break }
                index += 1
            }
            replyHandler(current, nil)
        }
    }

    func openItem(_ item: FSItem, modes: FSVolume.OpenModes, replyHandler: @escaping ((any Error)?) -> Void) {
        guard let item = item as? NTFSItem else { return replyHandler(Self.error(EINVAL)) }
        if modes.contains(.write) && handle?.readOnly == true { return replyHandler(Self.error(EROFS)) }
        perform(replyHandler) { _ in
            item.isOpen = true
            replyHandler(nil)
        }
    }

    /// `modes` are the ones still open; none left means closed.
    func closeItem(_ item: FSItem, modes: FSVolume.OpenModes, replyHandler: @escaping ((any Error)?) -> Void) {
        guard let item = item as? NTFSItem, modes.isEmpty else { return replyHandler(nil) }
        perform(replyHandler) { [self] handle in
            item.isOpen = false
            reap(item, handle)
            replyHandler(nil)
        }
    }

    func read(from item: FSItem, at offset: off_t, length: Int, into buffer: FSMutableFileDataBuffer,
              replyHandler: @escaping (Int, (any Error)?) -> Void) {
        guard let item = item as? NTFSItem else { return replyHandler(0, Self.error(EINVAL)) }
        perform({ replyHandler(0, $0) }) { handle in
            let count = min(length, buffer.length)
            let result = buffer.withUnsafeMutableBytes { bytes in
                appntfs_read(handle.pointer, item.inode, UInt64(offset), UInt64(count), bytes.baseAddress)
            }
            if result < 0 {
                replyHandler(0, Self.error(Int32(-result)))
            } else {
                replyHandler(Int(result), nil)
            }
        }
    }

    // MARK: - Writing

    func write(contents: Data, to item: FSItem, at offset: off_t, replyHandler: @escaping (Int, (any Error)?) -> Void) {
        guard let item = item as? NTFSItem, offset >= 0 else { return replyHandler(0, Self.error(EINVAL)) }
        performWrite({ replyHandler(0, $0) }) { handle in
            let result = contents.withUnsafeBytes { bytes in
                appntfs_write(handle.pointer, item.inode, UInt64(offset), UInt64(bytes.count), bytes.baseAddress)
            }
            if result < 0 {
                replyHandler(0, Self.error(Int32(-result)))
            } else {
                replyHandler(Int(result), nil)
            }
        }
    }

    /// Applies what NTFS can hold and marks it consumed. Mode, owner and
    /// group are consumed without effect, as the ACLs aren't mapped — refusing
    /// them would make `cp -p` and Finder copies fail. Returns 0 or an errno.
    private static func apply(_ request: FSItem.SetAttributesRequest, to inode: UInt64, _ handle: NTFSHandle) -> Int32 {
        var source = appntfs_attributes()
        var result = appntfs_getattr(handle.pointer, inode, &source)
        guard result == 0 else { return result }

        if request.isValid(.size) {
            guard source.is_directory == 0 else { return EISDIR }
            result = appntfs_truncate(handle.pointer, inode, request.size)
            guard result == 0 else { return result }
            request.consumedAttributes.insert(.size)
        }

        // In appntfs_set_times's argument order; NULL leaves a time as it is.
        let kinds: [FSItem.Attribute] = [.birthTime, .modifyTime, .changeTime, .accessTime]
        if kinds.contains(where: request.isValid) {
            // Only valid ones are read: FSKit faults on reading any other.
            var times = kinds.map { kind -> timespec in
                guard request.isValid(kind) else { return timespec() }
                switch kind {
                case .birthTime: return request.birthTime
                case .modifyTime: return request.modifyTime
                case .changeTime: return request.changeTime
                default: return request.accessTime
                }
            }
            result = times.withUnsafeMutableBufferPointer { buffer in
                let base = buffer.baseAddress!
                let pointers = kinds.indices.map { request.isValid(kinds[$0]) ? base + $0 : nil }
                return appntfs_set_times(handle.pointer, inode, pointers[0], pointers[1], pointers[2], pointers[3])
            }
            guard result == 0 else { return result }
            for kind in kinds where request.isValid(kind) {
                request.consumedAttributes.insert(kind)
            }
        }

        if request.isValid(.flags) {
            // UF_HIDDEN is the one BSD flag with an NTFS counterpart.
            let hidden = request.flags & UInt32(UF_HIDDEN) != 0
            if hidden != (source.is_hidden != 0) {
                result = appntfs_set_hidden(handle.pointer, inode, hidden ? 1 : 0)
                guard result == 0 else { return result }
            }
            request.consumedAttributes.insert(.flags)
        }

        for attribute: FSItem.Attribute in [.mode, .uid, .gid] where request.isValid(attribute) {
            request.consumedAttributes.insert(attribute)
        }
        return 0
    }

    func setAttributes(_ newAttributes: FSItem.SetAttributesRequest, on item: FSItem,
                       replyHandler: @escaping (FSItem.Attributes?, (any Error)?) -> Void) {
        guard let item = item as? NTFSItem else { return replyHandler(nil, Self.error(EINVAL)) }
        performWrite({ replyHandler(nil, $0) }) { handle in
            let result = Self.apply(newAttributes, to: item.inode, handle)
            guard result == 0 else { return replyHandler(nil, Self.error(result)) }
            let attributes = Self.attributes(of: item, handle)
            replyHandler(attributes.attributes, attributes.error)
        }
    }

    func createItem(named name: FSFileName, type: FSItem.ItemType, inDirectory directory: FSItem,
                    attributes newAttributes: FSItem.SetAttributesRequest,
                    replyHandler: @escaping (FSItem?, FSFileName?, (any Error)?) -> Void) {
        guard let directory = directory as? NTFSItem, let string = name.string else {
            return replyHandler(nil, nil, Self.error(EINVAL))
        }
        // FIFOs, sockets and devices have NTFS encodings (Interix), but
        // nothing on Windows reads them.
        guard type == .file || type == .directory else { return replyHandler(nil, nil, Self.error(ENOTSUP)) }
        performWrite({ replyHandler(nil, nil, $0) }) { [self] handle in
            var inode: UInt64 = 0
            var result = appntfs_create(handle.pointer, directory.inode, string, type == .directory ? 1 : 0, &inode)
            guard result == 0 else { return replyHandler(nil, nil, Self.error(result)) }
            // The new file stays even if this fails, as with open(2) + utimes(2).
            result = Self.apply(newAttributes, to: inode, handle)
            if result != 0 {
                log.error("create: attributes not applied to \(inode): \(result)")
            }
            // A record freed earlier may come back with the same number.
            forget(inode)
            replyHandler(item(inode: inode, parent: directory.inode), name, nil)
        }
    }

    func createSymbolicLink(named name: FSFileName, inDirectory directory: FSItem,
                            attributes newAttributes: FSItem.SetAttributesRequest, linkContents contents: FSFileName,
                            replyHandler: @escaping (FSItem?, FSFileName?, (any Error)?) -> Void) {
        // shortcut: no symlinks (NTFS reparse points), add if users ask for them.
        replyHandler(nil, nil, Self.error(ENOTSUP))
    }

    func createLink(to item: FSItem, named name: FSFileName, inDirectory directory: FSItem,
                    replyHandler: @escaping (FSFileName?, (any Error)?) -> Void) {
        guard let item = item as? NTFSItem, let directory = directory as? NTFSItem, let string = name.string else {
            return replyHandler(nil, Self.error(EINVAL))
        }
        performWrite({ replyHandler(nil, $0) }) { handle in
            let result = appntfs_link(handle.pointer, item.inode, directory.inode, string)
            replyHandler(result == 0 ? name : nil, result == 0 ? nil : Self.error(result))
        }
    }

    func renameItem(_ item: FSItem, inDirectory sourceDirectory: FSItem, named sourceName: FSFileName,
                    to destinationName: FSFileName, inDirectory destinationDirectory: FSItem, overItem: FSItem?,
                    replyHandler: @escaping (FSFileName?, (any Error)?) -> Void) {
        guard let item = item as? NTFSItem,
              let source = sourceDirectory as? NTFSItem, let destination = destinationDirectory as? NTFSItem,
              let from = sourceName.string, let to = destinationName.string else {
            return replyHandler(nil, Self.error(EINVAL))
        }
        performWrite({ replyHandler(nil, $0) }) { [self] handle in
            // An open file being replaced (a safe save) keeps its data, as
            // with remove; on failure its name goes back.
            let replaced = (overItem as? NTFSItem).flatMap { $0.inode == item.inode ? nil : $0 }
            var orphaned = false
            if let replaced, let result = orphanIfOpen(replaced, in: destination.inode, named: to, handle) {
                guard result == 0 else { return replyHandler(nil, Self.error(result)) }
                orphaned = true
            }
            let result = appntfs_rename(handle.pointer, source.inode, from, destination.inode, to)
            guard result == 0 else {
                if orphaned, let replaced {
                    replaced.isOrphan = false
                    replaced.parent = destination.inode
                    _ = appntfs_rename(handle.pointer, Self.root, Self.orphanName(replaced), destination.inode, to)
                    _ = appntfs_set_hidden(handle.pointer, replaced.inode, 0)
                }
                return replyHandler(nil, Self.error(result))
            }
            if let replaced, !orphaned {
                forget(replaced.inode)
            }
            item.parent = destination.inode
            replyHandler(destinationName, nil)
        }
    }

    func removeItem(_ item: FSItem, named name: FSFileName, fromDirectory directory: FSItem,
                    replyHandler: @escaping ((any Error)?) -> Void) {
        guard let item = item as? NTFSItem, let directory = directory as? NTFSItem, let string = name.string else {
            return replyHandler(Self.error(EINVAL))
        }
        performWrite(replyHandler) { [self] handle in
            if let result = orphanIfOpen(item, in: directory.inode, named: string, handle) {
                return replyHandler(result == 0 ? nil : Self.error(result))
            }
            let result = appntfs_remove(handle.pointer, directory.inode, string)
            guard result == 0 else { return replyHandler(Self.error(result)) }
            // With other hard links left the record lives on; looking it up
            // again just makes a fresh item.
            forget(item.inode)
            replyHandler(nil)
        }
    }

    func readSymbolicLink(_ item: FSItem, replyHandler: @escaping (FSFileName?, (any Error)?) -> Void) {
        replyHandler(nil, Self.error(EINVAL))
    }
}

// MARK: - Extended attributes

/// Stored as NTFS named streams, as ntfs-3g does on macOS: otherwise macOS
/// falls back to ._ files, which Windows shows.
extension NTFSVolume {
    private final class NameList {
        var names: [FSFileName] = []
    }

    func getXattr(named name: FSFileName, of item: FSItem,
                  replyHandler: @escaping (Data?, (any Error)?) -> Void) {
        guard let item = item as? NTFSItem, let name = name.string else {
            return replyHandler(nil, Self.error(EINVAL))
        }
        perform({ replyHandler(nil, $0) }) { handle in
            // The queue is serial, so the value can't change between the calls.
            let length = appntfs_xattr_get(handle.pointer, item.inode, name, nil, 0)
            guard length >= 0 else { return replyHandler(nil, Self.error(Int32(-length))) }
            var value = Data(count: Int(length))
            let read = value.withUnsafeMutableBytes {
                appntfs_xattr_get(handle.pointer, item.inode, name, $0.baseAddress, UInt64(length))
            }
            replyHandler(read < 0 ? nil : value, read < 0 ? Self.error(Int32(-read)) : nil)
        }
    }

    func setXattr(named name: FSFileName, to value: Data?, on item: FSItem,
                  policy: FSVolume.SetXattrPolicy, replyHandler: @escaping ((any Error)?) -> Void) {
        guard let item = item as? NTFSItem, let name = name.string else {
            return replyHandler(Self.error(EINVAL))
        }
        let mode: Int32
        switch policy {
        case .mustCreate: mode = Int32(APPNTFS_XATTR_CREATE)
        case .mustReplace: mode = Int32(APPNTFS_XATTR_REPLACE)
        case .delete: mode = -1
        default: mode = Int32(APPNTFS_XATTR_ALWAYS)
        }
        guard mode < 0 || value != nil else { return replyHandler(Self.error(EINVAL)) }
        performWrite(replyHandler) { handle in
            let result = mode < 0
                ? appntfs_xattr_remove(handle.pointer, item.inode, name)
                : value!.withUnsafeBytes {
                    appntfs_xattr_set(handle.pointer, item.inode, name, $0.baseAddress, UInt64($0.count), mode)
                }
            replyHandler(result == 0 ? nil : Self.error(result))
        }
    }

    func listXattrs(of item: FSItem, replyHandler: @escaping ([FSFileName]?, (any Error)?) -> Void) {
        guard let item = item as? NTFSItem else { return replyHandler(nil, Self.error(EINVAL)) }
        perform({ replyHandler(nil, $0) }) { handle in
            let list = NameList()
            let result = appntfs_xattr_list(handle.pointer, item.inode, Unmanaged.passUnretained(list).toOpaque()) {
                context, name in
                let list = Unmanaged<NameList>.fromOpaque(context!).takeUnretainedValue()
                list.names.append(FSFileName(string: String(cString: name!)))
            }
            replyHandler(result == 0 ? list.names : nil, result == 0 ? nil : Self.error(result))
        }
    }
}
