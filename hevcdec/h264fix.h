/* h264fix —— meson-vdec H.264 "每 16 行最后 4 行被复制" 花屏的码流侧修正
 *
 * 触发条件（实测，125 / S905X3 sm1，7.2.12 内核 builtin meson-vdec）：
 * 图像里 disable_deblocking_filter_idc==1（编码端关了去块滤波）时，固件
 * 回写每个 16 行宏块带时只写前 12 行，最后 4 行留的是下一带同位置的内容
 * —— 屏上就是每 16 行一条横纹。软解、以及同一段码流重开去块后重编，
 * 都没有这个问题；只把 slice 头那 3 bit 改掉，条带立刻消失。
 *
 * 修正手段：把 disable_deblocking_filter_idc 的 ue(v) 从 '010'(=1, 关)
 * 改成 '111' —— 即 idc=0（去块启用）+ 紧跟的 alpha/beta 两个 se(v)=0
 * （默认滤波强度）。**位长完全不变**，后面的宏块数据一个 bit 都不动，
 * 所以不需要知道 slice 数据有多长，也不会影响 AU 切分和参考帧。
 *
 * 只处理 H.264；HEVC 侧固件没有这个毛病，别喂进来。
 */
#ifndef H264FIX_H
#define H264FIX_H

#include <stddef.h>

/* 扫一遍 AU（annexb，含 3/4 字节起始码），把需要改的 slice 头改掉。
 *
 * src 与 dst 必须是两块不同的内存（dst 要留出多几个字节的余量做防竞争
 * 插入，cap >= n + 16）。返回值 = 写进 dst 的字节数，正常等于 n，
 * 只有 slice 头改写后多出 0x03 时会大几个字节。
 *
 * *changed  = 1 表示至少改了一个 slice 头（= 这帧原本关着去块）。
 * *degraded = 1 表示没把握（缓冲区不够 / 解析不了），此时 dst 里是 src
 *             的原样拷贝，调用方照旧拿它去解码即可。
 *
 * dst 与 src 的全部差别只有：slice 头那 3 bit，以及由此可能多出的防竞争
 * 0x03；其余字节逐位相同，AU 边界、长度、参考帧结构都不变。
 */
size_t h264fix_au(const unsigned char *src, size_t n,
		  unsigned char *dst, size_t cap,
		  int *changed, int *degraded);

/* 清掉缓存的 SPS/PPS（换片源/换码流参数时调） */
void h264fix_reset(void);

#endif
