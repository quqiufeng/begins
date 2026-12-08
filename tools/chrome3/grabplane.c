// grabplane.c —— 抓当前 CRTC scanout 平面内容（DRM PRIME mmap），支持任意分辨率
// 用法: grabplane [card] [out.png|out.raw]
//   默认按扩展名决定：.raw 吐 BGRA/pitch 原始数据（排错用），其它一律直接写 PNG。
//
// 为什么自己拼 PNG 而不是吐 raw 让别人转：这条链上游的 shot.sh 原来拿 python3
// 逐行 zip 压缩（2560x1440 要循环 1440 行），下面又写着「本机 ffmpeg 没有 png 编码器」
// —— 那句话早过期了（125 上 ffmpeg 5.1.9 有 png/apng）。既然 grabplane 已经
// 握着整幅像素，就地编码最省事：一次 compress2，落盘即是可看的图。
//
// zlib 用 vendored 源码静态链（thirdparty/zlib），盒上只有 libz.so.1 没有 .so/.a，
// 静态链省得装包，二进制拿去谁都能跑。
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <fcntl.h>
#include <unistd.h>
#include <errno.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <stdint.h>
#include <drm/drm.h>
#include <drm/drm_mode.h>
#include <zlib.h>

static void be32(uint8_t *d, uint32_t v)
{
    d[0] = v >> 24; d[1] = v >> 16; d[2] = v >> 8; d[3] = v;
}

// 写一个 PNG chunk：len + type + data + crc(type+data)
static int chunk(FILE *f, const char *type, const uint8_t *data, size_t len)
{
    uint8_t hdr[8], tail[4];
    be32(hdr, (uint32_t)len);
    memcpy(hdr + 4, type, 4);

    uLong c = crc32(0L, Z_NULL, 0);
    c = crc32(c, (const Bytef *)type, 4);
    if (len) c = crc32(c, data, (uInt)len);
    be32(tail, (uint32_t)c);

    if (fwrite(hdr, 1, 8, f) != 8) return -1;
    if (len && fwrite(data, 1, len, f) != len) return -1;
    if (fwrite(tail, 1, 4, f) != 4) return -1;
    return 0;
}

// BGRA/pitch 布局 → PNG（RGB8，去掉 alpha）。pitch 是 fb 行距，可能 > w*4。
static int write_png(const char *out, const uint8_t *p, int w, int h, int pitch)
{
    size_t row = 1 + (size_t)w * 3;          // 首字节 filter=0（None）
    size_t rawsz = row * (size_t)h;
    uint8_t *raw = malloc(rawsz);
    if (!raw) { fprintf(stderr, "malloc(%zu) 失败\n", rawsz); return -1; }

    for (int y = 0; y < h; y++) {
        const uint8_t *s = p + (size_t)y * pitch;
        uint8_t *d = raw + (size_t)y * row;
        *d++ = 0;
        for (int x = 0; x < w; x++, s += 4) {
            *d++ = s[2];                      // R
            *d++ = s[1];                      // G
            *d++ = s[0];                      // B
        }
    }

    uLongf csz = compressBound(rawsz);
    uint8_t *cbuf = malloc(csz);
    if (!cbuf) { free(raw); fprintf(stderr, "malloc(%lu) 失败\n", (unsigned long)csz); return -1; }
    int zr = compress2(cbuf, &csz, raw, rawsz, 6);
    free(raw);
    if (zr != Z_OK) { free(cbuf); fprintf(stderr, "compress2 失败: %d\n", zr); return -1; }

    FILE *f = fopen(out, "wb");
    if (!f) { perror("fopen"); free(cbuf); return -1; }

    static const uint8_t sig[8] = { 0x89, 'P', 'N', 'G', '\r', '\n', 0x1a, '\n' };
    uint8_t ihdr[13];
    be32(ihdr, (uint32_t)w);
    be32(ihdr + 4, (uint32_t)h);
    ihdr[8] = 8;    // bit depth
    ihdr[9] = 2;    // color type 2 = truecolor RGB
    ihdr[10] = 0;   // compression
    ihdr[11] = 0;   // filter
    ihdr[12] = 0;   // interlace

    int ok = 0;
    if (fwrite(sig, 1, 8, f) != 8) ok = -1;
    if (!ok && chunk(f, "IHDR", ihdr, 13)) ok = -1;
    if (!ok && chunk(f, "IDAT", cbuf, csz)) ok = -1;
    if (!ok && chunk(f, "IEND", NULL, 0)) ok = -1;
    free(cbuf);
    if (fclose(f)) ok = -1;
    if (ok) { perror("fwrite"); return -1; }
    printf("已存 %s (PNG %dx%d, %lu B)\n", out, w, h, (unsigned long)csz);
    return 0;
}

