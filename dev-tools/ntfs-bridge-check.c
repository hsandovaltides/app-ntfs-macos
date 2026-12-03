// Drives AppNTFSFileSystem/NTFSBridge.c against an NTFS image file, with no
// FSKit involved — the check for the libntfs-3g half of the module.
// Run through dev-tools/check-ntfs-bridge.sh, which builds the image.
//
//   ntfs-bridge-check <image> list [dir]        read-only from here…
//   ntfs-bridge-check <image> cat <path>
//   ntfs-bridge-check <image> stat <path>        size, mtime, hidden
//   ntfs-bridge-check <image> check              fsck: would a read-write mount be accepted?
//   ntfs-bridge-check <image> repair             fsck -y: release a fast-startup cache
//   ntfs-bridge-check <image> put <path> <file>   …read-write from here
//   ntfs-bridge-check <image> mkdir <path>
//   ntfs-bridge-check <image> rm <path>
//   ntfs-bridge-check <image> mv <from> <to>
//   ntfs-bridge-check <image> ln <existing> <new>
//   ntfs-bridge-check <image> truncate <path> <size>
//   ntfs-bridge-check <image> touch <path> <epoch-seconds>
//   ntfs-bridge-check <image> hide <path>
//   ntfs-bridge-check <image> xattr-set <path> <name> <value> [create|replace]
//   ntfs-bridge-check <image> xattr-get <path> <name>      value to stdout
//   ntfs-bridge-check <image> xattr-rm <path> <name>
//   ntfs-bridge-check <image> xattr-list <path>            one name per line
//   ntfs-bridge-check <image> bench <megabytes> <chunk-bytes>   write then read a new file, timed
//
// Paths are relative to the root, components separated by "/".
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

#include "../AppNTFSFileSystem/NTFSBridge.h"

// A 4096-byte "sector", larger than NTFS's 512, so every libntfs-3g access
// that isn't 4K-aligned exercises the bridge's read-modify-write path.
#define BLOCK 4096

static int file_read(void *context, void *buffer, uint64_t offset, uint64_t length) {
    if (offset % BLOCK || length % BLOCK) return EINVAL;
    return pread(*(int *)context, buffer, length, (off_t)offset) == (ssize_t)length ? 0 : EIO;
}

static int file_write(void *context, const void *buffer, uint64_t offset, uint64_t length) {
    if (offset % BLOCK || length % BLOCK) return EINVAL;
    return pwrite(*(int *)context, buffer, length, (off_t)offset) == (ssize_t)length ? 0 : EIO;
}

static void print_xattr(void *context, const char *name) {
    (void)context;
    printf("%s\n", name);
}

static int print_entry(void *context, const char *name, uint64_t inode, int is_directory) {
    appntfs_volume *volume = context;
    if (strcmp(name, ".") == 0 || strcmp(name, "..") == 0) return 0;
    appntfs_attributes attributes;
    int error = appntfs_getattr(volume, inode, &attributes);
    printf("%s\t%s\t%llu\n", is_directory ? "d" : "f", name,
           error ? 0ULL : (unsigned long long)attributes.size);
    return 0;
}

/// Splits `path` into its directory's inode and the last component.
static int resolve_parent(appntfs_volume *volume, char *path, uint64_t *directory, char **name) {
    *directory = APPNTFS_ROOT_INODE;
    char *slash;
    while ((slash = strchr(path, '/')) != NULL) {
        *slash = 0;
        int error = appntfs_lookup(volume, *directory, path, directory);
        if (error) return error;
        path = slash + 1;
    }
    *name = path;
    return 0;
}

static int resolve(appntfs_volume *volume, const char *path, uint64_t *inode) {
    char copy[1024];
    snprintf(copy, sizeof(copy), "%s", path);
    uint64_t directory;
    char *name;
    int error = resolve_parent(volume, copy, &directory, &name);
    return error ? error : appntfs_lookup(volume, directory, name, inode);
}

