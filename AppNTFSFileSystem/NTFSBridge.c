#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/disk.h>
#include <sys/stat.h>
#include <sys/types.h>

#include <ntfs-3g/types.h>
#include <ntfs-3g/attrib.h>
#include <ntfs-3g/cache.h>
#include <ntfs-3g/device.h>
#include <ntfs-3g/dir.h>
#include <ntfs-3g/inode.h>
#include <ntfs-3g/layout.h>
#include <ntfs-3g/logfile.h>
#include <ntfs-3g/ntfstime.h>
#include <ntfs-3g/unistr.h>
#include <ntfs-3g/volume.h>

#include "NTFSBridge.h"

struct appntfs_volume {
    ntfs_volume *ntfs;
    struct device_state *device;
};

/// `ntfs_device.d_private`: the backend plus the file position that libntfs-3g's
/// seek/read/write calls expect a device to keep.
struct device_state {
    appntfs_backend backend;
    int64_t position;
};

static struct device_state *state_of(struct ntfs_device *dev) {
    return dev->d_private;
}

/// Unaligned I/O over a sector-only backend: widen to whole blocks, bounce
/// through a buffer, and for writes read the edge blocks first so the bytes
/// around the requested range are written back unchanged.
static int64_t transfer(struct device_state *state, void *buffer, int64_t count, int64_t offset, int writing) {
    const appntfs_backend *backend = &state->backend;
    if (offset < 0 || count < 0) {
        errno = EINVAL;
        return -1;
    }
    if ((uint64_t)offset >= backend->size || count == 0) {
        return 0;
    }
    if ((uint64_t)(offset + count) > backend->size) {
        count = (int64_t)(backend->size - (uint64_t)offset);
    }

    const uint64_t block = backend->block_size;
    const uint64_t start = (uint64_t)offset / block * block;
    const uint64_t end = ((uint64_t)(offset + count) + block - 1) / block * block;
    const int aligned = start == (uint64_t)offset && end == (uint64_t)(offset + count);

    int error;
    if (aligned) {
        error = writing
            ? backend->write_blocks(backend->context, buffer, start, end - start)
            : backend->read_blocks(backend->context, buffer, start, end - start);
    } else {
        uint8_t *bounce = malloc(end - start);
        if (bounce == NULL) {
            errno = ENOMEM;
            return -1;
        }
        error = backend->read_blocks(backend->context, bounce, start, end - start);
        if (error == 0 && writing) {
            memcpy(bounce + ((uint64_t)offset - start), buffer, (size_t)count);
            error = backend->write_blocks(backend->context, bounce, start, end - start);
        } else if (error == 0) {
            memcpy(buffer, bounce + ((uint64_t)offset - start), (size_t)count);
        }
        free(bounce);
    }
    if (error != 0) {
        errno = error;
        return -1;
    }
    return count;
}

static int device_open(struct ntfs_device *dev, int flags) {
    if ((flags & O_ACCMODE) == O_RDONLY) {
        NDevSetReadOnly(dev);
    }
    NDevSetOpen(dev);
    state_of(dev)->position = 0;
    return 0;
}

static int device_close(struct ntfs_device *dev) {
    NDevClearOpen(dev);
    return 0;
}

static s64 device_seek(struct ntfs_device *dev, s64 offset, int whence) {
    struct device_state *state = state_of(dev);
    switch (whence) {
    case SEEK_SET: state->position = offset; break;
    case SEEK_CUR: state->position += offset; break;
    case SEEK_END: state->position = (int64_t)state->backend.size + offset; break;
    default: errno = EINVAL; return -1;
    }
    return state->position;
}

static s64 device_pread(struct ntfs_device *dev, void *buf, s64 count, s64 offset) {
    return transfer(state_of(dev), buf, count, offset, 0);
}

static s64 device_pwrite(struct ntfs_device *dev, const void *buf, s64 count, s64 offset) {
    if (NDevReadOnly(dev)) {
        errno = EROFS;
        return -1;
    }
    NDevSetDirty(dev);
    return transfer(state_of(dev), (void *)buf, count, offset, 1);
}

static s64 device_read(struct ntfs_device *dev, void *buf, s64 count) {
    s64 done = device_pread(dev, buf, count, state_of(dev)->position);
    if (done > 0) state_of(dev)->position += done;
    return done;
}

static s64 device_write(struct ntfs_device *dev, const void *buf, s64 count) {
    s64 done = device_pwrite(dev, buf, count, state_of(dev)->position);
    if (done > 0) state_of(dev)->position += done;
    return done;
}

static int device_sync(struct ntfs_device *dev) {
    NDevClearDirty(dev);
    return 0;
}

