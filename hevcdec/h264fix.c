/* h264fix.c —— 见 h264fix.h 的说明。只碰 slice 头 3 bit，不解宏块数据。 */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "h264fix.h"

/* 一条 NAL 的 RBSP 上限：4K 单 slice 也就 1~2 MB，给 8 MB 兜底。
 * 超了就不碰这一条（原样拷贝），绝不因为缓冲区不够把码流写坏。 */
#define FX_RB_CAP (8u << 20)
#define FX_NAL_MAX (2u << 20)	/* 单条 NAL 超过 2MB 不解析（不可能是头） */

/* ---------------- 位读 ---------------- */

struct fxbr {
	const unsigned char *p;
	size_t nbits, pos;
	int over;
};

static unsigned fx_u(struct fxbr *b, int n)
{
	unsigned v = 0;

	while (n-- > 0) {
		size_t byte = b->pos >> 3;

		if (byte >= b->nbits) {
			b->over = 1;
			return v;
		}
		v = (v << 1) | ((b->p[byte] >> (7 - (b->pos & 7))) & 1);
		b->pos++;
	}
	return v;
}

static void fx_skip(struct fxbr *b, size_t n)
{
	b->pos += n;
	if (b->pos > b->nbits + 7)
		b->over = 1;
}

static unsigned fx_ue(struct fxbr *b)
{
	int lz = 0;

	while (fx_u(b, 1) == 0) {
		if (++lz > 31 || b->over)
			return 0;
	}
	if (!lz)
		return 0;
	return ((1u << lz) - 1) + fx_u(b, lz);
}

static int fx_se(struct fxbr *b)
{
	unsigned k = fx_ue(b);

	return (k & 1) ? (int)((k + 1) / 2) : -(int)(k / 2);
}

/* ---------------- SPS / PPS 缓存 ---------------- */

struct fx_sps {
	int ok;
	unsigned chroma;	/* chroma_format_idc，默认 1（4:2:0） */
	unsigned sep;		/* separate_colour_plane_flag */
	unsigned log2fn;	/* log2_max_frame_num_minus4 + 4 */
	unsigned poc_type;
	unsigned log2poc;	/* log2_max_pic_order_cnt_lsb_minus4 + 4 */
	unsigned dpoaz;		/* delta_pic_order_always_zero_flag */
	unsigned fmof;		/* frame_mbs_only_flag */
};

struct fx_pps {
	int ok;
	unsigned spsid, ecm, botf;
	unsigned l0, l1;	/* num_ref_idx_l*_default_active_minus1 */
	unsigned wp, wb;
	unsigned dfc;		/* deblocking_filter_control_present_flag */
	unsigned rpc;		/* redundant_pic_cnt_present_flag */
};

static struct fx_sps g_sps[32];
static struct fx_pps g_pps[256];

void h264fix_reset(void)
{
	memset(g_sps, 0, sizeof(g_sps));
	memset(g_pps, 0, sizeof(g_pps));
}

/* 缩放矩阵：nextScale==0 时保持 lastScale（规范 7.3.2.1.1.1） */
static void fx_skip_scaling_list(struct fxbr *b, int size)
{
	int last = 8, next = 8, j;

	for (j = 0; j < size && !b->over; j++) {
		if (next)
			next = (last + fx_se(b) + 256) % 256;
		if (next)
			last = next;
	}
}