int main(int argc, char **argv)
{
    const char *dev = argc > 1 ? argv[1] : "/dev/dri/card0";
    const char *out = argc > 2 ? argv[2] : "/tmp/plane.png";
    int fd = open(dev, O_RDWR | O_CLOEXEC);
    if (fd < 0) { perror("open"); return 1; }

    struct drm_mode_card_res res;
    memset(&res, 0, sizeof res);
    if (ioctl(fd, DRM_IOCTL_MODE_GETRESOURCES, &res)) { perror("getresources"); return 1; }
    uint32_t nc = res.count_crtcs;
    uint32_t *crtcs = calloc(nc ? nc : 1, sizeof(uint32_t));
    memset(&res, 0, sizeof res);
    res.crtc_id_ptr = (uint64_t)(uintptr_t)crtcs;
    res.count_crtcs = nc;   /* 入参=数组容量，出参=实际个数 */
    if (ioctl(fd, DRM_IOCTL_MODE_GETRESOURCES, &res)) { perror("getresources2"); return 1; }
    nc = res.count_crtcs;

    uint32_t fb_id = 0;
    for (uint32_t i = 0; i < nc; i++) {
        struct drm_mode_crtc c;
        memset(&c, 0, sizeof c);
        c.crtc_id = crtcs[i];
        if (ioctl(fd, DRM_IOCTL_MODE_GETCRTC, &c)) continue;
        if (c.mode_valid && c.fb_id) {
            printf("crtc=%u fb=%u %ux%u@%u\n", c.crtc_id, c.fb_id, c.mode.hdisplay, c.mode.vdisplay, c.mode.vrefresh);
            fb_id = c.fb_id;
            break;
        }
    }
    if (!fb_id) { fprintf(stderr, "没有活动 CRTC/fb\n"); return 1; }

    struct drm_mode_fb_cmd fb;
    memset(&fb, 0, sizeof fb);
    fb.fb_id = fb_id;
    if (ioctl(fd, DRM_IOCTL_MODE_GETFB, &fb)) { perror("getfb"); return 1; }
    printf("fb %ux%u pitch=%u bpp=%u handle=%u\n", fb.width, fb.height, fb.pitch, fb.bpp, fb.handle);

    struct drm_prime_handle ph;
    memset(&ph, 0, sizeof ph);
    ph.handle = fb.handle;
    ph.flags = DRM_CLOEXEC | DRM_RDWR;
    if (ioctl(fd, DRM_IOCTL_PRIME_HANDLE_TO_FD, &ph)) { perror("prime"); return 1; }

    size_t sz = (size_t)fb.pitch * fb.height;
    void *p = mmap(NULL, sz, PROT_READ, MAP_SHARED, ph.fd, 0);
    if (p == MAP_FAILED) {
        // 退回只读不带 RDWR 的导入
        perror("mmap");
        return 1;
    }

    // 出什么格式看扩展名：.raw 留一条排错退路（老脚本/老习惯还能用）
    const char *dot = strrchr(out, '.');
    if (dot && !strcmp(dot, ".raw")) {
        FILE *f = fopen(out, "wb");
        if (!f) { perror("fopen"); return 1; }
        if (fwrite(p, 1, sz, f) != sz) { perror("fwrite"); return 1; }
        fclose(f);
        printf("已存 %s (%zu B, BGRA raw)\n", out, sz);
        return 0;
    }
    return write_png(out, (const uint8_t *)p, (int)fb.width, (int)fb.height, (int)fb.pitch) ? 1 : 0;
}