static int device_stat(struct ntfs_device *dev, struct stat *buf) {
    memset(buf, 0, sizeof(*buf));
    buf->st_mode = S_IFBLK;
    buf->st_size = (off_t)state_of(dev)->backend.size;
    buf->st_blksize = (blksize_t)state_of(dev)->backend.block_size;
    return 0;
}

/// libntfs-3g asks a macOS device for its geometry through these two.
static int device_ioctl(struct ntfs_device *dev, unsigned long request, void *argp) {
    const appntfs_backend *backend = &state_of(dev)->backend;
    switch (request) {
    case DKIOCGETBLOCKSIZE: *(uint32_t *)argp = (uint32_t)backend->block_size; return 0;
    case DKIOCGETBLOCKCOUNT: *(uint64_t *)argp = backend->size / backend->block_size; return 0;
    default: errno = ENOTTY; return -1;
    }
}

static struct ntfs_device_operations device_operations = {
    .open = device_open,
    .close = device_close,
    .seek = device_seek,
    .read = device_read,
    .write = device_write,
    .pread = device_pread,
    .pwrite = device_pwrite,
    .sync = device_sync,
    .stat = device_stat,
    .ioctl = device_ioctl,
};

static appntfs_volume *mount_with_flags(const appntfs_backend *backend, ntfs_mount_flags flags, int *error) {
    struct device_state *state = calloc(1, sizeof(*state));
    appntfs_volume *volume = calloc(1, sizeof(*volume));
    if (state == NULL || volume == NULL) {
        free(state);
        free(volume);
        *error = ENOMEM;
        return NULL;
    }
    state->backend = *backend;
    // Names come out NFD, as macOS expects, and go onto the disk NFC, as
    // Windows writes them. On by default in this build; set so it can't drift.
    ntfs_macosx_normalize_filenames(1);

    struct ntfs_device *dev = ntfs_device_alloc("appntfs", 0, &device_operations, state);
    if (dev == NULL) {
        *error = errno ? errno : ENOMEM;
        free(state);
        free(volume);
        return NULL;
    }
    volume->ntfs = ntfs_device_mount(dev, flags);
    if (volume->ntfs == NULL) {
        *error = errno ? errno : EIO;
        ntfs_device_free(dev);
        free(state);
        free(volume);
        return NULL;
    }
    // What ntfs_mount() does after ntfs_device_mount(), which a custom device
    // has to repeat.
    ntfs_create_lru_caches(volume->ntfs);
    volume->device = state;
    // Counted once, as ntfs-3g's ntfs_open() does: the count scans all of
    // $Bitmap (~30 MB on 1 TB), and libntfs-3g keeps free_clusters current as
    // it allocates and frees. Recounting per statfs cost seconds per operation.
    if (ntfs_volume_get_free_space(volume->ntfs) != 0) {
        *error = errno ? errno : EIO;
        appntfs_unmount(volume);
        return NULL;
    }
    return volume;
}

appntfs_volume *appntfs_mount(const appntfs_backend *backend, int read_only, int *error) {
    // RECOVER: a volume unplugged without ejecting has a dirty $LogFile,
    // which a read-write mount resets — ntfs-3g's default. Hibernated
    // Windows and fast-startup caches are still refused (EPERM).
    return mount_with_flags(backend, read_only ? NTFS_MNT_RDONLY : NTFS_MNT_RECOVER, error);
}

int appntfs_unmount(appntfs_volume *volume) {
    // ntfs_umount frees the ntfs_device too, but not its d_private.
    int result = ntfs_umount(volume->ntfs, FALSE) ? (errno ? errno : EIO) : 0;
    free(volume->device);
    free(volume);
    return result;
}

const char *appntfs_label(appntfs_volume *volume) {
    return volume->ntfs->vol_name ? volume->ntfs->vol_name : "";
}

void appntfs_space(appntfs_volume *volume, uint64_t *cluster_size,
                   uint64_t *total_clusters, uint64_t *free_clusters) {
    ntfs_volume *vol = volume->ntfs;
    *cluster_size = vol->cluster_size;
    *total_clusters = (uint64_t)vol->nr_clusters;
    *free_clusters = vol->free_clusters > 0 ? (uint64_t)vol->free_clusters : 0;
}

