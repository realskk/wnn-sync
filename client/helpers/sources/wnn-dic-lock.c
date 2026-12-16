/* WnnSync modifications Copyright (C) 2026 realskk
 * SPDX-License-Identifier: GPL-2.0-or-later
 */
/* wnn-dic-lock: local cooperative lock only; no Wnn/library/network calls. */
#define _DEFAULT_SOURCE 1
#include <sys/types.h>
#include <sys/stat.h>
#include <sys/file.h>
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static int group_member(gid_t gid)
{
    int count, i, found = 0;
    gid_t *groups;
    if (gid == getegid()) return 1;
    count = getgroups(0, NULL);
    if (count < 0) return 0;
    groups = calloc((size_t)count + 1, sizeof(*groups));
    if (groups == NULL) return 0;
    count = getgroups(count, groups);
    for (i = 0; i < count; ++i) if (groups[i] == gid) found = 1;
    free(groups);
    return found;
}

static int valid(const struct stat *st)
{
    mode_t mode = st->st_mode & 07777;
    if (!S_ISREG(st->st_mode) || st->st_nlink != 1) return 0;
    if (mode == 0600) return st->st_uid == geteuid();
    if (mode == 0660) return st->st_uid == geteuid() || group_member(st->st_gid);
    return 0;
}

static int check(int fd, const char *path)
{
    struct stat opened, named;
    return fstat(fd, &opened) == 0 && lstat(path, &named) == 0
        && valid(&opened) && valid(&named)
        && opened.st_dev == named.st_dev && opened.st_ino == named.st_ino;
}

static int reply(const char *line)
{
    return puts(line) != EOF && fflush(stdout) == 0;
}

/* A fixed inode contains either nothing (legacy clear) or C/B + UUID + LF.
 * Invalid or torn data always blocks application.  Never truncate to clear. */
static int uuid_valid(const char *s)
{
    int i;
    if (strlen(s) != 36 || s[14] != '4' || strchr("89ab", s[19]) == NULL) return 0;
    for (i = 0; i < 36; ++i) {
        if (i == 8 || i == 13 || i == 18 || i == 23) {
            if (s[i] != '-') return 0;
        } else if (!((s[i] >= '0' && s[i] <= '9') || (s[i] >= 'a' && s[i] <= 'f'))) return 0;
    }
    return 1;
}

static int gate_read(int fd, char *record)
{
    ssize_t n;
    struct stat st;
    if (fstat(fd, &st) != 0 || (st.st_size != 0 && st.st_size != 38)) return -1;
    if (st.st_size == 0) { record[0] = '\0'; return 0; }
    n = pread(fd, record, 38, 0);
    if (n != 38 || (record[0] != 'B' && record[0] != 'C') || record[37] != '\n') return -1;
    record[37] = '\0';
    if (!uuid_valid(record + 1)) return -1;
    return record[0] == 'B' ? 1 : 0;
}

static int gate_command(int fd, const char *command)
{
    char record[39], token[37], output[96];
    int blocked = gate_read(fd, record);
    if (blocked < 0) return 0;
    if (strcmp(command, "STATUS\n") == 0) {
        if (blocked) {
            snprintf(output, sizeof(output), "WNN-GATE 1 BLOCKED %s", record + 1);
            return reply(output);
        }
        return reply("WNN-GATE 1 CLEAR");
    }
    if ((strncmp(command, "BEGIN ", 6) != 0 && strncmp(command, "END ", 4) != 0)) return 0;
    {
        int begin = strncmp(command, "BEGIN ", 6) == 0;
        const char *argument = command + (begin ? 6 : 4);
        if (strlen(argument) != 37 || argument[36] != '\n') return 0;
        memcpy(token, argument, 36); token[36] = '\0';
        if (!uuid_valid(token)) return 0;
        if (begin) {
            if (blocked) return 0;
            snprintf(record, sizeof(record), "B%s\n", token);
            if (pwrite(fd, record, 38, 0) != 38 || fsync(fd) != 0) return 0;
            return reply("WNN-GATE 1 BLOCKED");
        }
        if (!record[0] || strcmp(token, record + 1) != 0) return 0;
        /* Setting only this byte preserves the token on a partial/failed clear. */
        if (pwrite(fd, "C", 1, 0) != 1 || fsync(fd) != 0) return 0;
        return reply("WNN-GATE 1 CLEARED");
    }
}

int main(int argc, char **argv)
{
    int fd, code = 0;
    char command[64];
    if (argc != 2 || argv[1][0] != '/') {
        fputs("usage: wnn-dic-lock /absolute/precreated/target.lock\n", stderr);
        return 2;
    }
    fd = open(argv[1], O_RDWR | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK);
    if (fd < 0 || !check(fd, argv[1])) {
        fputs("lock file must already exist with trusted owner/group and mode 0600/0660\n", stderr);
        if (fd >= 0) close(fd);
        return 2;
    }
    if (flock(fd, LOCK_EX | LOCK_NB) < 0) {
        code = (errno == EWOULDBLOCK || errno == EAGAIN) ? 1 : 2;
        fputs(code == 1 ? "lock busy\n" : "lock acquisition failed\n", stderr);
        close(fd);
        return code;
    }
    if (!check(fd, argv[1]) || !reply("WNN-LOCK 1 ACQUIRED")) {
        close(fd);
        return 2;
    }
    while (fgets(command, sizeof(command), stdin) != NULL) {
        if (!check(fd, argv[1])) {
            fputs("lock file identity or permissions changed\n", stderr);
            code = 2;
            break;
        }
        if (strcmp(command, "CHECK\n") == 0) {
            if (!reply("WNN-LOCK 1 HELD")) { code = 2; break; }
        } else if (strcmp(command, "RELEASE\n") == 0) {
            close(fd);
            return reply("WNN-LOCK 1 RELEASED") ? 0 : 2;
        } else if (strncmp(command, "STATUS", 6) == 0 || strncmp(command, "BEGIN ", 6) == 0
                   || strncmp(command, "END ", 4) == 0) {
            if (!gate_command(fd, command)) {
                fputs("gate corrupt, blocked or token mismatch\n", stderr); code = 2; break;
            }
        } else {
            fputs("invalid lock protocol command\n", stderr);
            code = 2;
            break;
        }
    }
    if (ferror(stdin)) code = 2;
    close(fd); /* EOF/owner exit releases the lock; no elapsed-time takeover. */
    return code;
}
