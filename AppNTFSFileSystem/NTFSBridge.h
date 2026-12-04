// Thin C layer over libntfs-3g, the only file that sees its headers. Swift
// (the FSKit module) and dev-tools/ntfs-bridge-check.c (a file-backed check)
// both drive NTFS through this API, so libntfs-3g's quirks stay in one place.
//
// libntfs-3g is not thread-safe: callers serialise every call on a volume.
#ifndef APPNTFS_NTFS_BRIDGE_H
#define APPNTFS_NTFS_BRIDGE_H

#include <stdint.h>
#include <time.h>

/// Where the bytes come from. Offsets and lengths handed to these callbacks
/// are always multiples of `block_size` — the bridge does the unaligned
/// read-modify-write, because libntfs-3g reads and writes at any offset while
/// block devices (FSBlockDeviceResource) accept whole sectors only.
typedef struct appntfs_backend {
    void *context;
    uint64_t block_size;
    uint64_t size;
    /// Return 0, or an errno.
    int (*read_blocks)(void *context, void *buffer, uint64_t offset, uint64_t length);
    int (*write_blocks)(void *context, const void *buffer, uint64_t offset, uint64_t length);
} appntfs_backend;

typedef struct appntfs_volume appntfs_volume;

/// The root directory's MFT record number.
#define APPNTFS_ROOT_INODE 5

/// Extended attributes, stored as named $DATA streams of the same name.
enum { APPNTFS_XATTR_ALWAYS = 0, APPNTFS_XATTR_CREATE = 1, APPNTFS_XATTR_REPLACE = 2 };
typedef void (*appntfs_xattr_callback)(void *context, const char *name);
/// The value's length, or -errno (ENOATTR when absent, ERANGE when `size`
/// is too small). With a NULL `buffer`, only the length.
int64_t appntfs_xattr_get(appntfs_volume *volume, uint64_t inode, const char *name, void *buffer, uint64_t size);
/// `policy` is an APPNTFS_XATTR_* value: EEXIST / ENOATTR when it isn't met.
int appntfs_xattr_set(appntfs_volume *volume, uint64_t inode, const char *name, const void *value,
                      uint64_t length, int policy);
/// ENOATTR when absent.
int appntfs_xattr_remove(appntfs_volume *volume, uint64_t inode, const char *name);
/// Names come back decomposed (NFD), like file names; any form is accepted.
int appntfs_xattr_list(appntfs_volume *volume, uint64_t inode, void *context, appntfs_xattr_callback callback);

/// Whether a read-write mount would be accepted, read without writing (the
/// FSKit module's fsck). 0 when it would; EPERM when Windows is hibernated or
/// kept the volume's metadata cached (fast startup) — only Windows, or
/// ntfsfix, can release it; another errno when the volume can't be read.
int appntfs_check(const appntfs_backend *backend);

/// fsck -y: when the check fails with EPERM because Windows kept the
/// volume cached (fast startup), resets $LogFile and clears the dirty flag,
/// as `ntfsfix -d` does — Windows' cached changes are lost. Still EPERM for a
/// hibernated Windows, which only shutting it down releases.
int appntfs_repair(const appntfs_backend *backend);

/// `NULL` on failure with `*error` set. The backend is copied; its context
/// must outlive the volume.
appntfs_volume *appntfs_mount(const appntfs_backend *backend, int read_only, int *error);
/// Flushes and frees the volume. Returns 0 or an errno.
int appntfs_unmount(appntfs_volume *volume);

/// UTF-8 label, owned by the volume. Empty string when the volume has none.
const char *appntfs_label(appntfs_volume *volume);
void appntfs_space(appntfs_volume *volume, uint64_t *cluster_size,
                   uint64_t *total_clusters, uint64_t *free_clusters);

typedef struct appntfs_attributes {
    uint64_t inode;
    int is_directory;
    int is_hidden;
    int is_read_only;
    uint32_t link_count;
    uint64_t size;
    uint64_t allocated_size;
    struct timespec birth_time;
    struct timespec modify_time;
    struct timespec change_time;
    struct timespec access_time;
} appntfs_attributes;

/// Return 0, or an errno.
int appntfs_getattr(appntfs_volume *volume, uint64_t inode, appntfs_attributes *out);
/// `name` is UTF-8 in NFC. ENOENT when absent.
int appntfs_lookup(appntfs_volume *volume, uint64_t directory, const char *name, uint64_t *inode);

/// Called once per visible entry, "." and ".." included. Return non-zero to stop.
typedef int (*appntfs_entry_callback)(void *context, const char *name, uint64_t inode, int is_directory);
int appntfs_readdir(appntfs_volume *volume, uint64_t directory, void *context, appntfs_entry_callback callback);

/// Bytes read (short at end of file), or a negated errno.
int64_t appntfs_read(appntfs_volume *volume, uint64_t inode, uint64_t offset, uint64_t length, void *buffer);

/// Bytes written, or a negated errno. Extends the file when writing past its end.
int64_t appntfs_write(appntfs_volume *volume, uint64_t inode, uint64_t offset, uint64_t length, const void *buffer);
/// Sets the file's size, zero-filling when it grows.
int appntfs_truncate(appntfs_volume *volume, uint64_t inode, uint64_t size);
/// Any of the times may be NULL to leave it as it is.
int appntfs_set_times(appntfs_volume *volume, uint64_t inode, const struct timespec *birth,
                      const struct timespec *modify, const struct timespec *change,
                      const struct timespec *access);
int appntfs_set_hidden(appntfs_volume *volume, uint64_t inode, int hidden);

/// Creates an empty file or directory. EEXIST if the name is taken in any case.
int appntfs_create(appntfs_volume *volume, uint64_t directory, const char *name, int is_directory, uint64_t *inode);
/// Adds another name for a file (not a directory).
int appntfs_link(appntfs_volume *volume, uint64_t inode, uint64_t directory, const char *name);
/// Removes a name; the file goes once its last name does. ENOTEMPTY for a
/// directory with entries.
int appntfs_remove(appntfs_volume *volume, uint64_t directory, const char *name);
/// Moves a name, replacing what the destination held (a file, or an empty
/// directory when moving a directory). A change of case alone is a rename too.
int appntfs_rename(appntfs_volume *volume, uint64_t from_directory, const char *from_name,
                   uint64_t to_directory, const char *to_name);

#endif