int appntfs_getattr(appntfs_volume *volume, uint64_t inode, appntfs_attributes *out) {
    ntfs_inode *ni = ntfs_inode_open(volume->ntfs, inode);
    if (ni == NULL) {
        return errno ? errno : EIO;
    }
    memset(out, 0, sizeof(*out));
    out->inode = inode;
    out->is_directory = (ni->mrec->flags & MFT_RECORD_IS_DIRECTORY) != 0;
    out->is_hidden = (ni->flags & FILE_ATTR_HIDDEN) != 0;
    out->is_read_only = (ni->flags & FILE_ATTR_READONLY) != 0;
    out->link_count = le16_to_cpu(ni->mrec->link_count);
    if (!out->is_directory) {
        ntfs_attr *na = ntfs_attr_open(ni, AT_DATA, AT_UNNAMED, 0);
        if (na != NULL) {
            out->size = (uint64_t)na->data_size;
            out->allocated_size = (uint64_t)na->allocated_size;
            ntfs_attr_close(na);
        }
    }
    out->birth_time = ntfs2timespec(ni->creation_time);
    out->modify_time = ntfs2timespec(ni->last_data_change_time);
    out->change_time = ntfs2timespec(ni->last_mft_change_time);
    out->access_time = ntfs2timespec(ni->last_access_time);
    ntfs_inode_close(ni);
    return 0;
}

/// Case-insensitive and case-preserving, like Windows and like the volume the
/// module advertises: an exact match first, then one ignoring case.
///
/// Not libntfs-3g's own ignore-case mode (`ntfs_set_ignore_case`): that also
/// lowercases every name `ntfs_readdir` returns, so "Año.txt" would be listed
/// as "año.txt". The volume stays case-sensitive and only this lookup flips
/// the flag — safe because callers serialise all calls on a volume. Uses the
/// uncached lookup so a negative result from one pass can't answer the other.
int appntfs_lookup(appntfs_volume *volume, uint64_t directory, const char *name, uint64_t *inode) {
    ntfschar *uname = NULL;
    int uname_length = ntfs_mbstoucs(name, &uname);
    if (uname_length < 0) {
        return errno ? errno : EILSEQ;
    }
    ntfs_inode *dir = ntfs_inode_open(volume->ntfs, directory);
    if (dir == NULL) {
        int error = errno ? errno : EIO;
        free(uname);
        return error;
    }
    u64 reference = ntfs_inode_lookup_by_name(dir, uname, uname_length);
    if (reference == (u64)-1 && errno == ENOENT) {
        NVolClearCaseSensitive(volume->ntfs);
        reference = ntfs_inode_lookup_by_name(dir, uname, uname_length);
        NVolSetCaseSensitive(volume->ntfs);
    }
    int error = reference == (u64)-1 ? (errno ? errno : ENOENT) : 0;
    ntfs_inode_close(dir);
    free(uname);
    if (error == 0) {
        *inode = MREF(reference);
    }
    return error;
}

struct readdir_context {
    void *context;
    appntfs_entry_callback callback;
    uint64_t directory;
};

static int fill_entry(void *dirent, const ntfschar *name, const int name_len,
                      const int name_type, const s64 pos, const MFT_REF mref, const unsigned dt_type) {
    (void)pos;
    struct readdir_context *readdir = dirent;
    const uint64_t inode = MREF(mref);
    // Every file has a long name; the extra 8.3 alias would list it twice.
    if (name_type == FILE_NAME_DOS) {
        return 0;
    }
    char *utf8 = NULL;
    if (ntfs_ucstombs(name, name_len, &utf8, 0) < 0) {
        return 0;
    }
    const int is_dot = strcmp(utf8, ".") == 0 || strcmp(utf8, "..") == 0;
    // $MFT, $LogFile and the other metadata files sit in the root below
    // FILE_first_user; they are the volume's internals, not user files.
    int result = 0;
    if (is_dot || inode >= FILE_first_user) {
        result = readdir->callback(readdir->context, utf8, inode, dt_type == NTFS_DT_DIR);
    }
    free(utf8);
    return result;
}

int appntfs_readdir(appntfs_volume *volume, uint64_t directory, void *context, appntfs_entry_callback callback) {
    ntfs_inode *dir = ntfs_inode_open(volume->ntfs, directory);
    if (dir == NULL) {
        return errno ? errno : EIO;
    }
    struct readdir_context readdir = { context, callback, directory };
    s64 position = 0;
    int error = ntfs_readdir(dir, &position, &readdir, fill_entry) ? (errno ? errno : EIO) : 0;
    ntfs_inode_close(dir);
    return error;
}

int64_t appntfs_read(appntfs_volume *volume, uint64_t inode, uint64_t offset, uint64_t length, void *buffer) {
    ntfs_inode *ni = ntfs_inode_open(volume->ntfs, inode);
    if (ni == NULL) {
        return -(errno ? errno : EIO);
    }
    ntfs_attr *na = ntfs_attr_open(ni, AT_DATA, AT_UNNAMED, 0);
    if (na == NULL) {
        int error = errno ? errno : EIO;
        ntfs_inode_close(ni);
        return -error;
    }
    int64_t total = 0;
    while ((uint64_t)total < length) {
        s64 done = ntfs_attr_pread(na, (s64)(offset + (uint64_t)total), (s64)(length - (uint64_t)total),
                                   (uint8_t *)buffer + total);
        if (done < 0) {
            total = -(errno ? errno : EIO);
            break;
        }
        if (done == 0) {
            break;
        }
        total += done;
    }
    ntfs_attr_close(na);
    ntfs_inode_close(ni);
    return total;
}

