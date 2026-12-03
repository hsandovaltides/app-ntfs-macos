// Random operations applied both to an NTFS image, through
// AppNTFSFileSystem/NTFSBridge.c, and to a mirror directory on the host file
// system. Each operation must succeed or fail on both sides alike; the script
// (dev-tools/check-ntfs-bridge.sh) then compares the two trees with ntfs-3g's
// own tools.
//
//   ntfs-bridge-fuzz <image> <mirror-dir> <operations>
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

#include "../AppNTFSFileSystem/NTFSBridge.h"

#define BLOCK 4096
#define MAX_PATHS 4096

static int file_read(void *context, void *buffer, uint64_t offset, uint64_t length) {
    return pread(*(int *)context, buffer, length, (off_t)offset) == (ssize_t)length ? 0 : EIO;
}

static int file_write(void *context, const void *buffer, uint64_t offset, uint64_t length) {
    return pwrite(*(int *)context, buffer, length, (off_t)offset) == (ssize_t)length ? 0 : EIO;
}

static appntfs_backend backend;
static appntfs_volume *volume;
static const char *mirror;
// Relative paths ("" is the root). A removed entry is dropped by moving the
// last one into its slot.
static char *files[MAX_PATHS], *dirs[MAX_PATHS];
static int file_count, dir_count;
static unsigned counter;
static long step;

static void die(const char *what, const char *path, int error) {
    fprintf(stderr, "FUZZ FAIL at step %ld: %s %s: %s\n", step, what, path, strerror(error));
    exit(1);
}

static void mount_volume(void) {
    int error = 0;
    volume = appntfs_mount(&backend, 0, &error);
    if (!volume) die("mount", "", error);
}

/// The directory holding `path`, and where its last component starts.
static int resolve(const char *path, uint64_t *directory, const char **name) {
    char copy[1024];
    snprintf(copy, sizeof(copy), "%s", path);
    *directory = APPNTFS_ROOT_INODE;
    char *start = copy, *slash;
    while ((slash = strchr(start, '/')) != NULL) {
        *slash = 0;
        int error = appntfs_lookup(volume, *directory, start, directory);
        if (error) return error;
        start = slash + 1;
    }
    *name = path + (start - copy);
    return 0;
}

static int inode_of(const char *path, uint64_t *inode) {
    uint64_t directory;
    const char *name;
    int error = resolve(path, &directory, &name);
    return error ? error : appntfs_lookup(volume, directory, name, inode);
}

/// The mirror's copy of `path`. Two buffers, so two can be live at once.
static const char *host(const char *path) {
    static char buffer[2][1200];
    static int which;
    which ^= 1;
    snprintf(buffer[which], sizeof(buffer[which]), "%s/%s", mirror, path);
    return buffer[which];
}

/// Both sides must agree on success; the errno may differ in wording.
static void agree(const char *what, const char *path, int bridge, int host_error) {
    if ((bridge == 0) != (host_error == 0)) {
        fprintf(stderr, "FUZZ FAIL at step %ld: %s %s: bridge %s, host %s\n", step, what, path,
                bridge ? strerror(bridge) : "ok", host_error ? strerror(host_error) : "ok");
        exit(1);
    }
}

static char *new_path(void) {
    const char *dir = dirs[arc4random_uniform(dir_count)];
    char path[1024];
    snprintf(path, sizeof(path), "%s%sn%u", dir, *dir ? "/" : "", counter++);
    return strdup(path);
}

static void drop(char **list, int *count, int index) {
    free(list[index]);
    list[index] = list[--*count];
}

static int is_within(const char *path, const char *dir) {
    size_t length = strlen(dir);
    return strncmp(path, dir, length) == 0 && (path[length] == '/' || path[length] == 0);
}