static int fx_sps_parse(const unsigned char *d, size_t n)
{
	struct fxbr b = { d, n * 8, 0, 0 };
	struct fx_sps s;
	unsigned pid, prof;

	memset(&s, 0, sizeof(s));
	prof = fx_u(&b, 8);
	fx_u(&b, 8);			/* constraint_set 各 flag */
	fx_u(&b, 8);			/* level_idc */
	pid = fx_ue(&b);
	if (pid > 31 || b.over)
		return 0;
	s.chroma = 1;
	switch (prof) {
	case 100: case 110: case 122: case 244: case 44: case 83:
	case 86: case 118: case 128: case 138: case 139: case 134:
	case 135:
		s.chroma = fx_ue(&b);
		if (s.chroma > 3)
			return 0;
		if (s.chroma == 3)
			s.sep = fx_u(&b, 1);
		fx_ue(&b);		/* bit_depth_luma_minus8 */
		fx_ue(&b);		/* bit_depth_chroma_minus8 */
		fx_u(&b, 1);		/* qpprime_y_zero_transform_bypass */
		if (fx_u(&b, 1)) {	/* seq_scaling_matrix_present */
			int lists = (s.chroma != 3) ? 8 : 12, i;

			for (i = 0; i < lists && !b.over; i++)
				if (fx_u(&b, 1))
					fx_skip_scaling_list(&b, i < 6 ? 16 : 64);
		}
		break;
	default:
		break;
	}
	s.log2fn = fx_ue(&b) + 4;
	s.poc_type = fx_ue(&b);
	if (s.poc_type == 0) {
		s.log2poc = fx_ue(&b) + 4;
	} else if (s.poc_type == 1) {
		int i, k;

		s.dpoaz = fx_u(&b, 1);
		fx_se(&b);		/* offset_for_non_ref_pic */
		fx_se(&b);		/* offset_for_top_to_bottom_field */
		k = (int)fx_ue(&b);
		if (k > 255 || b.over)
			return 0;
		for (i = 0; i < k && !b.over; i++)
			fx_se(&b);
	} else if (s.poc_type != 2) {
		return 0;
	}
	fx_ue(&b);			/* max_num_ref_frames */
	fx_u(&b, 1);			/* gaps_in_frame_num_allowed */
	fx_ue(&b);			/* pic_width_in_mbs_minus1 */
	fx_ue(&b);			/* pic_height_in_map_units_minus1 */
	s.fmof = fx_u(&b, 1);		/* frame_mbs_only_flag */
	if (!s.fmof)
		fx_u(&b, 1);		/* mb_adaptive_frame_field_flag */
	fx_u(&b, 1);			/* direct_8x8_inference_flag */
	/* 再往后（frame_cropping / VUI）本模块一个都不用：slice 头里
	 * deblocking 之前没有任何字段依赖它们，读到这就够。 */
	if (b.over || s.log2fn > 16 || s.log2poc > 16)
		return 0;
	s.ok = 1;
	g_sps[pid] = s;
	return 1;
}

static int fx_pps_parse(const unsigned char *d, size_t n)
{
	struct fxbr b = { d, n * 8, 0, 0 };
	struct fx_pps p;
	unsigned pid, nsg;

	memset(&p, 0, sizeof(p));
	pid = fx_ue(&b);
	if (pid > 255 || b.over)
		return 0;
	p.spsid = fx_ue(&b);
	p.ecm = fx_u(&b, 1);		/* entropy_coding_mode */
	p.botf = fx_u(&b, 1);		/* bottom_field_pic_order_in_frame_present */
	nsg = fx_ue(&b);		/* num_slice_groups_minus1 */
	if (nsg) {
		unsigned type = fx_ue(&b), i;

		if (type == 0) {
			for (i = 0; i <= nsg && !b.over; i++)
				fx_ue(&b);
		} else if (type == 2) {
			for (i = 0; i <= nsg && !b.over; i++) {
				fx_ue(&b);
				fx_ue(&b);
			}
		} else if (type == 3 || type == 4 || type == 5) {
			fx_u(&b, 1);
			fx_ue(&b);
		} else if (type == 6) {
			unsigned nmu = fx_ue(&b) + 1;
			int bits = 0;
			unsigned v = nsg + 1;

			while (v > 1) {
				v >>= 1;
				bits++;
			}
			if (!bits)
				bits = 1;
			if (nmu > (1u << 20))
				return 0;
			for (i = 0; i < nmu && !b.over; i++)
				fx_u(&b, bits);
		} else {
			return 0;	/* 没实现的 map_type：放弃这条 PPS */
		}
	}
	p.l0 = fx_ue(&b);
	p.l1 = fx_ue(&b);
	p.wp = fx_u(&b, 1);		/* weighted_pred_flag */
	p.wb = fx_u(&b, 2);		/* weighted_bipred_idc */
	fx_se(&b);			/* pic_init_qp_minus26 */
	fx_se(&b);			/* pic_init_qs_minus26 */
	fx_se(&b);			/* chroma_qp_index_offset */
	p.dfc = fx_u(&b, 1);		/* deblocking_filter_control_present */
	fx_u(&b, 1);			/* constrained_intra_pred */
	p.rpc = fx_u(&b, 1);		/* redundant_pic_cnt_present */
	if (b.over || p.l0 > 31 || p.l1 > 31 || p.spsid > 31)
		return 0;
	p.ok = 1;
	g_pps[pid] = p;
	return 1;
}