// MARK: - Writing

static int errno_or(int fallback) {
    return errno ? errno : fallback;
}

int64_t appntfs_write(appntfs_volume *volume, uint64_t inode, uint64_t offset, uint64_t length, const void *buffer) {
    ntfs_inode *ni = ntfs_inode_open(volume->ntfs, inode);
    if (ni == NULL) {
        return -errno_or(EIO);
    }
    ntfs_attr *na = ntfs_attr_open(ni, AT_DATA, AT_UNNAMED, 0);
    if (na == NULL) {
        int error = errno_or(EIO);
        ntfs_inode_close(ni);
        return -error;
    }
    int64_t total = 0;
    while ((uint64_t)total < length) {
        s64 done = ntfs_attr_pwrite(na, (s64)(offset + (uint64_t)total), (s64)(length - (uint64_t)total),
                                    (const uint8_t *)buffer + total);
        if (done <= 0) {
            // A partial write still happened; report it, as write(2) would.
            if (total == 0) {
                total = -(done < 0 ? errno_or(EIO) : EIO);
            }
            break;
        }
        total += done;
    }
    ntfs_attr_close(na);
    if (total > 0) {
        ntfs_inode_update_times(ni, NTFS_UPDATE_MCTIME);
    }
    // Closing writes the MFT record back; a failure there loses the write.
    if (ntfs_inode_close(ni) && total >= 0) {
        total = -errno_or(EIO);
    }
    return total;
}

int appntfs_truncate(appntfs_volume *volume, uint64_t inode, uint64_t size) {
    ntfs_inode *ni = ntfs_inode_open(volume->ntfs, inode);
    if (ni == NULL) {
        return errno_or(EIO);
    }
    ntfs_attr *na = ntfs_attr_open(ni, AT_DATA, AT_UNNAMED, 0);
    if (na == NULL) {
        int error = errno_or(EIO);
        ntfs_inode_close(ni);
        return error;
    }
    int error = 0;
    if ((s64)size != na->data_size) {
        error = ntfs_attr_truncate(na, (s64)size) ? errno_or(EIO) : 0;
        if (!error) {
            ntfs_inode_update_times(ni, NTFS_UPDATE_MCTIME);
        }
    }
    ntfs_attr_close(na);
    if (ntfs_inode_close(ni) && !error) {
        error = errno_or(EIO);
    }
    return error;
}

int appntfs_set_times(appntfs_volume *volume, uint64_t inode, const struct timespec *birth,
                      const struct timespec *modify, const struct timespec *change,
                      const struct timespec *access) {
    ntfs_inode *ni = ntfs_inode_open(volume->ntfs, inode);
    if (ni == NULL) {
        return errno_or(EIO);
    }
    if (birth) ni->creation_time = timespec2ntfs(*birth);
    if (modify) ni->last_data_change_time = timespec2ntfs(*modify);
    if (change) ni->last_mft_change_time = timespec2ntfs(*change);
    if (access) ni->last_access_time = timespec2ntfs(*access);
    // The times are also copied into each directory entry naming the file,
    // which is what Windows Explorer shows.
    ntfs_inode_mark_dirty(ni);
    NInoFileNameSetDirty(ni);
    return ntfs_inode_close(ni) ? errno_or(EIO) : 0;
}

int appntfs_set_hidden(appntfs_volume *volume, uint64_t inode, int hidden) {
    ntfs_inode *ni = ntfs_inode_open(volume->ntfs, inode);
    if (ni == NULL) {
        return errno_or(EIO);
    }
    if (hidden) {
        ni->flags |= FILE_ATTR_HIDDEN;
    } else {
        ni->flags &= ~FILE_ATTR_HIDDEN;
    }
    ntfs_inode_mark_dirty(ni);
    NInoFileNameSetDirty(ni);
    return ntfs_inode_close(ni) ? errno_or(EIO) : 0;
}

/// A name Windows can't open: control characters, " * / : < > ? \\ |, a
/// trailing dot or space, or a DOS device name (CON, NUL, COM1, …). NTFS
/// itself would store it, so only new names are checked — existing ones stay
/// readable and removable.
static int is_forbidden(appntfs_volume *volume, const ntfschar *name, int length) {
    return ntfs_forbidden_names(volume->ntfs, name, length, TRUE);
}

