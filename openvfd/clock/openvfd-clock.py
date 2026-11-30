#!/usr/bin/env python3
"""openvfd 数码管时钟：把当前时间写进 /dev/openvfd (struct vfd_display_data, 660 bytes).

mode = DISPLAY_MODE_CLOCK(1) -> HH:MM，中间冒号按秒闪烁。
"""
import ctypes
import os
import time

DEV = "/dev/openvfd"
MODE_CLOCK = 1


class TimeDate(ctypes.Structure):
    _fields_ = [
        ("seconds", ctypes.c_uint8),
        ("minutes", ctypes.c_uint8),
        ("hours", ctypes.c_uint8),
        ("day_of_week", ctypes.c_uint8),
        ("day", ctypes.c_uint8),
        ("month", ctypes.c_uint8),
        ("year", ctypes.c_uint16),
    ]


class TimeSecondary(ctypes.Structure):
    _fields_ = [("seconds", ctypes.c_uint8), ("minutes", ctypes.c_uint8),
                ("hours", ctypes.c_uint8), ("_reserved", ctypes.c_uint8)]


class ChannelData(ctypes.Structure):
    _fields_ = [("channel", ctypes.c_uint16), ("channel_count", ctypes.c_uint16)]


class DisplayData(ctypes.Structure):
    _pack_ = 1
    _fields_ = [
        ("mode", ctypes.c_uint16),
        ("colon_on", ctypes.c_uint8),
        ("temperature", ctypes.c_uint8),
        ("time_date", TimeDate),
        ("time_secondary", TimeSecondary),
        ("channel_data", ChannelData),
        ("string_main", ctypes.c_char * 512),
        ("string_secondary", ctypes.c_char * 128),
    ]


assert ctypes.sizeof(DisplayData) == 660, ctypes.sizeof(DisplayData)


def frame(now):
    d = DisplayData()
    d.mode = MODE_CLOCK
    d.colon_on = 1 if now.tm_sec % 2 == 0 else 0
    d.time_date.hours = now.tm_hour
    d.time_date.minutes = now.tm_min
    d.time_date.seconds = now.tm_sec
    d.time_date.day = now.tm_mday
    d.time_date.month = now.tm_mon - 1
    d.time_date.year = now.tm_year
    d.time_date.day_of_week = (now.tm_wday + 1) % 7
    return bytes(d)


def main():
    fd = None
    last = None
    while True:
        now = time.localtime()
        if now.tm_sec != last:
            last = now.tm_sec
            try:
                if fd is None:
                    fd = os.open(DEV, os.O_WRONLY)
                os.write(fd, frame(now))
            except OSError:
                if fd is not None:
                    try:
                        os.close(fd)
                    except OSError:
                        pass
                    fd = None
                time.sleep(1)
                continue
        time.sleep(0.2)


if __name__ == "__main__":
    main()