/* ---------------- slice 头 → 去块参数位置 ----------------
 * 成功返回 1：*pos = disable_deblocking_filter_idc 的 ue(v) 起点（RBSP bit），
 * *idc = 它的值，*len = 码长。
 */
static int fx_slice_find(const unsigned char *d, size_t n, unsigned nri,
			 unsigned ntype, size_t *pos, unsigned *idc,
			 unsigned *len)
{
	struct fxbr b = { d, n * 8, 0, 0 };
	struct fx_pps *p;
	struct fx_sps *s;
	unsigned st, pid, field = 0, ln0, ln1;

	fx_ue(&b);			/* first_mb_in_slice */
	st = fx_ue(&b) % 5;
	pid = fx_ue(&b);
	if (b.over || pid > 255)
		return 0;
	p = &g_pps[pid];
	if (!p->ok || p->spsid > 31)
		return 0;
	s = &g_sps[p->spsid];
	if (!s->ok)
		return 0;

	if (s->sep)
		fx_u(&b, 2);		/* colour_plane_id */
	fx_skip(&b, s->log2fn);		/* frame_num */
	if (!s->fmof) {
		field = fx_u(&b, 1);
		if (field)
			fx_u(&b, 1);	/* bottom_field_flag */
	}
	if (ntype == 5)
		fx_ue(&b);		/* idr_pic_id */
	if (s->poc_type == 0) {
		fx_skip(&b, s->log2poc);
		if (p->botf && !field)
			fx_se(&b);	/* delta_pic_order_cnt_bottom */
	} else if (s->poc_type == 1 && !s->dpoaz) {
		fx_se(&b);
		if (p->botf && !field)
			fx_se(&b);
	}
	if (p->rpc)
		fx_ue(&b);		/* redundant_pic_cnt */
	if (st == 1)
		fx_u(&b, 1);		/* direct_spatial_mv_pred_flag */
	ln0 = p->l0 + 1;
	ln1 = p->l1 + 1;
	if (st == 0 || st == 1 || st == 3) {	/* P / B / SP */
		if (fx_u(&b, 1)) {	/* num_ref_idx_active_override_flag */
			ln0 = fx_ue(&b) + 1;
			if (st == 1)
				ln1 = fx_ue(&b) + 1;
		}
	}
	if (st != 2 && st != 4) {	/* ref_pic_list_modification（l0） */
		int guard = 0;

		if (fx_u(&b, 1))
			while (!b.over && ++guard < 4096) {
				unsigned m = fx_ue(&b);

				if (m == 3)
					break;
				fx_ue(&b);
			}
	}
	if (st == 1) {			/* 同上（l1） */
		int guard = 0;

		if (fx_u(&b, 1))
			while (!b.over && ++guard < 4096) {
				unsigned m = fx_ue(&b);

				if (m == 3)
					break;
				fx_ue(&b);
			}
	}
	if ((p->wp && (st == 0 || st == 3)) || (p->wb == 1 && st == 1)) {
		unsigned i;

		fx_se(&b);		/* luma_log2_weight_denom */
		if (s->chroma)
			fx_se(&b);	/* 色度的 log2_weight_denom */
		/* 每个参考帧各自一组 luma/chroma 标志，交错出现：
		 *   for i: luma_weight_l0_flag[i] (+2 se)
		 *          chroma_weight_l0_flag[i] (+4 se)
		 * 曾经按「一个 luma 标志管全部参考 + 之后再扫一遍 chroma 标志」
		 * 解析，多参考帧（num_ref_idx_l0_active_minus1>0）时会多读/少读
		 * 若干 bit，导致 disable_deblocking_filter_idc 位置算错、把 3 bit
		 * 改到别处 —— 码流被改坏，固件报 H.264 decoder fatal error，
		 * 屏上是每帧横条 + 会话反复 abort/REINIT（画面晃动）。
		 * 2026-12-07 复现：av/新妻优香 1080p Main（ln0=4）240 个 slice
		 * 本来全是 idc=0，旧代码却改了 15 字节。 */
		for (i = 0; i < ln0 && !b.over; i++) {
			if (fx_u(&b, 1)) {
				fx_se(&b);
				fx_se(&b);
			}
			if (s->chroma && fx_u(&b, 1)) {
				fx_se(&b);
				fx_se(&b);
				fx_se(&b);
				fx_se(&b);
			}
		}
		if (st == 1)
			for (i = 0; i < ln1 && !b.over; i++) {
				if (fx_u(&b, 1)) {
					fx_se(&b);
					fx_se(&b);
				}
				if (s->chroma && fx_u(&b, 1)) {
					fx_se(&b);
					fx_se(&b);
					fx_se(&b);
					fx_se(&b);
				}
			}
	}
	if (nri) {			/* dec_ref_pic_marking */
		if (ntype == 5) {
			fx_u(&b, 1);	/* no_output_of_prior_pics */
			fx_u(&b, 1);	/* long_term_reference_flag */
		} else {
			int guard = 0;

			if (fx_u(&b, 1))	/* adaptive_ref_pic_marking_mode */
				while (!b.over && ++guard < 4096) {
					unsigned m = fx_ue(&b);

					if (m == 0)
						break;
					if (m == 1 || m == 2 || m == 3 ||
					    m == 4 || m == 6)
						fx_ue(&b);
					else
						return 0;
				}
		}
	}
	if (p->ecm && st != 2 && st != 4)
		fx_ue(&b);		/* cabac_init_idc */
	fx_se(&b);			/* slice_qp_delta */
	if (st == 3 || st == 4) {	/* SP / SI */
		fx_u(&b, 1);
		fx_se(&b);
	}
	if (!p->dfc || b.over)
		return 0;
	*pos = b.pos;
	*idc = fx_ue(&b);
	*len = (unsigned)(b.pos - *pos);
	if (b.over || *len == 0 || *len > 16)
		return 0;
	return 1;
}