/// UTF-8 to NTFS's UTF-16 (NFC). Returns the length, or a negated errno.
static int to_ntfs_name(const char *name, ntfschar **out) {
    *out = NULL;
    int length = ntfs_mbstoucs(name, out);
    if (length < 0) {
        return -errno_or(EILSEQ);
    }
    if (length == 0 || length > NTFS_MAX_NAME_LEN) {
        free(*out);
        *out = NULL;
        return length == 0 ? -EINVAL : -ENAMETOOLONG;
    }
    return length;
}

/// 0 if `name` can be given to a new entry, else the errno to refuse it with.
static int check_new_name(appntfs_volume *volume, const char *name) {
    ntfschar *uname;
    int length = to_ntfs_name(name, &uname);
    if (length < 0) {
        return -length;
    }
    int error = is_forbidden(volume, uname, length) ? EINVAL : 0;
    free(uname);
    return error;
}

int appntfs_create(appntfs_volume *volume, uint64_t directory, const char *name, int is_directory, uint64_t *inode) {
    // libntfs-3g only refuses exact duplicates; Windows would see "a.txt" and
    // "A.txt" in one directory as a corrupt volume.
    uint64_t existing;
    int error = appntfs_lookup(volume, directory, name, &existing);
    if (error != ENOENT) {
        return error == 0 ? EEXIST : error;
    }
    ntfschar *uname;
    int length = to_ntfs_name(name, &uname);
    if (length < 0) {
        return -length;
    }
    if (is_forbidden(volume, uname, length)) {
        free(uname);
        return EINVAL;
    }
    ntfs_inode *dir = ntfs_inode_open(volume->ntfs, directory);
    if (dir == NULL) {
        error = errno_or(EIO);
        free(uname);
        return error;
    }
    // Security ID 0: no explicit ACL, so Windows applies the parent's
    // inherited permissions.
    ntfs_inode *ni = ntfs_create(dir, const_cpu_to_le32(0), uname, (u8)length, is_directory ? S_IFDIR : S_IFREG);
    error = ni == NULL ? errno_or(EIO) : 0;
    if (ni != NULL) {
        *inode = ni->mft_no;
        if (ntfs_inode_close(ni)) {
            error = errno_or(EIO);
        }
    }
    if (ntfs_inode_close(dir) && !error) {
        error = errno_or(EIO);
    }
    free(uname);
    return error;
}

/// Adds `name` in `dir` for `ni` without closing either. Directories are
/// accepted here because rename needs them; the public link refuses them.
static int add_name(ntfs_inode *ni, ntfs_inode *dir, const char *name) {
    ntfschar *uname;
    int length = to_ntfs_name(name, &uname);
    if (length < 0) {
        return -length;
    }
    int error = ntfs_forbidden_names(ni->vol, uname, length, TRUE) ? EINVAL
              : ntfs_link(ni, dir, uname, (u8)length) ? errno_or(EIO) : 0;
    if (!error) {
        ntfs_inode_update_times(ni, NTFS_UPDATE_CTIME);
        ntfs_inode_update_times(dir, NTFS_UPDATE_MCTIME);
    }
    free(uname);
    return error;
}

int appntfs_link(appntfs_volume *volume, uint64_t inode, uint64_t directory, const char *name) {
    uint64_t existing;
    int error = appntfs_lookup(volume, directory, name, &existing);
    if (error != ENOENT) {
        return error == 0 ? EEXIST : error;
    }
    ntfs_inode *ni = ntfs_inode_open(volume->ntfs, inode);
    if (ni == NULL) {
        return errno_or(EIO);
    }
    ntfs_inode *dir = ntfs_inode_open(volume->ntfs, directory);
    if (dir == NULL) {
        error = errno_or(EIO);
        ntfs_inode_close(ni);
        return error;
    }
    error = (ni->mrec->flags & MFT_RECORD_IS_DIRECTORY) ? EPERM : add_name(ni, dir, name);
    if (ntfs_inode_close(dir) && !error) error = errno_or(EIO);
    if (ntfs_inode_close(ni) && !error) error = errno_or(EIO);
    return error;
}

/// Removes the name `name` of `inode` from `directory`. libntfs-3g matches
/// the name ignoring case if no exact match exists.
static int remove_name(appntfs_volume *volume, uint64_t directory, uint64_t inode, const char *name) {
    ntfschar *uname;
    int length = to_ntfs_name(name, &uname);
    if (length < 0) {
        return -length;
    }
    ntfs_inode *ni = ntfs_inode_open(volume->ntfs, inode);
    ntfs_inode *dir = ni ? ntfs_inode_open(volume->ntfs, directory) : NULL;
    if (dir == NULL) {
        int error = errno_or(EIO);
        if (ni) ntfs_inode_close(ni);
        free(uname);
        return error;
    }
    // Closes both inodes, whatever the outcome. No path: nothing here was
    // cached by path.
    int error = ntfs_delete(volume->ntfs, NULL, ni, dir, uname, (u8)length) ? errno_or(EIO) : 0;
    free(uname);
    return error;
}

