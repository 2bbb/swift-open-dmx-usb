#pragma once
#include <IOKit/serial/ioss.h>
#include <sys/ioctl.h>

// Swift cannot import the SDK's _IOW-based IOSSIOSPEED macro.
static inline int OpenDMXSetSpeed(int fd) {
    speed_t speed = 250000;
    return ioctl(fd, IOSSIOSPEED, &speed);
}