/* ---------------- RBSP 去/加防竞争 ---------------- */

static size_t fx_unescape(unsigned char *dst, size_t cap,
			  const unsigned char *src, size_t n)
{
	size_t i, o = 0;
	int z = 0;

	for (i = 0; i < n; i++) {
		unsigned char c = src[i];

		if (z >= 2 && c == 3) {
			z = 0;
			continue;
		}
		if (o >= cap)
			return 0;
		dst[o++] = c;
		z = c ? 0 : z + 1;
	}
	return o;
}

struct fxout {
	unsigned char *p;
	size_t o, cap;
	int over;
};

static void fx_emit(struct fxout *w, const unsigned char *d, size_t n)
{
	if (!n || w->over)
		return;
	if (w->o + n > w->cap) {
		w->over = 1;
		return;
	}
	memcpy(w->p + w->o, d, n);
	w->o += n;
}

/* RBSP → EBSP：00 00 后跟 00/01/02/03 要插一个 0x03 */
static void fx_escape(struct fxout *w, const unsigned char *rb, size_t n)
{
	size_t i;
	int z = 0;

	if (w->o + n + n / 2 + 8 > w->cap) {
		w->over = 1;
		return;
	}
	for (i = 0; i < n; i++) {
		unsigned char c = rb[i];

		if (z >= 2 && c <= 3) {
			w->p[w->o++] = 3;
			z = 0;
		}
		w->p[w->o++] = c;
		z = c ? 0 : z + 1;
	}
}

/* ---------------- 主入口 ---------------- */