int appntfs_remove(appntfs_volume *volume, uint64_t directory, const char *name) {
    if (strcmp(name, ".") == 0 || strcmp(name, "..") == 0) {
        return EINVAL;
    }
    uint64_t inode;
    int error = appntfs_lookup(volume, directory, name, &inode);
    if (error) {
        return error;
    }
    if (inode < FILE_first_user) {
        return EPERM;
    }
    return remove_name(volume, directory, inode, name);
}

/// The directory holding `inode`, from its first FILE_NAME. Only meaningful
/// for directories, which NTFS gives exactly one parent.
static int parent_of(appntfs_volume *volume, uint64_t inode, uint64_t *parent) {
    ntfs_inode *ni = ntfs_inode_open(volume->ntfs, inode);
    if (ni == NULL) {
        return errno_or(EIO);
    }
    ntfs_attr_search_ctx *ctx = ntfs_attr_get_search_ctx(ni, NULL);
    int error = ctx == NULL ? errno_or(ENOMEM) : 0;
    if (!error) {
        if (ntfs_attr_lookup(AT_FILE_NAME, AT_UNNAMED, 0, CASE_SENSITIVE, 0, NULL, 0, ctx)) {
            error = errno_or(EIO);
        } else {
            const FILE_NAME_ATTR *fn = (const FILE_NAME_ATTR *)((const u8 *)ctx->attr +
                                                                le16_to_cpu(ctx->attr->value_offset));
            *parent = MREF_LE(fn->parent_directory);
        }
        ntfs_attr_put_search_ctx(ctx);
    }
    ntfs_inode_close(ni);
    return error;
}

/// Whether `directory` is `ancestor` or lies beneath it.
static int is_within(appntfs_volume *volume, uint64_t directory, uint64_t ancestor, int *within) {
    for (int depth = 0; depth < 4096; depth++) {
        if (directory == ancestor) {
            *within = 1;
            return 0;
        }
        if (directory == APPNTFS_ROOT_INODE) {
            *within = 0;
            return 0;
        }
        int error = parent_of(volume, directory, &directory);
        if (error) {
            return error;
        }
    }
    return ELOOP;
}

static int is_directory(appntfs_volume *volume, uint64_t inode, int *result) {
    appntfs_attributes attributes;
    int error = appntfs_getattr(volume, inode, &attributes);
    if (!error) {
        *result = attributes.is_directory;
    }
    return error;
}

/// Link the new name, then drop the old one: if anything fails midway the
/// file has two names, never none.
static int move_name(appntfs_volume *volume, uint64_t inode, uint64_t from_directory, const char *from_name,
                     uint64_t to_directory, const char *to_name) {
    ntfs_inode *ni = ntfs_inode_open(volume->ntfs, inode);
    if (ni == NULL) {
        return errno_or(EIO);
    }
    ntfs_inode *dir = ntfs_inode_open(volume->ntfs, to_directory);
    if (dir == NULL) {
        int error = errno_or(EIO);
        ntfs_inode_close(ni);
        return error;
    }
    int error = add_name(ni, dir, to_name);
    if (ntfs_inode_close(dir) && !error) error = errno_or(EIO);
    if (ntfs_inode_close(ni) && !error) error = errno_or(EIO);
    return error ? error : remove_name(volume, from_directory, inode, from_name);
}

int appntfs_rename(appntfs_volume *volume, uint64_t from_directory, const char *from_name,
                   uint64_t to_directory, const char *to_name) {
    if (!strcmp(from_name, ".") || !strcmp(from_name, "..") || !strcmp(to_name, ".") || !strcmp(to_name, "..")) {
        return EINVAL;
    }
    // Before anything moves: a refused name found later, after the target
    // was removed, would lose the target.
    int error = check_new_name(volume, to_name);
    if (error) {
        return error;
    }
    uint64_t inode, target;
    error = appntfs_lookup(volume, from_directory, from_name, &inode);
    if (error) {
        return error;
    }
    if (inode < FILE_first_user) {
        return EPERM;
    }
    int moving_directory;
    if ((error = is_directory(volume, inode, &moving_directory))) {
        return error;
    }
    if (moving_directory && from_directory != to_directory) {
        int within;
        if ((error = is_within(volume, to_directory, inode, &within))) {
            return error;
        }
        if (within) {
            return EINVAL;
        }
    }

    error = appntfs_lookup(volume, to_directory, to_name, &target);
    if (error && error != ENOENT) {
        return error;
    }
    if (error == 0 && target == inode) {
        if (from_directory == to_directory && strcmp(from_name, to_name) == 0) {
            return 0;
        }
        // Same file under another case ("a.txt" → "A.txt"): the index treats
        // both as one name, so go through a temporary one.
        char temporary[64];
        snprintf(temporary, sizeof(temporary), ".appntfs-rename-%llu", (unsigned long long)inode);
        if ((error = move_name(volume, inode, from_directory, from_name, from_directory, temporary))) {
            return error;
        }
        return move_name(volume, inode, from_directory, temporary, to_directory, to_name);
    }
    if (error == 0) {
        int target_is_directory;
        if ((error = is_directory(volume, target, &target_is_directory))) {
            return error;
        }
        if (moving_directory && !target_is_directory) return ENOTDIR;
        if (!moving_directory && target_is_directory) return EISDIR;
        // A non-empty directory target fails here with ENOTEMPTY, before
        // anything has moved.
        if ((error = appntfs_remove(volume, to_directory, to_name))) {
            return error;
        }
    }
    return move_name(volume, inode, from_directory, from_name, to_directory, to_name);
}