static int put(appntfs_volume *volume, const char *path, const char *source) {
    char copy[1024];
    snprintf(copy, sizeof(copy), "%s", path);
    uint64_t directory, inode;
    char *name;
    int error = resolve_parent(volume, copy, &directory, &name);
    if (!error) error = appntfs_create(volume, directory, name, 0, &inode);
    FILE *in = error ? NULL : fopen(source, "rb");
    if (!error && in == NULL) error = errno;
    // Odd-sized chunks, so writes start and end mid-sector and mid-cluster.
    uint8_t buffer[7777];
    uint64_t offset = 0;
    size_t count;
    while (!error && (count = fread(buffer, 1, sizeof(buffer), in)) > 0) {
        int64_t done = appntfs_write(volume, inode, offset, count, buffer);
        if (done != (int64_t)count) error = done < 0 ? (int)-done : EIO;
        offset += count;
    }
    if (in) fclose(in);
    return error;
}

int main(int argc, char **argv) {
    if (argc < 3) {
        fprintf(stderr, "usage: see the comment at the top of %s\n", __FILE__);
        return 2;
    }
    const char *command = argv[2];
    const char *a = argc > 3 ? argv[3] : NULL, *b = argc > 4 ? argv[4] : NULL;
    const int read_only = !strcmp(command, "list") || !strcmp(command, "cat") || !strcmp(command, "stat");

    int fd = open(argv[1], O_RDWR);
    struct stat info;
    if (fd < 0 || fstat(fd, &info) != 0) {
        perror(argv[1]);
        return 1;
    }
    appntfs_backend backend = { &fd, BLOCK, (uint64_t)info.st_size / BLOCK * BLOCK, file_read, file_write };
    if (!strcmp(command, "check") || !strcmp(command, "repair")) {
        int result = command[0] == 'c' ? appntfs_check(&backend) : appntfs_repair(&backend);
        printf("%s\n", result ? strerror(result) : "clean");
        close(fd);
        return result ? 1 : 0;
    }
    int error = 0;
    appntfs_volume *volume = appntfs_mount(&backend, read_only, &error);
    if (volume == NULL) {
        fprintf(stderr, "mount: %s\n", strerror(error));
        return 1;
    }

    int status = 0;
    uint64_t inode = 0, directory;
    char copy[1024];
    char *name;
    appntfs_attributes attributes;
    if (!strcmp(command, "list")) {
        uint64_t cluster, total, free_clusters;
        appntfs_space(volume, &cluster, &total, &free_clusters);
        printf("label\t%s\t%llu/%llu\n", appntfs_label(volume),
               (unsigned long long)free_clusters, (unsigned long long)total);
        inode = APPNTFS_ROOT_INODE;
        if (a) status = resolve(volume, a, &inode);
        if (!status) status = appntfs_readdir(volume, inode, volume, print_entry);
    } else if (!strcmp(command, "cat") && a) {
        status = resolve(volume, a, &inode);
        if (status == 0) status = appntfs_getattr(volume, inode, &attributes);
        // Odd-sized chunks, so reads start and end mid-sector.
        uint8_t buffer[3001];
        for (uint64_t offset = 0; status == 0 && offset < attributes.size;) {
            int64_t done = appntfs_read(volume, inode, offset, sizeof(buffer), buffer);
            if (done <= 0) { status = done < 0 ? (int)-done : EIO; break; }
            fwrite(buffer, 1, (size_t)done, stdout);
            offset += (uint64_t)done;
        }
    } else if (!strcmp(command, "stat") && a) {
        status = resolve(volume, a, &inode);
        if (!status) status = appntfs_getattr(volume, inode, &attributes);
        if (!status) printf("%llu\t%ld\t%d\t%u\n", (unsigned long long)attributes.size,
                            (long)attributes.modify_time.tv_sec, attributes.is_hidden, attributes.link_count);
    } else if (!strcmp(command, "put") && b) {
        status = put(volume, a, b);
    } else if (!strcmp(command, "mkdir") && a) {
        snprintf(copy, sizeof(copy), "%s", a);
        status = resolve_parent(volume, copy, &directory, &name);
        if (!status) status = appntfs_create(volume, directory, name, 1, &inode);
    } else if (!strcmp(command, "rm") && a) {
        snprintf(copy, sizeof(copy), "%s", a);
        status = resolve_parent(volume, copy, &directory, &name);
        if (!status) status = appntfs_remove(volume, directory, name);
    } else if (!strcmp(command, "mv") && b) {
        char to[1024];
        uint64_t to_directory;
        char *to_name;
        snprintf(copy, sizeof(copy), "%s", a);
        snprintf(to, sizeof(to), "%s", b);
        status = resolve_parent(volume, copy, &directory, &name);
        if (!status) status = resolve_parent(volume, to, &to_directory, &to_name);
        if (!status) status = appntfs_rename(volume, directory, name, to_directory, to_name);
    } else if (!strcmp(command, "ln") && b) {
        status = resolve(volume, a, &inode);
        snprintf(copy, sizeof(copy), "%s", b);
        if (!status) status = resolve_parent(volume, copy, &directory, &name);
        if (!status) status = appntfs_link(volume, inode, directory, name);
    } else if (!strcmp(command, "truncate") && b) {
        status = resolve(volume, a, &inode);
        if (!status) status = appntfs_truncate(volume, inode, strtoull(b, NULL, 10));
    } else if (!strcmp(command, "touch") && b) {
        struct timespec time = { (time_t)strtoll(b, NULL, 10), 0 };
        status = resolve(volume, a, &inode);
        if (!status) status = appntfs_set_times(volume, inode, NULL, &time, NULL, NULL);
    } else if (!strcmp(command, "bench") && b) {
        const uint64_t total = strtoull(a, NULL, 10) << 20, chunk = strtoull(b, NULL, 10);
        uint8_t *buffer = malloc(chunk);
        arc4random_buf(buffer, chunk);
        status = appntfs_create(volume, APPNTFS_ROOT_INODE, "bench.bin", 0, &inode);
        struct timespec start, end;
        clock_gettime(CLOCK_MONOTONIC, &start);
        for (uint64_t offset = 0; !status && offset < total; offset += chunk) {
            if (appntfs_write(volume, inode, offset, chunk, buffer) != (int64_t)chunk) status = EIO;
        }
        clock_gettime(CLOCK_MONOTONIC, &end);
        double seconds = (end.tv_sec - start.tv_sec) + (end.tv_nsec - start.tv_nsec) / 1e9;
        if (!status) printf("write\t%llu\t%.1f MB/s\n", (unsigned long long)chunk, (total >> 20) / seconds);
        clock_gettime(CLOCK_MONOTONIC, &start);
        for (uint64_t offset = 0; !status && offset < total; offset += chunk) {
            if (appntfs_read(volume, inode, offset, chunk, buffer) != (int64_t)chunk) status = EIO;
        }
        clock_gettime(CLOCK_MONOTONIC, &end);
        seconds = (end.tv_sec - start.tv_sec) + (end.tv_nsec - start.tv_nsec) / 1e9;
        if (!status) printf("read\t%llu\t%.1f MB/s\n", (unsigned long long)chunk, (total >> 20) / seconds);
        free(buffer);
    } else if (!strcmp(command, "xattr-set") && b && argc > 5) {
        const char *policy = argc > 6 ? argv[6] : "";
        status = resolve(volume, a, &inode);
        if (!status) status = appntfs_xattr_set(volume, inode, b, argv[5], strlen(argv[5]),
                                                !strcmp(policy, "create") ? APPNTFS_XATTR_CREATE
                                                : !strcmp(policy, "replace") ? APPNTFS_XATTR_REPLACE
                                                : APPNTFS_XATTR_ALWAYS);
    } else if (!strcmp(command, "xattr-get") && b) {
        status = resolve(volume, a, &inode);
        int64_t length = status ? 0 : appntfs_xattr_get(volume, inode, b, NULL, 0);
        if (length < 0) status = (int)-length;
        char *value = status ? NULL : malloc((size_t)length + 1);
        if (value) {
            length = appntfs_xattr_get(volume, inode, b, value, (uint64_t)length);
            if (length < 0) status = (int)-length;
            else fwrite(value, 1, (size_t)length, stdout);
            free(value);
        }
    } else if (!strcmp(command, "xattr-rm") && b) {
        status = resolve(volume, a, &inode);
        if (!status) status = appntfs_xattr_remove(volume, inode, b);
    } else if (!strcmp(command, "xattr-list") && a) {
        status = resolve(volume, a, &inode);
        if (!status) status = appntfs_xattr_list(volume, inode, NULL, print_xattr);
    } else if (!strcmp(command, "hide") && a) {
        status = resolve(volume, a, &inode);
        if (!status) status = appntfs_set_hidden(volume, inode, 1);
    } else {
        status = EINVAL;
    }
    if (status) fprintf(stderr, "%s: %s\n", command, strerror(status));
    int unmount = appntfs_unmount(volume);
    if (unmount) fprintf(stderr, "unmount: %s\n", strerror(unmount));
    close(fd);
    return status || unmount ? 1 : 0;
}