static unsigned char *g_rb;		/* 解出来的 RBSP（全程复用） */

/* 一遍「只统计不改」的预扫：数这个 AU 里有多少个 slice、其中判定
 * disable_deblocking_filter_idc==1 的（且 ue 码长 3）有几个。
 *
 * 为什么必须先整帧统计再决定改不改：H.264 要求同一图像内所有 slice 的
 * disable_deblocking_filter_idc 一致，驱动/固件按首个 slice 建去块参数。
 * 这里只要有一部分 slice 判成 1、另一部分判成别的（典型是解析错位），
 * 改完就是"半帧开去块、半帧关去块" —— 屏上散点花块 + 画面晃动。
 * 2026-12-08 av/新妻优香 1080p Main：一帧 44 个 slice，只有 15 个被判成
 * idc==1，其余没改 → 就是这种半帧不一致，花屏。
 * 所以策略改成：整帧全员 idc==1 才动手，否则一个字节都不碰。
 */
static void fx_count(const unsigned char *src, size_t n,
		     unsigned *nsl, unsigned *nidc1)
{
	size_t i = 0;

	*nsl = 0;
	*nidc1 = 0;
	while (i + 3 <= n) {
		size_t sc, st, en, k, body, trail, rbn;
		unsigned type, nri;

		if (!(src[i] == 0 && src[i+1] == 0 && src[i+2] == 1)) {
			i++;
			continue;
		}
		sc = i;
		st = sc + 3;
		en = n;
		for (k = st; k + 2 < n; k++)
			if (src[k] == 0 && src[k+1] == 0 && src[k+2] == 1) {
				en = k;
				break;
			}
		i = en;
		if (sc + 4 >= en)
			continue;
		type = src[st] & 0x1f;
		nri = (src[st] >> 5) & 3;
		body = st + 1;
		trail = en;
		while (trail > body && src[trail-1] == 0)
			trail--;
		if (trail - body > FX_NAL_MAX)
			continue;
		if (type == 7) {
			rbn = fx_unescape(g_rb, FX_RB_CAP, src + body,
					  trail - body);
			if (rbn)
				fx_sps_parse(g_rb, rbn);
		} else if (type == 8) {
			rbn = fx_unescape(g_rb, FX_RB_CAP, src + body,
					  trail - body);
			if (rbn)
				fx_pps_parse(g_rb, rbn);
		} else if (type == 1 || type == 5) {
			size_t pos = 0;
			unsigned idc = 0, len = 0;

			rbn = fx_unescape(g_rb, FX_RB_CAP, src + body,
					  trail - body);
			if (!rbn)
				continue;
			(*nsl)++;
			if (fx_slice_find(g_rb, rbn, nri, type, &pos, &idc,
					  &len) && idc == 1 && len == 3)
				(*nidc1)++;
		}
	}
}