int main(int argc, char **argv) {
    if (argc != 4) {
        fprintf(stderr, "usage: %s <image> <mirror-dir> <operations>\n", argv[0]);
        return 2;
    }
    int fd = open(argv[1], O_RDWR);
    struct stat info;
    if (fd < 0 || fstat(fd, &info)) die("open", argv[1], errno);
    backend = (appntfs_backend){ &fd, BLOCK, (uint64_t)info.st_size / BLOCK * BLOCK, file_read, file_write };
    mirror = argv[2];
    const long operations = strtol(argv[3], NULL, 10);
    dirs[dir_count++] = strdup("");
    mount_volume();

    static uint8_t data[300000];
    for (step = 0; step < operations; step++) {
        uint32_t op = arc4random_uniform(100);
        uint64_t inode, directory;
        const char *name;
        if (op < 20 && file_count < MAX_PATHS) {                     // create a file
            char *path = new_path();
            int error = resolve(path, &directory, &name);
            if (!error) error = appntfs_create(volume, directory, name, 0, &inode);
            int host_fd = open(host(path), O_CREAT | O_EXCL | O_WRONLY, 0644);
            agree("create", path, error, host_fd < 0 ? errno : 0);
            if (host_fd >= 0) close(host_fd);
            files[file_count++] = path;
        } else if (op < 45 && file_count) {                          // write, often past the end
            const char *path = files[arc4random_uniform(file_count)];
            struct stat st;
            if (stat(host(path), &st)) die("stat", path, errno);
            uint64_t offset = arc4random_uniform((uint32_t)st.st_size + 70000);
            uint32_t length = 1 + arc4random_uniform(sizeof(data) - 1);
            arc4random_buf(data, length);
            int error = inode_of(path, &inode);
            if (!error) {
                int64_t done = appntfs_write(volume, inode, offset, length, data);
                error = done == length ? 0 : done < 0 ? (int)-done : EIO;
            }
            int host_fd = open(host(path), O_WRONLY);
            ssize_t host_done = host_fd < 0 ? -1 : pwrite(host_fd, data, length, (off_t)offset);
            int host_error = host_done == (ssize_t)length ? 0 : errno ? errno : EIO;
            if (host_fd >= 0) close(host_fd);
            agree("write", path, error, host_error);
        } else if (op < 55 && file_count) {                          // truncate
            const char *path = files[arc4random_uniform(file_count)];
            uint64_t size = arc4random_uniform(400000);
            int error = inode_of(path, &inode);
            if (!error) error = appntfs_truncate(volume, inode, size);
            agree("truncate", path, error, truncate(host(path), (off_t)size) ? errno : 0);
        } else if (op < 68 && file_count) {                          // rename, sometimes over a file
            int index = arc4random_uniform(file_count);
            int target = file_count > 1 && arc4random_uniform(3) == 0 ? (int)arc4random_uniform(file_count) : -1;
            char *to = target >= 0 ? strdup(files[target]) : new_path();
            const char *to_name;
            uint64_t to_directory;
            int error = resolve(files[index], &directory, &name);
            if (!error) error = resolve(to, &to_directory, &to_name);
            if (!error) error = appntfs_rename(volume, directory, name, to_directory, to_name);
            agree("rename", files[index], error, rename(host(files[index]), host(to)) ? errno : 0);
            if (target == index) {
                free(to);
            } else {
                free(files[index]);
                files[index] = to;
                if (target >= 0) drop(files, &file_count, target);
            }
        } else if (op < 78 && file_count) {                          // remove a file
            int index = arc4random_uniform(file_count);
            int error = resolve(files[index], &directory, &name);
            if (!error) error = appntfs_remove(volume, directory, name);
            agree("remove", files[index], error, unlink(host(files[index])) ? errno : 0);
            drop(files, &file_count, index);
        } else if (op < 88 && dir_count < MAX_PATHS) {               // mkdir
            char *path = new_path();
            int error = resolve(path, &directory, &name);
            if (!error) error = appntfs_create(volume, directory, name, 1, &inode);
            agree("mkdir", path, error, mkdir(host(path), 0755) ? errno : 0);
            dirs[dir_count++] = path;
        } else if (op < 93 && dir_count > 1) {                       // rmdir, often not empty
            int index = 1 + arc4random_uniform(dir_count - 1);
            int error = resolve(dirs[index], &directory, &name);
            if (!error) error = appntfs_remove(volume, directory, name);
            int host_error = rmdir(host(dirs[index])) ? errno : 0;
            agree("rmdir", dirs[index], error, host_error);
            if (!host_error) drop(dirs, &dir_count, index);
        } else if (op < 97 && dir_count > 1) {                       // move a directory, maybe into itself
            int index = 1 + arc4random_uniform(dir_count - 1);
            char *to = new_path();
            char from[1024];
            snprintf(from, sizeof(from), "%s", dirs[index]);
            const char *to_name;
            uint64_t to_directory;
            int error = resolve(from, &directory, &name);
            if (!error) error = resolve(to, &to_directory, &to_name);
            if (!error) error = appntfs_rename(volume, directory, name, to_directory, to_name);
            int host_error = rename(host(from), host(to)) ? errno : 0;
            agree("move dir", from, error, host_error);
            if (!host_error) {
                size_t length = strlen(from);
                char **lists[] = { files, dirs };
                int counts[] = { file_count, dir_count };
                for (int l = 0; l < 2; l++) {
                    for (int i = 0; i < counts[l]; i++) {
                        if (!is_within(lists[l][i], from)) continue;
                        char moved[1024];
                        snprintf(moved, sizeof(moved), "%s%s", to, lists[l][i] + length);
                        free(lists[l][i]);
                        lists[l][i] = strdup(moved);
                    }
                }
            }
            free(to);
        } else {                                                     // remount
            int error = appntfs_unmount(volume);
            if (error) die("unmount", "", error);
            mount_volume();
        }
    }
    int error = appntfs_unmount(volume);
    if (error) die("unmount", "", error);
    printf("%d files, %d directories\n", file_count, dir_count);
    return 0;
}