// MARK: - Extended attributes

// Each one is a named $DATA stream of the same name, as ntfs-3g stores them
// on macOS (auto_xattr), so drives written by either read the same — and
// nothing lands in ._ files Windows would show.

typedef struct {
    ntfs_inode *ni;
    ntfschar *uname;
    int length;
} xattr_target;

/// Opens the inode and converts the name. 0, or an errno with nothing open.
static int open_xattr(appntfs_volume *volume, uint64_t inode, const char *name, xattr_target *target) {
    target->length = to_ntfs_name(name, &target->uname);
    if (target->length < 0) {
        return -target->length;
    }
    target->ni = ntfs_inode_open(volume->ntfs, inode);
    if (target->ni == NULL) {
        int error = errno_or(EIO);
        free(target->uname);
        return error;
    }
    return 0;
}

/// Closes what open_xattr opened; a failure writing the MFT record back
/// replaces a success.
static int close_xattr(xattr_target *target, int error) {
    free(target->uname);
    if (ntfs_inode_close(target->ni) && !error) {
        error = errno_or(EIO);
    }
    return error;
}

int64_t appntfs_xattr_get(appntfs_volume *volume, uint64_t inode, const char *name, void *buffer, uint64_t size) {
    xattr_target target;
    int error = open_xattr(volume, inode, name, &target);
    if (error) {
        return -error;
    }
    int64_t result;
    ntfs_attr *na = ntfs_attr_open(target.ni, AT_DATA, target.uname, (u32)target.length);
    if (na == NULL) {
        result = -(errno == ENOENT ? ENOATTR : errno_or(EIO));
    } else if (buffer == NULL) {
        result = na->data_size;
    } else if ((uint64_t)na->data_size > size) {
        result = -ERANGE;
    } else {
        result = 0;
        while (result < na->data_size) {
            s64 done = ntfs_attr_pread(na, result, na->data_size - result, (uint8_t *)buffer + result);
            if (done <= 0) {
                result = -(done < 0 ? errno_or(EIO) : EIO);
                break;
            }
            result += done;
        }
    }
    if (na) {
        ntfs_attr_close(na);
    }
    int closed = close_xattr(&target, 0);
    return result < 0 ? result : closed ? -closed : result;
}

int appntfs_xattr_set(appntfs_volume *volume, uint64_t inode, const char *name, const void *value,
                      uint64_t length, int policy) {
    xattr_target target;
    int error = open_xattr(volume, inode, name, &target);
    if (error) {
        return error;
    }
    int exists = ntfs_attr_exist(target.ni, AT_DATA, target.uname, (u32)target.length);
    if (exists && policy == APPNTFS_XATTR_CREATE) {
        error = EEXIST;
    } else if (!exists && policy == APPNTFS_XATTR_REPLACE) {
        error = ENOATTR;
    } else if (!exists && ntfs_attr_add(target.ni, AT_DATA, target.uname, (u8)target.length, NULL, 0)) {
        error = errno_or(EIO);
    }
    if (!error) {
        ntfs_attr *na = ntfs_attr_open(target.ni, AT_DATA, target.uname, (u32)target.length);
        if (na == NULL) {
            error = errno_or(EIO);
        } else {
            if (ntfs_attr_truncate(na, (s64)length)) {
                error = errno_or(EIO);
            }
            for (uint64_t done = 0; !error && done < length;) {
                s64 wrote = ntfs_attr_pwrite(na, (s64)done, (s64)(length - done), (const uint8_t *)value + done);
                if (wrote <= 0) {
                    error = wrote < 0 ? errno_or(EIO) : EIO;
                }
                done += wrote > 0 ? (uint64_t)wrote : 0;
            }
            ntfs_attr_close(na);
        }
    }
    if (!error) {
        ntfs_inode_update_times(target.ni, NTFS_UPDATE_CTIME);
    }
    return close_xattr(&target, error);
}

