#define _GNU_SOURCE
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <signal.h>
#include <sys/syscall.h>
#include <unistd.h>

/* The preload belongs only to the isolated lab; production has no pause API. */
int fsync(int fd) {
    int result = syscall(SYS_fsync, fd);
    const char *directory = getenv("STRICT_WORK_LAB");
    if (result || !directory) return result;
    char descriptor[64], path[512], control[1024], event[1024];
    snprintf(descriptor, sizeof descriptor, "/proc/self/fd/%d", fd);
    ssize_t length = readlink(descriptor, path, sizeof path - 1);
    if (length < 0) return result;
    path[length] = 0;
    if (strcmp(path, "/var/lib/rainclash-helper/1000/recovery-state")) return result;
    snprintf(control, sizeof control, "%s/pause-control", directory);
    FILE *input = fopen(control, "r");
    if (!input) return result;
    unsigned long long generation;
    char phase[32];
    int valid = fscanf(input, "%llu %31s", &generation, phase);
    fclose(input);
    if (valid != 2) return result;
    const size_t slot = (2 << 20) + 96;
    uint64_t sequence = 0, body_length = 0;
    off_t offset = 0;
    for (int index = 0; index < 2; index++) {
        unsigned char header[96];
        if (pread(fd, header, sizeof header, index * slot) != sizeof header) return result;
        uint64_t next, state, count;
        memcpy(&next, header + 8, 8);
        memcpy(&state, header + 16, 8);
        memcpy(&count, header + 24, 8);
        if (state == 2 && next > sequence && count < 2 << 20) {
            sequence = next;
            offset = index * slot + 96;
            body_length = count;
        }
    }
    if (!sequence) return result;
    char *body = calloc(body_length + 1, 1);
    if (!body) return result;
    if (pread(fd, body, body_length, offset) != (ssize_t)body_length) {
        free(body);
        return result;
    }
    char expected_generation[64], expected_phase[64];
    snprintf(expected_generation, sizeof expected_generation, "\"generation\":%llu,", generation);
    snprintf(expected_phase, sizeof expected_phase, "\"phase\":\"%s\"", phase);
    int matches = strstr(body, expected_generation) && strstr(body, expected_phase);
    free(body);
    if (!matches) return result;
    snprintf(event, sizeof event, "%s/pause-event", directory);
    int output = open(event, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0644);
    if (output < 0) return result;
    dprintf(output, "%llu %s\n", generation, phase);
    close(output);
    raise(SIGSTOP);
    return result;
}