size_t h264fix_au(const unsigned char *src, size_t n,
		  unsigned char *dst, size_t cap,
		  int *changed, int *degraded)
{
	struct fxout w;
	size_t cur = 0, i = 0;

	if (changed)
		*changed = 0;
	if (degraded)
		*degraded = 0;
	if (!n || cap < n + 16 || dst == src) {	/* 用法不对：原样拷贝 */
		if (getenv("FXDBG"))
			printf("FXARG n=%zu cap=%zu same=%d\n", n, cap,
			       dst == src);
		if (dst != src && cap >= n)
			memcpy(dst, src, n);
		if (degraded)
			*degraded = 1;
		return n;
	}
	if (!g_rb) {
		g_rb = malloc(FX_RB_CAP);
		if (!g_rb) {
			if (degraded)
				*degraded = 1;
			memcpy(dst, src, n);
			return n;
		}
	}
	/* 整帧一致性门槛：全员 idc==1 才改，半个都不改（见 fx_count 注释） */
	{
		unsigned nsl = 0, nidc1 = 0;

		fx_count(src, n, &nsl, &nidc1);
		if (getenv("FXDBG"))
			printf("FXCNT n=%zu slice=%u idc1=%u\n", n, nsl, nidc1);
		if (!nsl || nsl != nidc1) {
			/* 一帧里判定不一致（或压根解析不出来）：原样放行，
			 * 绝不做"半帧开去块"那种必然花屏的改动 */
			memcpy(dst, src, n);
			return n;
		}
	}

	w.p = dst;
	w.o = 0;
	w.cap = cap;
	w.over = 0;

	while (i + 3 <= n) {
		size_t sc, st, en, k, body, trail, rbn;
		unsigned char hdr;
		unsigned type, nri;
		int patched = 0;

		if (!(src[i] == 0 && src[i+1] == 0 && src[i+2] == 1)) {
			i++;
			continue;
		}
		sc = i;
		st = sc + 3;
		en = n;
		for (k = st; k + 2 < n; k++)
			if (src[k] == 0 && src[k+1] == 0 && src[k+2] == 1) {
				en = k;
				break;
			}
		/* 起始码之前的零散字节（4 字节起始码多出来的那个 0、
		 * 或者流头的垃圾）原样搬过去 */
		if (cur < sc)
			fx_emit(&w, src + cur, sc - cur);
		cur = en;
		i = en;
		if (sc + 4 >= en) {	/* 空 NAL：只搬起始码 */
			fx_emit(&w, src + sc, en - sc);
			continue;
		}
		fx_emit(&w, src + sc, 3);	/* 起始码 */
		hdr = src[st];
		type = hdr & 0x1f;
		nri = (hdr >> 5) & 3;
		body = st + 1;
		trail = en;
		while (trail > body && src[trail-1] == 0)
			trail--;
		if ((type == 7 || type == 8 || type == 1 || type == 5) &&
		    trail - body <= FX_NAL_MAX) {
			rbn = fx_unescape(g_rb, FX_RB_CAP, src + body,
					  trail - body);
			if (!rbn) {
				fx_emit(&w, src + st, en - st);
				continue;
			}
			if (type == 7) {
				fx_sps_parse(g_rb, rbn);
			} else if (type == 8) {
				fx_pps_parse(g_rb, rbn);
			} else {
				size_t pos = 0;
				unsigned idc = 0, len = 0;

				if (fx_slice_find(g_rb, rbn, nri, type, &pos,
						  &idc, &len) &&
				    idc == 1 && len == 3 &&
				    (pos + 3) <= rbn * 8) {
					/* '010' → '111'：idc=0（开去块）
					 * + alpha=0 + beta=0（默认强度）。
					 * 3 bit 可能跨字节，逐 bit 置位。 */
					size_t t;
					size_t p2 = 0;
					unsigned i2 = 0, l2 = 0;

					for (t = 0; t < 3; t++)
						g_rb[(pos + t) >> 3] |=
							(unsigned char)(1u << (7 - ((pos + t) & 7)));
					/* 改完必须自证：重新解析应当正好是
					 * idc=0 的单 bit ue，否则退回不认改 */
					if (fx_slice_find(g_rb, rbn, nri, type, &p2,
							  &i2, &l2) &&
					    i2 == 0 && l2 == 1 && p2 == pos)
						patched = 1;
					else {
						fx_unescape(g_rb, FX_RB_CAP,
							    src + body,
							    trail - body);
					}
				}
			}
			fx_emit(&w, src + st, 1);	/* NAL 头字节 */
			if (patched) {
				fx_escape(&w, g_rb, rbn);
				fx_emit(&w, src + trail, en - trail);
				if (changed)
					*changed = 1;
			} else {
				fx_emit(&w, src + body, en - body);
			}
		} else {
			fx_emit(&w, src + st, en - st);
		}
	}
	if (cur < n)
		fx_emit(&w, src + cur, n - cur);
	if (w.over) {			/* 兜底：整段退回原样 */
		if (getenv("FXDBG"))
			printf("FXOVER n=%zu cap=%zu o=%zu\n", n, cap, w.o);
		if (degraded)
			*degraded = 1;
		memcpy(dst, src, n);
		if (changed)
			*changed = 0;
		return n;
	}
	return w.o;
}