int appntfs_xattr_remove(appntfs_volume *volume, uint64_t inode, const char *name) {
    xattr_target target;
    int error = open_xattr(volume, inode, name, &target);
    if (error) {
        return error;
    }
    if (!ntfs_attr_exist(target.ni, AT_DATA, target.uname, (u32)target.length)) {
        error = ENOATTR;
    } else if (ntfs_attr_remove(target.ni, AT_DATA, target.uname, (u32)target.length)) {
        error = errno_or(EIO);
    } else {
        ntfs_inode_update_times(target.ni, NTFS_UPDATE_CTIME);
    }
    return close_xattr(&target, error);
}

int appntfs_xattr_list(appntfs_volume *volume, uint64_t inode, void *context, appntfs_xattr_callback callback) {
    ntfs_inode *ni = ntfs_inode_open(volume->ntfs, inode);
    if (ni == NULL) {
        return errno_or(EIO);
    }
    ntfs_attr_search_ctx *ctx = ntfs_attr_get_search_ctx(ni, NULL);
    if (ctx == NULL) {
        int error = errno_or(ENOMEM);
        ntfs_inode_close(ni);
        return error;
    }
    int error = 0;
    while (!ntfs_attr_lookup(AT_DATA, NULL, 0, CASE_SENSITIVE, 0, NULL, 0, ctx)) {
        ATTR_RECORD *record = ctx->attr;
        if (record->name_length == 0) {
            continue;  // the file's contents
        }
        char *name = NULL;
        if (ntfs_ucstombs((ntfschar *)((u8 *)record + le16_to_cpu(record->name_offset)),
                          record->name_length, &name, 0) < 0) {
            error = errno_or(EILSEQ);
            break;
        }
        callback(context, name);
        free(name);
    }
    if (!error && errno != ENOENT) {
        error = errno_or(EIO);
    }
    ntfs_attr_put_search_ctx(ctx);
    if (ntfs_inode_close(ni) && !error) {
        error = errno_or(EIO);
    }
    return error;
}

// MARK: - Checking

/// EPERM when $LogFile says Windows kept metadata cached (fast startup, or a
/// hibernated system), 0 otherwise — including a merely dirty log, which a
/// read-write mount resets. The rules of ntfs_device_mount's own check, read
/// without writing.
static int check_logfile(ntfs_volume *vol) {
    ntfs_inode *ni = ntfs_inode_open(vol, FILE_LogFile);
    if (ni == NULL) {
        return errno_or(EIO);
    }
    ntfs_attr *na = ntfs_attr_open(ni, AT_DATA, AT_UNNAMED, 0);
    if (na == NULL) {
        int error = errno_or(EIO);
        ntfs_inode_close(ni);
        return error;
    }
    RESTART_PAGE_HEADER *restart = NULL;
    ntfs_check_logfile(na, &restart);
    int error = restart && restart->major_ver == const_cpu_to_le16(2) && restart->minor_ver == const_cpu_to_le16(0)
        ? EPERM : 0;
    free(restart);
    ntfs_attr_close(na);
    ntfs_inode_close(ni);
    return error;
}

int appntfs_check(const appntfs_backend *backend) {
    int error = 0;
    appntfs_volume *volume = appntfs_mount(backend, 1, &error);
    if (volume == NULL) {
        return error;
    }
    if (ntfs_volume_check_hiberfile(volume->ntfs, 0) < 0) {
        error = errno == EPERM ? EPERM : errno_or(EIO);
    } else {
        error = check_logfile(volume->ntfs);
    }
    int unmount = appntfs_unmount(volume);
    return error ? error : unmount;
}

int appntfs_repair(const appntfs_backend *backend) {
    int error = appntfs_check(backend);
    if (error != EPERM) {
        return error;  // nothing to repair, or unreadable
    }
    // FORENSIC: read-write, without the checks that refuse this volume.
    error = 0;
    appntfs_volume *volume = mount_with_flags(backend, NTFS_MNT_FORENSIC, &error);
    if (volume == NULL) {
        return error;
    }
    if (ntfs_volume_check_hiberfile(volume->ntfs, 0) < 0) {
        error = EPERM;  // hibernated: resuming would undo any change
    } else if (ntfs_logfile_reset(volume->ntfs)
               || ntfs_volume_write_flags(volume->ntfs, volume->ntfs->flags & ~VOLUME_IS_DIRTY)) {
        error = errno_or(EIO);
    }
    int unmount = appntfs_unmount(volume);
    return error ? error : unmount;
}
