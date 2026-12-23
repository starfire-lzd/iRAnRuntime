// SPDX-License-Identifier: GPL-3.0-or-later
// Verifies the CarPlay audio host path by running with the real audiomxd identity
// (/usr/libexec/audiomxd) and streaming a short PCM test tone through /dev/idroid-audio.
#include <errno.h>
#include <fcntl.h>
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

struct AudioHeader {
    uint32_t magic;
    uint32_t sample_rate;
    uint32_t channels;
    uint32_t bits;
};

int main(void) {
    int fd = open("/dev/idroid-audio", O_WRONLY);
    if (fd < 0) {
        fprintf(stderr, "[AudioProbe] open failed errno=%d\n", errno);
        int log = open("/private/var/tmp/audio-probe.log", O_WRONLY | O_CREAT | O_APPEND, 0644);
        char msg[128];
        int n = snprintf(msg, sizeof msg, "[AudioProbe] open failed errno=%d\n", errno);
        if (log >= 0) { write(log, msg, (size_t)n); close(log); }
        return 1;
    }
    struct AudioHeader header = {0x55414449u, 48000u, 1u, 16u};
    if (write(fd, &header, sizeof header) != (ssize_t)sizeof header) {
        fprintf(stderr, "[AudioProbe] header write failed errno=%d\n", errno);
        close(fd);
        return 1;
    }
    int16_t samples[1024];
    const double rate = 48000.0;
    for (int block = 0; block < 220; block++) {
        for (int i = 0; i < 1024; i++) {
            double t = (block * 1024 + i) / rate;
            samples[i] = (int16_t)(sin(2.0 * 3.141592653589793 * 440.0 * t) * 6000.0);
        }
        if (write(fd, samples, sizeof samples) != (ssize_t)sizeof samples) {
            fprintf(stderr, "[AudioProbe] pcm write failed errno=%d\n", errno);
            close(fd);
            return 1;
        }
        usleep(20000);
    }
    fprintf(stderr, "[AudioProbe] wrote 220 blocks at 48000Hz mono 16bit\n");
    int log = open("/private/var/tmp/audio-probe.log", O_WRONLY | O_CREAT | O_APPEND, 0644);
    if (log >= 0) {
        const char *msg = "[AudioProbe] wrote 220 blocks at 48000Hz mono 16bit\n";
        write(log, msg, strlen(msg));
        close(log);
    }
    sleep(2);
    close(fd);
    return 0;
}
