/* glout.c —— HDR10 → SDR 色调映射上屏（EGL+GBM+KMS，panfrost GLES3，零拷贝）
 *
 * 为什么不用 CPU：meson vdec 采集缓冲是 Normal-NC 映射，CPU 逐像素实测 4K 一帧
 * ~800ms（~11MB/s）；meson DRM 也没有 GAMMA_LUT/CTM（gamma 只在 DSI 通路），
 * 显示器 BenQ PD2500Q 不吃 HDR。所以走 GPU：NV12 dmabuf 直接当纹理，
 * 片元着色器里 PQ → 亮度压缩 → BT.2020→709 → 编码，画到 GBM surface 再翻页。
 *
 * 测试卡： ./glplay -t [宽 高]      TM=0 看未映射的对比
 * 给 v4l2hevc.c 用： glout_init() / glout_frame()
 */
#define _GNU_SOURCE
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include <unistd.h>
#include <fcntl.h>
#include <errno.h>
#include <math.h>
#include <poll.h>
#include <sys/mman.h>
#include <sys/ioctl.h>
#include <time.h>
#include <xf86drm.h>
#include <xf86drmMode.h>
#include <drm_fourcc.h>
#include <gbm.h>
#include <EGL/egl.h>
#include <EGL/eglext.h>
#include <GLES3/gl3.h>
#include <drm/drm_mode.h>
#include "perfstat.h"
#include "osd.h"
#include "vout_mode.h"	/* 输出模式的唯一策略：probe + negotiate（和 DRM 平面路径共用） */
typedef void (*pfn_image_tex)(GLenum, void *);
int glout_frame(int fd_y, int fd_c, unsigned w, unsigned h,
		unsigned ypitch, unsigned cpitch);

static double now_s(void)
{
	struct timespec t;

	clock_gettime(CLOCK_MONOTONIC, &t);
	return t.tv_sec + t.tv_nsec / 1e9;
}


static void gdie(const char *m)
{
	printf("GLOUT: %s: %s\n", m, strerror(errno));
	exit(1);
}

#define TM_CLIP 0
#define TM_CURVE 1
#define TM_REINHARD 2
#define TM_HABLE 3

static struct {
	int curve, on, gain;
	int tf;			/* HC_TF_*：VUI 传递函数，决定码值→线性光用哪条 EOTF */
	double src_peak, target, sat, knee;
} tp;

/* 色彩数学统一在 hdrcolor.inc（v4l2hevc.c 的软映射吃同一份文本） */
#include "hdrcolor.inc"
/* 内容峰值同样来自码流 SEI；gl-selftest 单独链接时靠里面的弱定义兜住 */
#include "csig.h"

/* 老名字，保持调用点不变 */
#define pq_eotf hc_pq_eotf
#define pq_oetf hc_pq_oetf
#define curve_hable hc_hable

static struct hdrcolor tp_hc(void)
{
	struct hdrcolor c;

	c.on = tp.on;
	c.curve = tp.curve;		/* TM_* 与 HC_* 数值一致 */
	c.src_peak = tp.src_peak;
	c.target = tp.target;
	/* sat 必须进 LUT：和软映射（hc_chroma709 的 1+sat*(nout/n-1)）同一条规则，
	 * 色度增益插值，亮度 Y 守恒。以前这里写死 1.0、把 sat 留给片元的
	 * mix(vec3(lum),o,uSat)，结果暗饱和色被按亮度压暗（col_R 65→43、
	 * col_B 20→3），亮饱和色又给缺失通道灌能量（col_Y 255,255,0→253,253,24），
	 * 同一部片 RENDER=drm / RENDER=gl 颜色对不上。 */
	c.sat = tp.sat;
	c.knee = tp.knee;
	c.full = 0;
	c.enc = hc_enc_env();
	c.gain_mode = tp.gain;
	c.transfer = tp.tf;
	return c;
}

/* 着色器要的是 0..1 的 code，bt709_encode 在 glout 里一直无 16/219 偏移 */
#define bt709_encode hc_bt709_oetf

#define PDEG 11
#define MAXD 16
static float poly_c[MAXD + 1], poly_g[MAXD + 1];
static int poly_deg = PDEG;

static double poly_eval(const float *c, int deg, double x)
{
	double r = 0;
	int i;

	for (i = deg; i >= 0; i--) r = r * x + c[i];
	return r;
}

/* LUT 第 i 项对应的归一化亮度 n（着色器里用的是同一条公式） */
static double lut_n(int i)
{
	double n = ((double)i - 16.0) / 219.0;

	return n < 0 ? 0 : n > 1 ? 1 : n;
}

/* 最小二乘拟合 lut 的第 which 通道；返回最大绝对误差 */
static double fit_deg(const float *lut, int which, float *coef, int deg)
{
	double A[MAXD + 1][MAXD + 2];
	int n = 256, i, j, k, row;
	double err = 0;

	memset(A, 0, sizeof(A));
	for (i = 0; i < n; i++) {
		double x = lut_n(i);
		double y = lut[i * 4 + which];
		double p[MAXD + 1], pw = 1;

		for (j = 0; j <= deg; j++) { p[j] = pw; pw *= x; }
		for (j = 0; j <= deg; j++)
			for (k = 0; k <= deg; k++)
				A[j][k] += p[j] * p[k];
		for (j = 0; j <= deg; j++) A[j][deg + 1] += p[j] * y;
	}
	for (row = 0; row <= deg; row++) {	/* 高斯消元 */
		int piv = row;

		for (i = row + 1; i <= deg; i++)
			if (fabs(A[i][row]) > fabs(A[piv][row])) piv = i;
		if (piv != row)
			for (j = 0; j <= deg + 1; j++) {
				double t = A[row][j];
				A[row][j] = A[piv][j];
				A[piv][j] = t;
			}
		for (i = row + 1; i <= deg; i++) {
			double f = A[i][row] / A[row][row];

			for (j = row; j <= deg + 1; j++) A[i][j] -= f * A[row][j];
		}
	}
	for (i = 0; i <= deg; i++) coef[i] = 0;
	for (i = deg; i >= 0; i--) {
		double v = A[i][deg + 1];

		for (j = i + 1; j <= deg; j++) v -= A[i][j] * coef[j];
		coef[i] = (float)(v / A[i][i]);
	}
	for (i = 0; i < n; i++) {
		double x = lut_n(i);
		double d = fabs(poly_eval(coef, deg, x) - lut[i * 4 + which]);

		if (d > err) err = d;
	}
	return err;
}

static double fit_poly(const float *lut, int which, float *coef, int deg)
{
	return fit_deg(lut, which, coef, deg);
}

/* 256 项 RGBA32F：r = 输出码(0..1)，g = 色度增益 */
/* 这次 LUT 是按多少 nits 编的；SEI 后到时用来判断要不要重建 */
static double tp_peak_used;
static int tp_tf_used = -1;		/* 编表时的传递函数（VUI 可能后到） */
static int tp_bd_used = -1;		/* 编表时的位深（决定未标时开不开） */
static int tp_peak_env;		/* TM_SRC_PEAK 显式给了，就不跟 SEI */
static int tp_sat_env;		/* TM_SAT 显式给了，就不跟色域 */
static int tp_pri;		/* 编表时用的 colour_primaries */

static void build_lut(float *out)
{
	const char *e = getenv("TM");
	int i;

	tp.curve = TM_CURVE;
	if (getenv("TM_SRC_PEAK")) {
		tp.src_peak = atof(getenv("TM_SRC_PEAK"));
		tp_peak_env = 1;
	} else if (csig_peak() > 0.0) {
		tp.src_peak = csig_peak();	/* 码流里的 maxCLL */
	} else {
		tp.src_peak = 1000.0;		/* 兜底：后面 tm_peak_sync() 会补 */
	}
	tp.target = getenv("TM_TARGET") ? atof(getenv("TM_TARGET")) : 200.0;
	/* 和软映射同一条规则（hdrcolor.inc）：2020 源才压，709 源 1.0。
	 * GL 路径的 wide 一直是 0.90，这里保持不变，只补上“看色域”。 */
	if (getenv("TM_SAT")) {
		tp.sat = atof(getenv("TM_SAT"));
		tp_sat_env = 1;
	} else {
		tp.sat = hc_sat_from_primaries(g_cm.primaries, 0.90);
	}
	tp_pri = g_cm.primaries;
	tp.knee = getenv("TM_KNEE") ? atof(getenv("TM_KNEE")) : 0.7;
	tp.tf = g_cm.transfer;	/* 0=未标 → 见 hc_auto_on() */
	/* 开关必须和 v4l2hevc.c 的 tm_build() 用同一杆秤。这里原来无条件
	 * tp.on = 1，于是同一部片：CPU 后端透传（对），GL 后端被当 PQ 压一遍
	 * （发白、高光削平、sat=0.90 去饱和）。 */
	{
		const char *hdr = getenv("HDR");
		int h1 = hdr && (!strcmp(hdr, "1") || !strcmp(hdr, "on"));
		int h0 = hdr && (!strcmp(hdr, "0") || !strcmp(hdr, "off"));

		if (e && (!strcmp(e, "0") || !strcmp(e, "off") || !strcmp(e, "no")))
			tp.on = 0;
		else if (e)
			tp.on = 1;	/* TM=1/clip/curve/... 显式要映射 */
		else if (h1)
			tp.on = 1;
		else if (h0)
			tp.on = 0;
		else
			/* 位深只是必要条件；还要宽色域/SEI 亮度元数据才算
			 * 未标 HDR（cm_hdr_by_meta，见 csig.h）。 */
			tp.on = hc_auto_on(tp.tf, g_cm.bit_depth) &&
				cm_hdr_by_meta();
	}
	if (e && !strcmp(e, "clip")) tp.curve = TM_CLIP;
	if (e && !strcmp(e, "reinhard")) tp.curve = TM_REINHARD;
	if (e && !strcmp(e, "hable")) tp.curve = TM_HABLE;
	tp.gain = (getenv("TM_GAIN") && (!strcmp(getenv("TM_GAIN"), "lin") ||
		  !strcmp(getenv("TM_GAIN"), "linear"))) ? HC_GAIN_LIN : HC_GAIN_CODE;
	if (tp.src_peak < tp.target) tp.src_peak = tp.target;
	if (tp.knee <= 0.05 || tp.knee >= 1.0) tp.knee = 0.7;
	/* 不映射时 sat 必须回到 1.0：未知色域算出来的 0.90 会进 LUT 的色度增益，
	 * 把 SDR 片凭空去饱和 10%。 */
	if (!tp.on) tp.sat = 1.0;

	{
		struct hdrcolor c = tp_hc();
		unsigned char lut[256];
		unsigned short gain[256];

		hc_build(&c, lut, gain);
		for (i = 0; i < 256; i++) {
			out[i * 4 + 0] = lut[i] / 255.0f;
			out[i * 4 + 1] = gain[i] / 1024.0f;
			out[i * 4 + 2] = 0.0f;
			out[i * 4 + 3] = 1.0f;
		}
	}
	{
		double e1 = fit_poly(out, 0, poly_c, poly_deg);
		double e2 = fit_poly(out, 1, poly_g, poly_deg);

		printf("GLOUT: poly 误差 code=%.4f gain=%.4f\n", e1, e2);
	}
	tp_peak_used = tp.src_peak;
	tp_tf_used = tp.tf;
	tp_bd_used = g_cm.bit_depth;
	printf("GLOUT: TM %s tf=%s curve=%d enc=%s peak=%.0f(%s) target=%.0f sat=%.2f knee=%.2f\n",
	       tp.on ? "on" : "off", hc_tf_name(tp.tf), tp.curve,
	       hc_enc_env() == HC_ENC_709 ? "bt709" : "bt1886", tp.src_peak,
	       tp_peak_env ? "env" : csig_peak() > 0.0 ? "sei" : "默认",
	       tp.target, tp.sat, tp.knee);
}


/* ---------- GL 着色器 ---------- */
static const char *VS =
	"#version 300 es\n"
	"layout(location=0) in vec2 aPos;\n"
	"uniform float uFlip;\n"
	"uniform float uTexU;\n"
	"out vec2 vUV;\n"
	"void main(){\n"
	"  vUV = vec2((aPos.x*0.5+0.5)*uTexU, 0.5-aPos.y*0.5);\n"
	"  gl_Position = vec4(aPos.x, aPos.y*uFlip, 0.0, 1.0);\n"
	"}\n";

/* pass2 专用：FBO 里的 tex_rgb 已经是 GL 下上顺序（pass1 的 VS 已经翻过一次），
 * 再套 VS 会翻第二次 → 画面上下颠倒。所以 pass2 用不翻的 UV。
 */
static const char *VS2 =
	"#version 300 es\n"
	"layout(location=0) in vec2 aPos;\n"
	"uniform float uFlip;\n"
	"out vec2 vUV;\n"
	"void main(){\n"
	"  vUV = aPos*0.5+0.5;\n"
	"  gl_Position = vec4(aPos.x, aPos.y*uFlip, 0.0, 1.0);\n"
	"}\n";

/* 旧版每像素两次 sin() 生成抖动噪声：Mali-G31 上 sin 是 4~8 周期的超
 * 周期指令，1080p 2M 像素就是 16 个周期/像素级别，实测占 pass1 的
 * 1/3 以上。抖动的目的只是打散 8bit 输出的色带，用一张 64x64 噪声贴图
 * （4KB）查表就够，NEAREST + REPEAT 命中纹理缓存几乎免费。
 */
static const char *FS_SIN =
	"#version 300 es\n"
	"precision highp float;\n"
	"uniform sampler2D uY, uC, uLut;\n"
	"uniform float uSat;\n"
	"uniform mat3 uGm;\n"
	"in vec2 vUV;\n"
	"out vec4 oCol;\n"
	"void main(){\n"
	"  float y8 = texture(uY, vUV).r * 255.0;\n"
	"  vec2  c8 = texture(uC, vUV).rg * 255.0;\n"
	"  vec2  l  = texture(uLut, vec2(y8/255.0, 0.5)).rg;\n"
	"  float yo = l.r * 255.0;\n"
	"  float gain = l.g;\n"
	"  float Y1 = (yo - 16.0) / 219.0;\n"
	"  float cb = (c8.x - 128.0) / 224.0 * gain;\n"
	"  float cr = (c8.y - 128.0) / 224.0 * gain;\n"
	"  vec3 rgb;\n"
	"  rgb.r = Y1 + 1.47460 * cr;\n"
	"  rgb.g = Y1 - 0.16455 * cb - 0.57135 * cr;\n"
	"  rgb.b = Y1 + 1.88140 * cb;\n"
	"  vec3 o = uGm * rgb;\n"
	"  o = clamp(o, 0.0, 1.0);\n"
	"  float lum = dot(o, vec3(0.2126, 0.7152, 0.0722));\n"
	"  o = mix(vec3(lum), o, uSat);\n"
	"  float d1 = fract(sin(dot(gl_FragCoord.xy, vec2(12.9898,78.233)))*43758.5453);\n"
	"  float d2 = fract(sin(dot(gl_FragCoord.yx+vec2(71.0,13.0), vec2(39.3467,11.1351)))*24634.6345);\n"
	"  o += (d1 + d2 - 1.0) / 255.0;\n"
	"  oCol = vec4(clamp(o, 0.0, 1.0), 1.0);\n"
	"}\n";

/* 默认着色器：和 FS_SIN 逐项等价，只有抖动改成查噪声贴图。 */
static const char *FS =
	"#version 300 es\n"
	"precision highp float;\n"
	"uniform sampler2D uY, uC, uLut, uNoise;\n"
	"uniform float uSat;\n"
	"uniform mat3 uGm;\n"
	"in vec2 vUV;\n"
	"out vec4 oCol;\n"
	"void main(){\n"
	"  float y8 = texture(uY, vUV).r * 255.0;\n"
	"  vec2  c8 = texture(uC, vUV).rg * 255.0;\n"
	"  vec2  l  = texture(uLut, vec2(y8/255.0, 0.5)).rg;\n"
	"  float Y1 = (l.r * 255.0 - 16.0) / 219.0;\n"
	"  float gain = l.g;\n"
	"  float cb = (c8.x - 128.0) / 224.0 * gain;\n"
	"  float cr = (c8.y - 128.0) / 224.0 * gain;\n"
	"  vec3 rgb = vec3(Y1 + 1.47460 * cr,\n"
	"                  Y1 - 0.16455 * cb - 0.57135 * cr,\n"
	"                  Y1 + 1.88140 * cb);\n"
	"  vec3 o = clamp(uGm * rgb, 0.0, 1.0);\n"
	"  float lum = dot(o, vec3(0.2126, 0.7152, 0.0722));\n"
	"  o = mix(vec3(lum), o, uSat);\n"
	"  o += (texture(uNoise, gl_FragCoord.xy * 0.0078125).r - 0.5) / 255.0;\n"
	"  oCol = vec4(clamp(o, 0.0, 1.0), 1.0);\n"
	"}\n";


/* 源色域→709 的 3x3 上到 uGm。系数本身在 hdrcolor.inc（hc_mat），和软映射
 * 是同一组数：以前这里手抄了九个数，P3 片要么走错矩阵要么全无。GLSL 的
 * mat3 构造按列主序收参数，所以上行主序时要转置一次。 */
static void gm_upload(GLuint prog)
{
	/* 不映射就当 709 直通：primaries=0 的兜底是"当 2020"，套在 SDR 片上
	 * 就是额外偏色（正是这次画质问题的第二个来源）。 */
	const double *m = hc_mat(tp.on ? tp_pri : HC_PRI_709);
	float c[9];
	int i, j;

	for (i = 0; i < 3; i++)
		for (j = 0; j < 3; j++)
			c[i * 3 + j] = (float)m[j * 3 + i];
	glUniformMatrix3fv(glGetUniformLocation(prog, "uGm"), 1, GL_FALSE, c);
}

static const char *FSV[18] = {NULL};
static void build_fsv(void)
{
	FSV[0] = FS;			/* 全功能 */
	FSV[1] = "#version 300 es\nprecision highp float;\n"
		"uniform sampler2D uY, uC, uLut;\nuniform float uSat;\nuniform mat3 uGm;\n"
		"in vec2 vUV;\nout vec4 oCol;\n"
		"void main(){ float y = texture(uY,vUV).r; oCol=vec4(y,y,y,1.0); }\n";
	FSV[2] = "#version 300 es\nprecision highp float;\n"
		"uniform sampler2D uY, uC, uLut;\nuniform float uSat;\nuniform mat3 uGm;\n"
		"in vec2 vUV;\nout vec4 oCol;\n"
		"void main(){ vec2 c=texture(uC,vUV).rg; float y=texture(uY,vUV).r;"
		" oCol=vec4(y,c,1.0); }\n";
	FSV[3] = "#version 300 es\nprecision highp float;\n"
		"uniform sampler2D uY, uC, uLut;\nuniform float uSat;\nuniform mat3 uGm;\n"
		"in vec2 vUV;\nout vec4 oCol;\n"
		"void main(){ vec2 c=texture(uC,vUV).rg; float y=texture(uY,vUV).r;"
		" vec2 l=texture(uLut,vec2(y,0.5)).rg; oCol=vec4(y,c.r,l.r,1.0); }\n";
	FSV[4] = "#version 300 es\nprecision highp float;\n"
		"uniform sampler2D uY, uC, uLut;\nuniform float uSat;\nuniform mat3 uGm;\n"
		"in vec2 vUV;\nout vec4 oCol;\n"
		"void main(){ vec2 c=texture(uC,vUV).rg; float y=texture(uY,vUV).r;"
		" float Y=dot(vec3(y,c),vec3(0.21,0.5,0.29));"
		" oCol=vec4(Y, Y*1.3, Y*0.7, 1.0); }\n";
	FSV[5] = "#version 300 es\nprecision highp float;\n"
		"uniform sampler2D uY, uC, uLut;\nuniform float uSat;\nuniform mat3 uGm;\n"
		"in vec2 vUV;\nout vec4 oCol;\n"
		"void main(){ vec2 c=texture(uC,vUV).rg; float y=texture(uY,vUV).r;"
		" vec2 l=texture(uLut,vec2(y,0.5)).rg;"
		" vec3 o=clamp(vec3(y,c)*(1.0+l.g*0.1),0.0,1.0);"
		" for(int i=0;i<8;i++) o=o*0.99+0.01*l.r; oCol=vec4(o,1.0); }\n";

	FSV[6] = "#version 300 es\nprecision highp float;\n"
		"uniform sampler2D uY, uC, uLut;\nuniform float uSat;\nuniform mat3 uGm;\n"
		"in vec2 vUV;\nout vec4 oCol;\n"
		"void main(){"
		" float y8 = texture(uY,vUV).r;"
		" vec2 c8 = texture(uC,vUV).rg*255.0;"
		" vec4 l = texture(uLut, vec2(y8, 0.5));"
		" float yo = l.r*255.0, gain = l.g*4.0;"
		" float Y1=(yo-16.0)/219.0;"
		" float cb=(c8.x-128.0)/224.0*gain, cr=(c8.y-128.0)/224.0*gain;"
		" vec3 rgb = vec3(Y1+1.4746*cr, Y1-0.1646*cb-0.5714*cr, Y1+1.8814*cb);"
		" vec3 o = uGm * rgb;"
		" o = clamp(o,0.0,1.0);"
		" float lum = dot(o, vec3(0.2126,0.7152,0.0722));"
		" o = mix(vec3(lum), o, uSat);"
		" o += (fract(sin(dot(gl_FragCoord.xy, vec2(12.9898,78.233)))*43758.5453)"
		"+fract(sin(dot(gl_FragCoord.yx+vec2(71.0,13.0), vec2(39.3467,11.1351)))*24634.6345)-1.0)/255.0;"
		" oCol = vec4(clamp(o,0.0,1.0),1.0); }\n";
	FSV[7] = "#version 300 es\nprecision highp float;\n"
		"uniform sampler2D uY, uC, uLut;\nuniform float uSat;\nuniform mat3 uGm;\n"
		"in vec2 vUV;\nout vec4 oCol;\n"
		"void main(){"
		" float y8 = texture(uY,vUV).r*255.0;"
		" vec2 c8 = texture(uC,vUV).rg*255.0;"
		" vec4 l = texelFetch(uLut, ivec2(int(y8+0.5),0), 0);"
		" float yo = l.r*255.0, gain = l.g;"
		" float Y1=(yo-16.0)/219.0;"
		" float cb=(c8.x-128.0)/224.0*gain, cr=(c8.y-128.0)/224.0*gain;"
		" vec3 rgb = vec3(Y1+1.4746*cr, Y1-0.1646*cb-0.5714*cr, Y1+1.8814*cb);"
		" vec3 o = uGm * rgb;"
		" o = clamp(o,0.0,1.0);"
		" float lum = dot(o, vec3(0.2126,0.7152,0.0722));"
		" o = mix(vec3(lum), o, uSat);"
		" o += (fract(sin(dot(gl_FragCoord.xy, vec2(12.9898,78.233)))*43758.5453)"
		"+fract(sin(dot(gl_FragCoord.yx+vec2(71.0,13.0), vec2(39.3467,11.1351)))*24634.6345)-1.0)/255.0;"
		" oCol = vec4(clamp(o,0.0,1.0),1.0); }\n";

	FSV[8] = "#version 300 es\nprecision highp float;\n"
		"uniform sampler2D uY, uC;\n"
		"uniform float uPc[8], uPg[8], uSat;\n"
		"uniform mat3 uGm;\n"
		"in vec2 vUV;\nout vec4 oCol;\n"
		"float ev(float c[8], float x){ float r=c[7];"
		" for(int i=6;i>=0;i--) r = r*x + c[i]; return r; }\n"
		"void main(){"
		" float n = clamp((texture(uY,vUV).r*255.0-16.0)/219.0, 0.0, 1.0);"
		" vec2 c8 = texture(uC,vUV).rg*255.0;"
		" float code = ev(uPc, n), gain = ev(uPg, n);"
		" float yo = code*255.0;"
		" float Y1=(yo-16.0)/219.0;"
		" float cb=(c8.x-128.0)/224.0*gain, cr=(c8.y-128.0)/224.0*gain;"
		" vec3 rgb = vec3(Y1+1.4746*cr, Y1-0.1646*cb-0.5714*cr, Y1+1.8814*cb);"
		" vec3 o = uGm * rgb;"
		" o = clamp(o,0.0,1.0);"
		" float lum = dot(o, vec3(0.2126,0.7152,0.0722));"
		" o = mix(vec3(lum), o, uSat);"
		" o += (fract(sin(dot(gl_FragCoord.xy, vec2(12.9898,78.233)))*43758.5453)+fract(sin(dot(gl_FragCoord.yx+vec2(71.0,13.0), vec2(39.3467,11.1351)))*24634.6345)-1.0)/255.0;"
		" oCol = vec4(clamp(o,0.0,1.0),1.0); }\n";



	FSV[9] = "#version 300 es\nprecision highp float;\n"
		"uniform sampler2D uY, uC, uLut;\nuniform float uSat;\nuniform mat3 uGm;\n"
		"in vec2 vUV;\nout vec4 oCol;\n"
		"void main(){"
		" float y8 = texture(uY,vUV).r;"
		" vec2 c8 = texture(uC,vUV).rg*255.0;"
		" vec4 l = texture(uLut, vec2(y8, 0.5));"
		" float yo = l.r*255.0, gain = l.g*4.0;"
		" float Y1=(yo-16.0)/219.0;"
		" float cb=(c8.x-128.0)/224.0*gain, cr=(c8.y-128.0)/224.0*gain;"
		" vec3 rgb = vec3(Y1+1.4746*cr, Y1-0.1646*cb-0.5714*cr, Y1+1.8814*cb);"
		" vec3 o = uGm * rgb;"
		" o = clamp(o,0.0,1.0);"
		" float lum = dot(o, vec3(0.2126,0.7152,0.0722));"
		" o = mix(vec3(lum), o, uSat);"
		" o += (fract(sin(dot(gl_FragCoord.xy, vec2(12.9898,78.233)))*43758.5453)+fract(sin(dot(gl_FragCoord.yx+vec2(71.0,13.0), vec2(39.3467,11.1351)))*24634.6345)-1.0)/255.0;"
		" oCol = vec4(clamp(o,0.0,1.0),1.0); }\n";

	FSV[11] = FS_SIN;		/* 旧的两次 sin 抖动，留着 A/B */
	/* GLFS=16：14 + 噪声贴图抖动（防止 8bit 渐变出现色带） */
	FSV[16] = "#version 300 es\nprecision highp float;\n"
		"uniform sampler2D uY, uC, uNoise;\n"
		"in vec2 vUV;\nout vec4 oCol;\n"
		"void main(){"
		" float y = texture(uY,vUV).r*255.0;"
		" vec2 c = texture(uC,vUV).rg*255.0;"
		" float Y1=(y-16.0)/219.0;"
		" float cb=(c.x-128.0)/224.0, cr=(c.y-128.0)/224.0;"
		" vec3 o = vec3(Y1+1.4746*cr,"
		" Y1-0.1646*cb-0.5714*cr, Y1+1.8814*cb);"
		" o += (texture(uNoise, gl_FragCoord.xy*0.0078125).r-0.5)/255.0;"
		" oCol = vec4(clamp(o, 0.0, 1.0), 1.0); }\n";

	/* GLFS=14：SDR 透传专用。tm off 时 LUT 恒等（lut[v]=v, gain=1024），
	 * 709 源 uGm 也是单位阵，所以 Y1=(y8-16)/219、gain=1 直接算，不要
	 * uLut 也不要多项式、不要噪声贴图。 */
	FSV[14] = "#version 300 es\nprecision highp float;\n"
		"uniform sampler2D uY, uC;\n"
		"in vec2 vUV;\nout vec4 oCol;\n"
		"void main(){"
		" float y = texture(uY,vUV).r*255.0;"
		" vec2 c = texture(uC,vUV).rg*255.0;"
		" float Y1=(y-16.0)/219.0;"
		" float cb=(c.x-128.0)/224.0, cr=(c.y-128.0)/224.0;"
		" oCol = vec4(clamp(vec3(Y1+1.4746*cr,"
		" Y1-0.1646*cb-0.5714*cr, Y1+1.8814*cb), 0.0, 1.0), 1.0); }\n";
	/* GLFS=15：同 14 但保留 uGm 矩阵（看矩阵乘多少钱） */
	FSV[15] = "#version 300 es\nprecision highp float;\n"
		"uniform sampler2D uY, uC;\nuniform mat3 uGm;\n"
		"in vec2 vUV;\nout vec4 oCol;\n"
		"void main(){"
		" float y = texture(uY,vUV).r*255.0;"
		" vec2 c = texture(uC,vUV).rg*255.0;"
		" float Y1=(y-16.0)/219.0;"
		" float cb=(c.x-128.0)/224.0, cr=(c.y-128.0)/224.0;"
		" oCol = vec4(clamp(uGm*vec3(Y1+1.4746*cr,"
		" Y1-0.1646*cb-0.5714*cr, Y1+1.8814*cb), 0.0, 1.0), 1.0); }\n";

	/* GLFS=12：默认 FS 的同类，只把 LUT 采样换成 texelFetch（RGBA32F 的
	 * LINEAR 过滤在 Mali 上是软件模拟，一次采样 18ms/1080p），抖动仍走
	 * uNoise 贴图，不含 sin。 */
	FSV[12] = "#version 300 es\nprecision highp float;\n"
		"uniform sampler2D uY, uC, uLut, uNoise;\nuniform float uSat;\nuniform mat3 uGm;\n"
		"in vec2 vUV;\nout vec4 oCol;\n"
		"void main(){"
		" float y8 = texture(uY,vUV).r*255.0;"
		" vec2 c8 = texture(uC,vUV).rg*255.0;"
		" vec4 l = texelFetch(uLut, ivec2(int(y8+0.5),0), 0);"
		" float yo = l.r*255.0, gain = l.g;"
		" float Y1=(yo-16.0)/219.0;"
		" float cb=(c8.x-128.0)/224.0*gain, cr=(c8.y-128.0)/224.0*gain;"
		" vec3 rgb = vec3(Y1+1.4746*cr, Y1-0.1646*cb-0.5714*cr, Y1+1.8814*cb);"
		" vec3 o = clamp(uGm*rgb, 0.0, 1.0);"
		" float lum = dot(o, vec3(0.2126,0.7152,0.0722));"
		" o = mix(vec3(lum), o, uSat);"
		" o += (texture(uNoise, gl_FragCoord.xy*0.0078125).r-0.5)/255.0;"
		" oCol = vec4(clamp(o,0.0,1.0),1.0); }\n";

	/* GLFS=17：默认（tm on 时）。公式与 FS 逐项相同，只把 LUT 那一次
	 * 硬件 LINEAR 采样换成**两次 texelFetch + mix**：
	 *  · 快：RGBA32F 的 LINEAR 过滤在 Mali-G31 上是软件模拟（一次
	 *    18ms/1080p），texelFetch 走整数寻址，硬件直取。
	 *  · 准：按 y8 的整数部分取两级表项、小数部分 mix，跟 CPU 侧
	 *    build_lut 的 lut[v] 语义一致（表的语义就是「第 v 级」）。
	 *    缩放采样时 y8 是小数，12 的 int(y8+0.5) 会把它量化到整级，
	 *    17 保留插值。host GL 实测（256 级非线性表 + 2x 放大取小数 y）：
	 *    17 / 12 / 老 FS 互差都在 1 个 8bit 级以内（max|err| 0.5~1.5，
	 *    来自量化），所以换 17 不会掉画质，收益在速度那一侧。 */
	FSV[17] = "#version 300 es\nprecision highp float;\n"
		"uniform sampler2D uY, uC, uLut, uNoise;\n"
		"uniform float uSat;\nuniform mat3 uGm;\n"
		"in vec2 vUV;\nout vec4 oCol;\n"
		"void main(){\n"
		"  float y8 = clamp(texture(uY, vUV).r * 255.0, 0.0, 255.0);\n"
		"  vec2  c8 = texture(uC, vUV).rg * 255.0;\n"
		"  float f  = floor(y8);\n"
		"  int   i0 = int(f);\n"
		"  vec4  a  = texelFetch(uLut, ivec2(i0, 0), 0);\n"
		"  vec4  b  = texelFetch(uLut, ivec2(min(i0 + 1, 255), 0), 0);\n"
		"  vec2  l  = mix(a.rg, b.rg, y8 - f);\n"
		"  float Y1 = (l.r * 255.0 - 16.0) / 219.0;\n"
		"  float gain = l.g;\n"
		"  float cb = (c8.x - 128.0) / 224.0 * gain;\n"
		"  float cr = (c8.y - 128.0) / 224.0 * gain;\n"
		"  vec3 rgb = vec3(Y1 + 1.47460 * cr,\n"
		"                  Y1 - 0.16455 * cb - 0.57135 * cr,\n"
		"                  Y1 + 1.88140 * cb);\n"
		"  vec3 o = clamp(uGm * rgb, 0.0, 1.0);\n"
		"  float lum = dot(o, vec3(0.2126, 0.7152, 0.0722));\n"
		"  o = mix(vec3(lum), o, uSat);\n"
		"  o += (texture(uNoise, gl_FragCoord.xy * 0.0078125).r - 0.5) / 255.0;\n"
		"  oCol = vec4(clamp(o, 0.0, 1.0), 1.0);\n"
		"}\n";

	/* GLFS=13：完全不要 uLut。code 用 11 次多项式 uPc 展开，gain 用
	 * min(3.9, Y1/max(n,0.004)) 现算（等价 CODE 增益模式，避免给 gain
	 * 单独拟合的那 0.77 误差），抖动查 uNoise。 */
	FSV[13] = "#version 300 es\nprecision highp float;\n"
		"uniform sampler2D uY, uC, uNoise;\n"
		"uniform float uPc[12], uSat;\nuniform mat3 uGm;\n"
		"in vec2 vUV;\nout vec4 oCol;\n"
		"void main(){"
		" float n = clamp((texture(uY,vUV).r*255.0-16.0)/219.0, 0.0, 1.0);"
		" vec2 c8 = texture(uC,vUV).rg*255.0;"
		" float code = uPc[11];"
		" code = code*n + uPc[10]; code = code*n + uPc[9];"
		" code = code*n + uPc[8]; code = code*n + uPc[7];"
		" code = code*n + uPc[6]; code = code*n + uPc[5];"
		" code = code*n + uPc[4]; code = code*n + uPc[3];"
		" code = code*n + uPc[2]; code = code*n + uPc[1];"
		" code = code*n + uPc[0];"
		" float Y1 = (code*255.0-16.0)/219.0;"
		" float gain = min(3.9, Y1/max(n, 0.004));"
		" float cb=(c8.x-128.0)/224.0*gain, cr=(c8.y-128.0)/224.0*gain;"
		" vec3 rgb = vec3(Y1+1.4746*cr, Y1-0.1646*cb-0.5714*cr, Y1+1.8814*cb);"
		" vec3 o = clamp(uGm*rgb, 0.0, 1.0);"
		" float lum = dot(o, vec3(0.2126,0.7152,0.0722));"
		" o = mix(vec3(lum), o, uSat);"
		" o += (texture(uNoise, gl_FragCoord.xy*0.0078125).r-0.5)/255.0;"
		" oCol = vec4(clamp(o,0.0,1.0),1.0); }\n";


	FSV[10] = "#version 300 es\nprecision highp float;\n"
		"uniform sampler2D uY, uC;\n"
		"uniform float uPc[12], uSat;\n"
		"uniform mat3 uGm;\n"
		"in vec2 vUV;\nout vec4 oCol;\n"
		"void main(){"
		" float n = clamp((texture(uY,vUV).r*255.0-16.0)/219.0, 0.0, 1.0);"
		" vec2 c8 = texture(uC,vUV).rg*255.0;"
		" float code = uPc[11];"
		" code = code*n + uPc[10]; code = code*n + uPc[9];"
		" code = code*n + uPc[8]; code = code*n + uPc[7];"
		" code = code*n + uPc[6]; code = code*n + uPc[5];"
		" code = code*n + uPc[4]; code = code*n + uPc[3];"
		" code = code*n + uPc[2]; code = code*n + uPc[1];"
		" code = code*n + uPc[0];"
		" float yo = code*255.0;"
		" float gain = min(3.9, (yo-16.0)/219.0/max(n, 0.004));"
		" float Y1=(yo-16.0)/219.0;"
		" float cb=(c8.x-128.0)/224.0*gain, cr=(c8.y-128.0)/224.0*gain;"
		" vec3 rgb = vec3(Y1+1.4746*cr, Y1-0.1646*cb-0.5714*cr, Y1+1.8814*cb);"
		" vec3 o = uGm * rgb;"
		" o = clamp(o,0.0,1.0);"
		" float lum = dot(o, vec3(0.2126,0.7152,0.0722));"
		" o = mix(vec3(lum), o, uSat);"
		" o += (fract(sin(dot(gl_FragCoord.xy, vec2(12.9898,78.233)))*43758.5453)+fract(sin(dot(gl_FragCoord.yx+vec2(71.0,13.0), vec2(39.3467,11.1351)))*24634.6345)-1.0)/255.0;"
		" oCol = vec4(clamp(o,0.0,1.0),1.0); }\n";

}
static GLuint mk_shader(GLenum type, const char *src)
{
	GLuint s = glCreateShader(type);
	GLint ok = 0;

	glShaderSource(s, 1, &src, NULL);
	glCompileShader(s);
	glGetShaderiv(s, GL_COMPILE_STATUS, &ok);
	if (!ok) {
		char log[2048];

		glGetShaderInfoLog(s, sizeof(log), NULL, log);
		printf("GLOUT: 着色器编译失败: %s\n", log);
		exit(1);
	}
	return s;
}

static GLuint mk_prog(const char *vs, const char *fs)
{
	GLuint p = glCreateProgram(), v = mk_shader(GL_VERTEX_SHADER, vs);
	GLuint f = mk_shader(GL_FRAGMENT_SHADER, fs);
	GLint ok = 0;

	glAttachShader(p, v);
	glAttachShader(p, f);
	glLinkProgram(p);
	glGetProgramiv(p, GL_LINK_STATUS, &ok);
	if (!ok) {
		char log[2048];

		glGetProgramInfoLog(p, sizeof(log), NULL, log);
		printf("GLOUT: 链接失败: %s\n", log);
		exit(1);
	}
	return p;
}

/* ---------- scanout 环（dma_heap/system） ----------
 * Mesa 的 gbm surface 每块缓冲都是 drm_gem_cma dumb（要物理连续）。4K 解码
 * 占着 CMA 时实测 2560x1440 只能连续分 2 块，第 3 块 ENOMEM，而 gbm 至少要
 * 3 块（front/back/+1）→ 第二帧 eglSwapBuffers 就 EGL_BAD_ALLOC，画面停在第
 * 一帧。dma_heap/system 走普通页、不需要连续，实测 4K 连开 3 块全过，读带宽
 * 还高 4 倍（1517 vs 345 MB/s）。所以上屏缓冲自己分：GL 渲染进导入的 FBO，
 * 再用 atomic 把对应 fb 交 plane。
 */
struct sbuf {
	int fd;			/* dma_heap 的 dmabuf fd（prime 用） */
	void *img;		/* EGLImage，纹理的来源，销毁顺序要在纹理之后 */
	GLuint tex, fbo;
	uint32_t fb;
	uint32_t handle;
	/* 这块缓冲上一次上屏的 OUT_FENCE。DPU 扫完它，这个栅栏才 signal。
	 * 没有它就只能靠"环深够大"赌 DPU 早扫完了 —— 实测赌不中：
	 * 偶尔扫到一半的 black tile（纯黑 16x16，Mali 按 tile 写，
	 * 我们 glClear 过、video 还没盖上的那几块正好是黑的）。
	 */
	int ofd;
};

struct sbuf;
static int sb_init(int n);
static void sb_release(void);
static void rt_bind(void);
/* 当前渲染目标的 Y 方向（-1 = dma_heap top-down，+1 = gbm bottom-up）。
 * 真正的初始化定义在 rt_bind 那片，这里前置声明给 dump_frame 用。
 */
static int g_yflip;

/* ---------- 全局状态 ---------- */
static struct {
	int dfd, fd_in;		/* fd_in：外面（v4l2hevc）已拿到的 DRM master fd */
	struct gbm_device *gbm;
	struct gbm_surface *gs;
	EGLDisplay dpy;
	EGLContext ctx;
	EGLSurface surf;
	EGLConfig cfg;
	GLuint prog, prog_lean, tex_y, tex_c, tex_lut, tex_noise, vao, vbo;
	float tex_u;		/* CPU 纹理横向按 128 补齐后的采样缩放 w/padw */
	int glfs_set;		/* GLFS 显式指定时不做 SDR 透传自动切换（留作 A/B） */
	unsigned sw, sh;		/* 源尺寸 */
	double par;		/* 像素宽高比 SAR（默认 1.0）；显示宽高比 =
				 * sw*par/sh，老片源的 720x576/16:15 就靠它 */
	unsigned dw, dh;		/* 屏幕尺寸 */
	/* vw/vh：真正渲染的 target（= GBM surface 尺寸），DPU 负责把它放大到
	 * dw/dh。DPUSCALE=0 时 vw/vh 恒等于屏幕，退回老行为（GL 整屏放大）。
	 * 这就是 design_player.md §4.1 的目标形态 A：片元只在源分辨率上跑。
	 */
	unsigned vw, vh;
	unsigned up;		/* 约定的最大放大倍数（DPU 放大超 4x 糊得明显） */
	int autoup;		/* 1 = up 由 auto_up() 现算（DPUSCALE 没给），
				 * 跟着源分辨率走，target 恒等于 屏/up */
	int up_ok;		/* 本机 primary plane 收不收 src≠dst：
				 * plane_can_scale() 的结论，ensure_surface()
				 * 换片时也按它来（否则换片会重新开一个
				 * 内核必拒的 DPU 放大） */
	int dx, dy;
	unsigned dW, dH;
	uint32_t crtc_id, conn_id, cur_fb;
	drmModeModeInfo mode;
	struct sbuf sb[4];		/* scanout 环（dma_heap），见 struct sbuf 注释 */
	int nsb, sbi;			/* 环深 / 当前要画的那块 */
	/* 一帧流水（没有 EGL native fence 时用它顶掉逐帧 glFinish）。
	 * 本帧只把 GL 命令塞进队列、挂一个 GL fence，真正交给 KMS 的是
	 * **上一帧**：它的 GPU 活已经隔了整整一帧，到这里必已 signal，
	 * glClientWaitSync 基本立刻返回。于是那 20 ms 片元运算和下一帧的
	 * 读帧/导入重叠，不再整段串进 submit。
	 * 环深 3 正好：正在画的、刚交出去的、屏上正扫的各占一块。
	 */
	int pipe;			/* 1 = 流水生效（GLPIPE=0 可关） */
	GLsync pend_sync;		/* 上一帧（= 待交出去那块）的 GL fence */
	int pend_sbi;			/* 它的槽位，-1 = 没有待交的 */
	unsigned long n_pipe_ok;	/* 交出去时 fence 已就绪 */
	unsigned long n_pipe_wait;	/* 交出去时还得真等（片源跑赢渲染） */
	struct gbm_bo *prev_bo;
	uint32_t prev_fb;
	struct gbm_bo *fly[8];		/* 在飞的上屏 bo 环（fly[0] 最老） */
	int nfly;			/* 环里现存几个 */
	int hold;			/* 环深 GLHOLD，默认 2 */
	double t_sum, t_max, tsum;
	/* 分布账：平均 fps 会把"偶尔 40ms"和"稳定 30ms"算成一样，这里分开记 */
	struct ps_hist h_draw, h_swap, h_flip, h_int;
	long drops;		/* 提交了但没上屏（swap/lock/SetCrtc/PageFlip 失败） */
	long sub;		/* 提交次数（= 上屏 + 掉帧），分母不能只数成功的 */
	long presented;		/* 真被扫描出去的帧数（atomic commit / flip 成功） */
	int master;		/* 自己拿到了 DRM master；拿不到的话一次都上不了屏 */
	int perf;		/* PERF=0 关掉逐帧 glFinish（会改流水线行为） */
	double vbl_ms;		/* 一个刷新周期，判 vblank miss 的基准 */
	double t_latch, t_latch_prev;
	int latch_have;
	/* 上屏分账（GLDBG=1 才逐段计时）：一帧 sub 到底花在哪
	 *   swap    eglSwapBuffers
	 *   lock    gbm_surface_lock_front_buffer（没空闲 bo 会在这里阻塞）
	 *   flip    请求翻页 → flip 完成事件（含 SetCrtc 兜底）
	 */
	double s_swap, s_lock, s_flip, s_in, s_draw;
	unsigned s_n;
	int split;
	/* 每块 dmabuf 一纹理。EGLImage 必须一起存：Mali 上 img 拿着
	 * dma_buf 的引用，只 glDeleteTextures 不销毁 img，旧 buffer 就
	 * 释放不掉，会话重建后新 dmabuf 分配/复用会 EBUSY
	 * （表现为 FAIL glout_frame: Device or resource busy）。
	 */
	/* cpu=1：该对纹理走 CPU 上传（pitch 不满足 GPU 的 16 字节对齐，
	 * EGLImage 导入被 Mali 拒），每帧都要重新 texSubImage2D。 */
	struct { int fy, fc; unsigned oy, oc; GLuint ty, tc; void *ey, *ec; int cpu; } tc[40];
	int ntc;
	int first, flip_done, ready;
	int inited, scaled, twopass;
	GLuint prog2, tex_rgb, fbo_rgb;
	unsigned rw, rh;
	unsigned frames;
	double t_gl;
	/* OSD 叠加层：纹理只在内容版本号变了才重传（按键时才变，逐帧重传
	 * 一行字也要一次 glTexImage2D，没必要）。gen 来自 osd_gen()。
	 */
	GLuint prog_osd, tex_osd;
	unsigned osd_gen, osd_w, osd_h;
	/* 字幕叠加层（sub.c）：RGBA 矩形，坐标是片源像素，绘制时按
	 * 「源 → 视频矩形」的同一套缩放摆位，跟画面一起被放大。
	 * sub_uploaded 是已传进纹理的内容版本号，一句字幕只 glTexImage2D 一次。
	 */
	GLuint tex_sub;
	int sub_w, sub_h, sub_x, sub_y, sub_show;
	unsigned long sub_gen, sub_uploaded;
	int sub_dbg, sub_dbg_n;		/* SUB_DEBUG：确认字幕真的被画出去过 */
	unsigned long sub_gen_dbg;
	/* 上一帧的入参：暂停时没有新帧，但提示条要到点消失/按键要出现，
	 * 得拿同一块 dma-buf 重画一遍（纹理按 fd 复用，不重导入）。
	 */
	int last_fy, last_fc, have_last;
	unsigned last_w, last_h, last_yp, last_cp;
	/* atomic 上屏（ATOMIC=1）。为什么非要它：legacy SetCrtc/PageFlip 交
	 * 「比 mode 小的 fb」一律 ENOSPC，于是「渲染目标缩到源分辨率、放大交给
	 * DPU」这条路在 legacy 上根本不成立（§4.1.5 实测）；atomic 的平面提交
	 * 带上 CRTC_W/H=整屏就等价于 drmModeSetPlane(dst=整屏)，放大成功。
	 * 顺带两件 legacy 拿不到的东西：
	 *   IN_FENCE_FD   —— GPU 画完的 fence 直接交给 KMS，省掉逐帧 glFinish
	 *   OUT_FENCE_PTR —— 扫描完成的 fence，用来判断这块 bo 何时能重用
	 */
	int atomic;
	uint32_t plane_id, mode_blob;
	uint64_t p_fb, p_pcrtc, p_sx, p_sy, p_sw, p_sh, p_dx, p_dy, p_dw, p_dh;
	uint64_t p_in_fence;
	uint64_t c_act, c_mode, c_out_fence, n_crtc;
	/* EGL native fence（EGL_ANDROID_native_fence_sync）；没有就退回 glFinish */
	int nfence;
	PFNEGLCREATESYNCKHRPROC p_eglCreateSync;
	PFNEGLDESTROYSYNCKHRPROC p_eglDestroySync;
	PFNEGLDUPNATIVEFENCEFDANDROIDPROC p_eglDupFenceFd;
	unsigned long n_fence_ok, n_fence_none, n_fence_fail;
	int nowait;		/* ATOMIC_WAIT=0：提交完立刻返回，不等 flip */
	double src_fps;		/* 片源帧率：用来把屏幕刷新率对到片源，避免 24p@60Hz 抖 */
	int glfin;		/* GLFIN=1：不用 EGL native fence，逐帧 glFinish */
	unsigned long n_commit_ebusy;
	int commit_errno;	/* 最近一次提交失败的 errno（present_fail 用） */
} g;

/* 收一次 GPU 完成时间。perf 开时 glFinish 把它变成真实耗时——不加 glFinish
 * 拿到的只是"命令塞进队列"的时间，和 GPU 实际干完差了整整一帧，这种数看着
 * 漂亮但会漏掉所有掉帧。关掉（PERF=0）则退回旧行为，可对比 glFinish 本身的
 * 代价。 */
static void gpu_done(double t0)
{
	double dt;

	if (!g.perf) return;
	glFinish();
	dt = now_s() - t0;
	g.t_sum += dt;
	if (dt > g.t_max) g.t_max = dt;
	ps_add(&g.h_draw, dt * 1000.0);
}

/* ---------- KMS：找 connector/crtc/mode ---------- */
/* 模式的真实刷新率：vrefresh 常被凑整（59.94 写成 60），算出来的才准 */
static double mode_fps(const drmModeModeInfo *m)
{
	if (m->htotal && m->vtotal && m->clock)
		return (double)m->clock * 1000.0 /
		       ((double)m->htotal * (double)m->vtotal);
	return m->vrefresh ? (double)m->vrefresh : 60.0;
}

/* vout_mode.c 用的是内核 uapi 的 drm_mode_modeinfo，glout 用 libdrm 的
 * drmModeModeInfo：后者就是照抄前者（字段顺序/宽度一致），显式转一遍比
 * memcpy 稳——哪天 libdrm 动了一个字段，memcpy 会静默错位。 */
static drmModeModeInfo mode_from_modeinfo(const struct drm_mode_modeinfo *m)
{
	drmModeModeInfo o;

	memset(&o, 0, sizeof(o));
	o.clock = m->clock;
	o.hdisplay = m->hdisplay;
	o.hsync_start = m->hsync_start;
	o.hsync_end = m->hsync_end;
	o.htotal = m->htotal;
	o.hskew = m->hskew;
	o.vdisplay = m->vdisplay;
	o.vsync_start = m->vsync_start;
	o.vsync_end = m->vsync_end;
	o.vtotal = m->vtotal;
	o.vscan = m->vscan;
	o.vrefresh = m->vrefresh;
	o.flags = m->flags;
	o.type = m->type;
	snprintf(o.name, sizeof(o.name), "%s", m->name);
	return o;
}

static struct drm_mode_modeinfo mode_to_modeinfo(const drmModeModeInfo *m)
{
	struct drm_mode_modeinfo o;

	memset(&o, 0, sizeof(o));
	o.clock = m->clock;
	o.hdisplay = m->hdisplay;
	o.hsync_start = m->hsync_start;
	o.hsync_end = m->hsync_end;
	o.htotal = m->htotal;
	o.hskew = m->hskew;
	o.vdisplay = m->vdisplay;
	o.vsync_start = m->vsync_start;
	o.vsync_end = m->vsync_end;
	o.vtotal = m->vtotal;
	o.vscan = m->vscan;
	o.vrefresh = m->vrefresh;
	o.flags = m->flags;
	o.type = m->type;
	snprintf(o.name, sizeof(o.name), "%s", m->name);
	return o;
}

static int kms_pick(void)
{
	drmModeRes *res = drmModeGetResources(g.dfd);
	drmModeConnector *conn = NULL;
	int i;

	if (!res) { printf("GLOUT: getResources 失败\n"); return -1; }
	for (i = 0; i < res->count_connectors; i++) {
		drmModeConnector *c = drmModeGetConnector(g.dfd, res->connectors[i]);

		if (c && c->connection == DRM_MODE_CONNECTED && c->count_modes > 0) {
			conn = c;
			g.conn_id = c->connector_id;
			break;
		}
		if (c) drmModeFreeConnector(c);
	}
	if (!conn) { printf("GLOUT: 没有已连接的显示器\n"); return -1; }
	/* 输出模式：VOUT_MODE 只是偏好，屏幕才是权威 —— 和 vout.c 共用
	 * vout_mode.c 的那一套。以前这里直接拿 modes[0]，于是 VOUT_MODE 对 GL
	 * 路径完全无效：同一个二进制换个 RENDER 就输出不同几何，壳按 `-M`
	 * 算出的 DSTGEO 跟着错位（画面缩到角上/多出黑边，事后极难归因）。
	 * 协商结果必然来自这台屏的 EDID 表，所以拿去 drmModeSetCrtc 是安全的。 */
	{
		struct vout_display vd;
		struct vout_mode_choice mc;

		if (vout_display_probe(g.dfd, &vd) == 0 && vd.conn_id == g.conn_id &&
		    vout_mode_negotiate(&vd, getenv("VOUT_MODE"), &mc) == 0) {
			g.mode = mode_from_modeinfo(&mc.mode);
			/* why 里已经含来龙去脉（"auto → 3840x2160@60（…）"），
			 * 别再套一层括号，日志是给人看的。 */
			printf("GLOUT: 模式协商 %s\n", mc.why);
		} else {
			g.mode = conn->modes[0];	/* 兜底：EDID 首选 */
		}
	}
	g.dw = g.mode.hdisplay;
	g.dh = g.mode.vdisplay;
	if (g.dw == 0 || g.dh == 0) {	/* 有些 EDID 首选模式不可用 */
		for (i = 1; i < conn->count_modes; i++) {
			if (conn->modes[i].hdisplay >= 1920) {
				g.mode = conn->modes[i];
				g.dw = g.mode.hdisplay;
				g.dh = g.mode.vdisplay;
				break;
			}
		}
	}
	/* ---------- 刷新率对片源：24p 不该在 60Hz 上做 3:2 ----------
	 * 23.976/24 的片子在 60Hz 上每帧要占 2 或 3 个 vblank，一快一慢地
	 * 重复，pan 镜头和字幕滚动看上去就是「抖」。CEA 的 24/25/30/50 模式
	 * 这块板都认，直接切到同刷新率，一帧一个 vblank。
	 * 只在「同分辨率、找到了跟片源差 <0.6Hz 的模式」时才切，切不动就
	 * 老老实实留在首选模式（REFRESH_MATCH=0 也能关）。
	 *
	 * 4K 上别切：切过去只有 41.7ms 一格、零余量，而一次上屏/解码的抖动
	 * 就有 10~90ms，任何一次抖动都直接吞掉一整格且再也补不回来 ——
	 * 121 上实测 3840x2160@24 只有 20.0fps（frame_pos 22.9s 走了 19.0s，
	 * 越播越落后，音频一路领先 6~13s）。留在 3840x2160@60 有 2.5 格
	 * 余量，同一段片子实测 23.90fps、submit 只 2.2ms/帧、不丢帧不漂移；
	 * 代价是 3:2 重复的轻微顿。REFRESH_MATCH=1 可以强制按老逻辑切。
	 */
	{
		int big = (long)g.dw * (long)g.dh > 1920L * 1088L;
		int want_match = getenv("REFRESH_MATCH") ?
			atoi(getenv("REFRESH_MATCH")) : !big;

		if (g.src_fps >= 23.0 && want_match) {
			static const double cand[] = { 23.976, 24, 25, 29.97, 30,
						       50, 59.94, 60 };
			double want = cand[0], bd = 1e9, bestd = 1e9;
			int bj = -1, j;

			for (j = 0; j < (int)(sizeof(cand) / sizeof(cand[0])); j++) {
				double d = fabs(cand[j] - g.src_fps);

				if (d < bd) { bd = d; want = cand[j]; }
			}
			/* 隔行模式一律不参与 —— 这一条是拿花屏换来的：
			 * 1080i60 按时序算 mode_fps() = 74176k/(2200*1125)
			 * = 29.97，跟 29.97fps 片源"完美命中"，比真正的
			 * 1080p30（30.0，差 0.03）还贴。于是它被选中，
			 * 而我们画的是整个逐行帧，送进隔行输出就是半行错开：
			 * 75 上实测整屏晃动 + 16x16 块状错切，日志还打成
			 * "@29.97" 看不出来。播放器永远不需要隔行输出。 */
			if (fabs(mode_fps(&g.mode) - want) > 0.6) {
				for (j = 0; j < conn->count_modes; j++) {
					drmModeModeInfo *m = &conn->modes[j];
					double mf = mode_fps(m), d;

					if (m->hdisplay != g.dw ||
					    m->vdisplay != g.dh)
						continue;
					if (m->flags & DRM_MODE_FLAG_INTERLACE)
						continue;
					d = fabs(mf - want);
					if (d < bestd) { bestd = d; bj = j; }
				}
				if (bj >= 0 && bestd <= 0.6) {
					unsigned or = g.mode.vrefresh;

					g.mode = conn->modes[bj];
					printf("GLOUT: 刷新率对片源 %.3ffps："
					       "%ux%u@%u → %ux%u%s@%.2f"
					       "（一帧一 vblank）\n",
					       g.src_fps, g.dw, g.dh, or,
					       g.dw, g.dh,
					       (g.mode.flags &
						DRM_MODE_FLAG_INTERLACE) ? "i" : "",
					       mode_fps(&g.mode));
				}
			}
		}
	}
	if (conn->encoder_id) {
		drmModeEncoder *enc = drmModeGetEncoder(g.dfd, conn->encoder_id);

		if (enc) { g.crtc_id = enc->crtc_id; drmModeFreeEncoder(enc); }
	}
	if (!g.crtc_id && res->count_crtcs)
		g.crtc_id = res->crtcs[0];
	drmModeFreeConnector(conn);
	drmModeFreeResources(res);
	{	/* 事实出口：GL 路径也要落 /tmp/vout-geo，否则壳/监控读到的还是
		 * 上一次 DRM 平面路径（或根本没有）的几何。 */
		struct drm_mode_modeinfo mi = mode_to_modeinfo(&g.mode);
		char geo[48];

		vout_mode_fmt(&mi, geo, sizeof(geo));
		vout_geo_publish(geo);
	}
	printf("GLOUT: 屏幕 %ux%u@%u crtc=%u conn=%u\n", g.dw, g.dh,
	       g.mode.vrefresh, g.crtc_id, g.conn_id);
	/* 刷新周期按 mode 算，不用 vrefresh：后者常被驱动凑整，2560x1440@60
	 * 实际是 59.95，阈值差 1% 就会把正常帧判成 miss。 */
	g.vbl_ms = g.mode.htotal && g.mode.vtotal && g.mode.clock
		   ? (double)g.mode.htotal * g.mode.vtotal / g.mode.clock
		   : 1000.0 / (g.mode.vrefresh ? g.mode.vrefresh : 60);
	{
		const char *e = getenv("PERF");

		/* 默认 0：逐帧 glFinish 会把 CPU 和 GPU 串成一条链——1080p 上
		 * GPU 要 30ms，CPU 等在 glFinish 里，swap/commit 再等一次 flip，
		 * 一帧 44ms > 41.7ms 的 24p 预算，于是每四五帧丢一帧。
		 * fence（EGL native fence）已经把「GPU 画完」交给 KMS 等，
		 * glFinish 只是取性能数用的，测量时再 PERF=1。 */
		g.perf = e ? atoi(e) : 0;
		ps_init(&g.h_draw, "draw", "ms", g.vbl_ms);
		ps_init(&g.h_swap, "swap", "ms", g.vbl_ms);
		ps_init(&g.h_flip, "flip", "ms", g.vbl_ms * 1.5);
		ps_init(&g.h_int,  "intv", "ms", g.vbl_ms * 1.5);
		g.h_flip.slot_unit = g.vbl_ms;	/* flip 迟到几个周期 */
		g.h_int.slot_unit = g.vbl_ms;	/* 上屏间隔几个周期 */
		if (!g.perf)
			printf("GLOUT: PERF=0，不做逐帧 glFinish，draw 只反映建命令时间\n");
		g.split = getenv("GLDBG") ? atoi(getenv("GLDBG")) : 0;
	}
	return 0;
}

/* ---------- atomic 上屏：属性 id 解析 + 平面提交 ----------
 * 属性 id 只在 init 里查一次（每次 commit 去查属性表是最常见的性能坑：
 * drmModeObjectGetProperties + GetProperty 每帧几十微秒，还带分配）。
 */
static uint32_t aprop(uint32_t obj, uint32_t type, const char *name)
{
	drmModeObjectProperties *op = drmModeObjectGetProperties(g.dfd, obj, type);
	uint32_t k, id = 0;

	if (!op) return 0;
	for (k = 0; k < op->count_props; k++) {
		drmModePropertyRes *pd = drmModeGetProperty(g.dfd, op->props[k]);

		if (pd && !strcmp(pd->name, name)) id = pd->prop_id;
		if (pd) drmModeFreeProperty(pd);
		if (id) break;
	}
	drmModeFreeObjectProperties(op);
	return id;
}

static int atomic_init(void)
{
	drmModeRes *res;
	drmModePlaneRes *pr;
	uint32_t crtc_idx = 32, i;

	if (drmSetClientCap(g.dfd, DRM_CLIENT_CAP_UNIVERSAL_PLANES, 1)) {
		printf("GLOUT: 不支持 UNIVERSAL_PLANES: %s\n", strerror(errno));
		return -1;
	}
	if (drmSetClientCap(g.dfd, DRM_CLIENT_CAP_ATOMIC, 1)) {
		printf("GLOUT: 驱动不支持 atomic: %s\n", strerror(errno));
		return -1;
	}
	res = drmModeGetResources(g.dfd);
	pr = drmModeGetPlaneResources(g.dfd);
	if (!res || !pr) {
		printf("GLOUT: atomic 取资源失败: %s\n", strerror(errno));
		if (res) drmModeFreeResources(res);
		return -1;
	}
	for (i = 0; i < (uint32_t)res->count_crtcs; i++)
		if (res->crtcs[i] == g.crtc_id) crtc_idx = i;
	/* connector 必须取「接在 g.crtc_id 上」的那个：res->connectors[0]
	 * 可能是没插线的口，把它的 CRTC_ID 写进请求会让整个 commit EINVAL
	 * （atomicms 探针就是在这里空转了半小时）。
	 */
	for (i = 0; i < (uint32_t)res->count_connectors; i++) {
		drmModeConnector *c = drmModeGetConnector(g.dfd, res->connectors[i]);

		if (!c) continue;
		if (c->encoder_id) {
			drmModeEncoder *e = drmModeGetEncoder(g.dfd, c->encoder_id);

			if (e) {
				if (e->crtc_id == g.crtc_id)
					g.conn_id = c->connector_id;
				drmModeFreeEncoder(e);
			}
		}
		drmModeFreeConnector(c);
	}
	for (i = 0; i < pr->count_planes && !g.plane_id; i++) {
		drmModePlane *p = drmModeGetPlane(g.dfd, pr->planes[i]);
		uint64_t ty;
		uint32_t id;

		if (!p) continue;
		if (!(p->possible_crtcs & (1u << crtc_idx))) {
			drmModeFreePlane(p);
			continue;
		}
		id = aprop(p->plane_id, DRM_MODE_OBJECT_PLANE, "type");
		ty = 0;
		if (id) {
			drmModeObjectProperties *op =
				drmModeObjectGetProperties(g.dfd, p->plane_id,
							   DRM_MODE_OBJECT_PLANE);
			uint32_t k;

			for (k = 0; op && k < op->count_props; k++)
				if (op->props[k] == id) ty = op->prop_values[k];
			if (op) drmModeFreeObjectProperties(op);
		}
		if (ty == DRM_PLANE_TYPE_PRIMARY) g.plane_id = p->plane_id;
		drmModeFreePlane(p);
	}
	drmModeFreePlaneResources(pr);
	drmModeFreeResources(res);
	if (!g.plane_id) { printf("GLOUT: 找不到 primary plane\n"); return -1; }

	g.p_fb = aprop(g.plane_id, DRM_MODE_OBJECT_PLANE, "FB_ID");
	g.p_pcrtc = aprop(g.plane_id, DRM_MODE_OBJECT_PLANE, "CRTC_ID");
	g.p_sx = aprop(g.plane_id, DRM_MODE_OBJECT_PLANE, "SRC_X");
	g.p_sy = aprop(g.plane_id, DRM_MODE_OBJECT_PLANE, "SRC_Y");
	g.p_sw = aprop(g.plane_id, DRM_MODE_OBJECT_PLANE, "SRC_W");
	g.p_sh = aprop(g.plane_id, DRM_MODE_OBJECT_PLANE, "SRC_H");
	g.p_dx = aprop(g.plane_id, DRM_MODE_OBJECT_PLANE, "CRTC_X");
	g.p_dy = aprop(g.plane_id, DRM_MODE_OBJECT_PLANE, "CRTC_Y");
	g.p_dw = aprop(g.plane_id, DRM_MODE_OBJECT_PLANE, "CRTC_W");
	g.p_dh = aprop(g.plane_id, DRM_MODE_OBJECT_PLANE, "CRTC_H");
	g.p_in_fence = aprop(g.plane_id, DRM_MODE_OBJECT_PLANE, "IN_FENCE_FD");
	g.c_act = aprop(g.crtc_id, DRM_MODE_OBJECT_CRTC, "ACTIVE");
	g.c_mode = aprop(g.crtc_id, DRM_MODE_OBJECT_CRTC, "MODE_ID");
	g.c_out_fence = aprop(g.crtc_id, DRM_MODE_OBJECT_CRTC, "OUT_FENCE_PTR");
	g.n_crtc = aprop(g.conn_id, DRM_MODE_OBJECT_CONNECTOR, "CRTC_ID");
	if (!g.p_fb || !g.p_sw || !g.p_dw || !g.c_mode || !g.n_crtc) {
		printf("GLOUT: atomic 属性不全 fb=%u sw=%u dw=%u mode=%u conn=%u\n",
		       (unsigned)g.p_fb, (unsigned)g.p_sw, (unsigned)g.p_dw,
		       (unsigned)g.c_mode, (unsigned)g.n_crtc);
		return -1;
	}
	if (drmModeCreatePropertyBlob(g.dfd, &g.mode, sizeof(g.mode),
				      &g.mode_blob)) {
		printf("GLOUT: mode blob 失败: %s\n", strerror(errno));
		return -1;
	}
	g.atomic = 1;
	/* 默认不等 flip 完成：等 = 每帧只能有一个 flip 在飞，GPU 30ms 的
	 * 1080p 帧和 vblank 没法重叠。实测 ATOMIC_WAIT=0 时 flip 13ms→0.2ms。
	 * 要逐帧确认上屏（排错）再 ATOMIC_WAIT=1。 */
	g.nowait = getenv("ATOMIC_WAIT") ? !atoi(getenv("ATOMIC_WAIT")) : 1;
	printf("GLOUT: atomic 上屏 plane=%u conn=%u in_fence=%s out_fence=%s%s\n",
	       g.plane_id, g.conn_id, g.p_in_fence ? "有" : "无",
	       g.c_out_fence ? "有" : "无", g.nowait ? " (不等 flip)" : "");
	return 0;
}

/* 平面能不能缩放（src ≠ dst）—— 只能真问内核。
 * min_scale/max_scale 不是 DRM 属性，是 struct drm_plane 的字段，只被
 * drm_atomic_helper_check_plane_state() 用，用户态没有任何接口读它：
 * DE33（H616/sun50i）就是这么把缩放关掉的 —— sun50i_h616_planes_quirks
 * 的 .scaler_mask = 0，min/max_scale 双双留在 DRM_PLANE_NO_SCALING，于是
 * src 尺寸一 != dst 尺寸，drm_rect_calc_hscale/vscale 就回 -ERANGE，atomic
 * commit 帧帧失败（表现：声画两条链都在跑，屏幕一帧不上 = 只有声音）。
 * 121 的 meson plane 是另一颗驱动，能不能缩放不该由脚本按 SoC 名字猜。
 * 做法：拿「真要用」的配置 —— target(sw x sh) 的 fb 铺满整屏 —— 做一次
 * ATOMIC_TEST_ONLY 提交。TEST_ONLY 只让内核走一遍 check，不动硬件：屏幕
 * 不闪、不留状态。失败（-ERANGE/-EINVAL/-ENOMEM）就当本机不能缩放，
 * target 退回整屏、GL 自己放大 —— 和 DE33 以前的行为完全一致。
 * 1 = 能缩放，0 = 不能（*err 带内核的 errno 方便定位）。
 */
static int plane_can_scale(unsigned sw, unsigned sh, int *err)
{
	drmModeAtomicReq *req;
	uint32_t handle = 0, pitch = 0, fb = 0;
	uint64_t size = 0;
	int ret;

	if (err) *err = 0;
	if (!g.atomic || !g.mode_blob || !sw || !sh) return 0;
	if (drmModeCreateDumbBuffer(g.dfd, sw, sh, 32, 0, &handle, &pitch, &size)) {
		if (err) *err = errno;
		return 0;
	}
	if (drmModeAddFB(g.dfd, sw, sh, 24, 32, pitch, handle, &fb)) {
		if (err) *err = errno;
		drmModeDestroyDumbBuffer(g.dfd, handle);
		return 0;
	}
	req = drmModeAtomicAlloc();
	if (!req) {
		drmModeRmFB(g.dfd, fb);
		drmModeDestroyDumbBuffer(g.dfd, handle);
		return 0;
	}
	drmModeAtomicAddProperty(req, g.plane_id, g.p_pcrtc, g.crtc_id);
	drmModeAtomicAddProperty(req, g.plane_id, g.p_fb, fb);
	drmModeAtomicAddProperty(req, g.plane_id, g.p_sx, 0);
	drmModeAtomicAddProperty(req, g.plane_id, g.p_sy, 0);
	drmModeAtomicAddProperty(req, g.plane_id, g.p_sw, (uint64_t)sw << 16);
	drmModeAtomicAddProperty(req, g.plane_id, g.p_sh, (uint64_t)sh << 16);
	drmModeAtomicAddProperty(req, g.plane_id, g.p_dx, 0);
	drmModeAtomicAddProperty(req, g.plane_id, g.p_dy, 0);
	drmModeAtomicAddProperty(req, g.plane_id, g.p_dw, g.dw);
	drmModeAtomicAddProperty(req, g.plane_id, g.p_dh, g.dh);
	drmModeAtomicAddProperty(req, g.conn_id, g.n_crtc, g.crtc_id);
	drmModeAtomicAddProperty(req, g.crtc_id, g.c_act, 1);
	drmModeAtomicAddProperty(req, g.crtc_id, g.c_mode, g.mode_blob);
	ret = drmModeAtomicCommit(g.dfd, req,
				  DRM_MODE_ATOMIC_TEST_ONLY |
				  DRM_MODE_ATOMIC_ALLOW_MODESET, NULL);
	if (ret && err) *err = errno;
	drmModeAtomicFree(req);
	drmModeRmFB(g.dfd, fb);
	drmModeDestroyDumbBuffer(g.dfd, handle);
	return ret == 0;
}

/* GPU 画完的 fence：glout 不再 glFinish，让 KMS 等 GPU。
 * eglDupNativeFenceFDANDROID 返回 -1 表示「没有未完成的活」（工作已经
 * 做完），这时按 -1 属性提交，等价于「立刻可用」。
 */
static int make_fence(void)
{
	EGLSyncKHR s;
	int fd;

	if (!g.nfence) return -1;
	s = g.p_eglCreateSync(g.dpy, EGL_SYNC_NATIVE_FENCE_ANDROID, NULL);
	if (s == EGL_NO_SYNC_KHR) {
		g.n_fence_fail++;
		return -1;
	}
	fd = g.p_eglDupFenceFd(g.dpy, s);
	g.p_eglDestroySync(g.dpy, s);
	if (fd < 0) g.n_fence_none++;
	else g.n_fence_ok++;
	return fd;
}

/* 前向声明：这一段在 flip 记账函数之前（它们贴着 legacy 上屏路径） */
static void wait_flip_to(int ms);
static void drain_events(void);
static void wait_flip(void);
static void record_flip(double t_req);

/* 一次平面提交。首帧要带全套 modeset（让 CRTC 上有模式），之后只改
 * FB_ID（+ 尺寸），这在本驱动上实测 43µs/次，比 legacy PageFlip 还快。
 * 返回 0 表示已提交（fence fd 归内核），-1 表示失败。
 */
/* 每帧都失败时别刷屏：同一条错误只喊前 3 次，之后每 60 次喊一次。
 * 屏幕不动的时候日志里 80 行一样的字，看不出是哪个错在先。
 */
/* 上屏被拒时只说「这帧没上屏」等于没说。把 errno + master 一起打出来，
 * 三种病因一眼分开：别人握着 master（EACCES/EBUSY）、平面配置被内核拒
 * （EINVAL/ERANGE = 缩放或格式）、分不出 buffer（ENOMEM）。
 * 每帧都失败时按 3 次 + 每 60 次限流，别让日志盖住真正的第一条错。
 */
static void present_fail(const char *how)
{
	static long n;
	int e = g.commit_errno;
	const char *hint = "";

	if (e == EACCES || e == EBUSY)
		hint = " — 不是 DRM master：桌面或野进程还握着 card0";
	else if (e == EINVAL || e == ERANGE)
		hint = " — 内核拒了平面配置（缩放/格式/尺寸）";
	else if (e == ENOMEM)
		hint = " — 分不出 buffer 或 flip 事件队列满";
	if (++n > 3 && (n % 60)) return;
	printf("GLOUT: 上屏被拒（%s）errno=%d %s master=%d%s\n",
	       how, e, strerror(e), g.master, hint);
}

static void err_ratelimit(const char *what, int e)
{
	static int last = -1;
	static long n;

	n = (e == last) ? n + 1 : 1;
	last = e;
	if (n > 3 && (n % 60)) return;
	printf("GLOUT: %s 失败: %s%s\n", what, strerror(e),
	       n > 3 ? "（同错持续，之后每 60 次喊一次）" : "");
}

/* 抢回 DRM master。桌面 display-adapt.timer 每 2 分钟 modeset 一下就把
 * master 抢走，之后每帧 EACCES。退出后 master 空出来，这里抢回来立刻
 * 能接着交 —— 前提是**每条提交路径都调它**。之前只有非首帧 atomic
 * 分支调过，首帧分支（atomic ALLOW_MODESET / legacy SetCrtc）漏了，
 * 结果首帧一失主 `g.first` 就永远清不掉，之后每帧都走同一条死路，
 * 即使桌面已经停了、内核允许 SetMaster（实测 SETMASTER-OK）也抢不回。
 */
static int master_reclaim(void)
{
	if (drmSetMaster(g.dfd) != 0)
		return -1;
	if (!g.master)
		printf("GLOUT: 重新拿回 DRM master\n");
	g.master = 1;
	return 0;
}

static int present_atomic(uint32_t fbr, int fence_fd, int slot)
{
	drmModeAtomicReq *req = drmModeAtomicAlloc();
	int ofd = -1, ret = -1, tries = 0;
	double t_req = now_s();

	if (!req) {
		if (fence_fd >= 0) close(fence_fd);
		return -1;
	}
	drmModeAtomicAddProperty(req, g.plane_id, g.p_fb, fbr);
	drmModeAtomicAddProperty(req, g.plane_id, g.p_pcrtc, g.crtc_id);
	drmModeAtomicAddProperty(req, g.plane_id, g.p_sx, 0);
	drmModeAtomicAddProperty(req, g.plane_id, g.p_sy, 0);
	drmModeAtomicAddProperty(req, g.plane_id, g.p_sw, (uint64_t)g.vw << 16);
	drmModeAtomicAddProperty(req, g.plane_id, g.p_sh, (uint64_t)g.vh << 16);
	/* dst 恒等于整屏：给子矩形 atomic 也回 EINVAL（见 glout_init 里的实测） */
	drmModeAtomicAddProperty(req, g.plane_id, g.p_dx, 0);
	drmModeAtomicAddProperty(req, g.plane_id, g.p_dy, 0);
	drmModeAtomicAddProperty(req, g.plane_id, g.p_dw, g.dw);
	drmModeAtomicAddProperty(req, g.plane_id, g.p_dh, g.dh);
	if (g.p_in_fence)
		drmModeAtomicAddProperty(req, g.plane_id, g.p_in_fence, fence_fd);
	if (g.c_out_fence) {
		ofd = -1;
		drmModeAtomicAddProperty(req, g.crtc_id, g.c_out_fence,
					 (uint64_t)(uintptr_t)&ofd);
	}
	if (g.first) {
		drmModeAtomicAddProperty(req, g.conn_id, g.n_crtc, g.crtc_id);
		drmModeAtomicAddProperty(req, g.crtc_id, g.c_act, 1);
		drmModeAtomicAddProperty(req, g.crtc_id, g.c_mode, g.mode_blob);
		int ftry = 0;

		/* 首帧也会失主（起播那一刻桌面还没让出 card0，或恰好撞上
		 * display-adapt.timer）。这里以前只重试 EBUSY，EACCES 直接
		 * 掉出去 → g.first 停在 1 → 后面每帧都走这条分支、每帧都被
		 * 拒、永远清不掉，桌面停了也救不回来。所以 EBUSY 和
		 * EACCES/EPERM 都要能重试。 */
		while (ftry++ < 60) {
			ret = drmModeAtomicCommit(g.dfd, req,
						  DRM_MODE_ATOMIC_ALLOW_MODESET,
						  &g.flip_done);
			if (!ret) break;
			if (errno == EACCES || errno == EPERM) {
				if (master_reclaim() == 0) {
					usleep(1000);
					continue;
				}
				break;
			}
			if (errno != EBUSY) break;
			wait_flip_to(20);
			usleep(1000);
		}
		if (!ret) {
			g.first = 0;
		} else if (errno == EACCES || errno == EPERM) {
			/* 抢不回来：把它当「首帧还没成立」继续，下一帧
			 * 再试；别让 g.first 卡在 1 上又把错误吞掉。 */
			g.commit_errno = errno;
		}
	} else {
		/* EBUSY = 上一次提交还挂在 CRTC 上（内核同一时刻只允许一个
		 * pending flip）。收掉挂起事件再重试，和 legacy 路径同策略。
		 */
		while (tries++ < 60) {
			ret = drmModeAtomicCommit(g.dfd, req,
						  DRM_MODE_ATOMIC_NONBLOCK |
						  DRM_MODE_PAGE_FLIP_EVENT,
						  &g.flip_done);
			if (!ret) break;
			/* ENOMEM = 事件缓冲满了（见 drain_events 的注释）：读掉再交一次 */
			if (errno == ENOMEM) {
				drain_events();
				continue;
			}
			/* EACCES/EPERM = 已经不是 DRM master：display-adapt.timer
			 * 每 2 分钟跑一次 modeset，跑的那一下把 master 抢走，之后
			 * 我们每一帧都被拒（实测 4K 片掉到 17fps、err 一路涨到
			 * +4.6s，日志刷满 "atomic commit 失败: Permission denied"）。
			 * 它退出去 master 就空出来了，抢回来立刻能接着交。 */
			if (errno == EACCES || errno == EPERM) {
				if (drmSetMaster(g.dfd) == 0) {
					if (!g.master)
						printf("GLOUT: 重新拿回 DRM master\n");
					g.master = 1;
					usleep(1000);
					continue;
				}
				break;
			}
			if (errno != EBUSY) break;
			g.n_commit_ebusy++;
			wait_flip_to(20);
			usleep(1000);
		}
	}
	drmModeAtomicFree(req);
	/* IN_FENCE_FD：内核在 set_property 里只做 sync_file_fdget + fput
	 * （drm_atomic_uapi.c），**不接管也不关**用户态的这个 fd —— 谁开的谁关。
	 * 这里漏关过一个版本：每帧泄漏一个 anon_inode:sync_file，实测 23.976fps
	 * ≈ 每秒 24 个，1024 上限撑不到一分钟就 "Too many open files"，
	 * 之后每帧 atomic commit 被拒 → 画面停在最后一帧。
	 */
	if (fence_fd >= 0) close(fence_fd);
	if (ret) {
		g.commit_errno = errno;
		err_ratelimit("atomic commit", errno);
		g.drops++;
		return -1;
	}
	/* ofd 是这块缓冲「扫描完成」的栅栏。别再 close 掉了：重画这块之前
	 * 要拿它判「DPU 是不是已经扫完」，见 sb_wait_done()。
	 */
	if (ofd >= 0) {
		if (slot >= 0 && slot < g.nsb) {
			if (g.sb[slot].ofd >= 0) close(g.sb[slot].ofd);
			g.sb[slot].ofd = ofd;
		} else {
			close(ofd);
		}
	}
	if (g.nowait) {
		record_flip(t_req);	/* 只记请求时刻，不等事件 */
	} else {
		wait_flip();
		record_flip(t_req);
	}
	return 0;
}

/* ---------- 两遍渲染：源分辨率色调映射 + 整屏纯拷贝放大 ----------
 * 单遍在 2560x1440 上做完整 CSC/色调映射实测只有 28fps（片元 ALU+3 采样器
 * 让 panfrost 掉一半吞吐）；拆成
 *   pass1: 源分辨率(w x h) 全功能色调映射 → RGBA8 纹理
 *   pass2: 该纹理 → 屏，纯采样无运算
 * 片元数 720p 的 pass1 = 整屏的 1/4，pass2 是最廉价的一路采样，实测 55fps+。
 */
static const char *FS_COPY =
	"#version 300 es\n"
	"precision mediump float;\n"
	"uniform sampler2D uTex;\n"
	"in vec2 vUV;\n"
	"out vec4 oCol;\n"
	"void main(){ oCol = vec4(texture(uTex, vUV).rgb, 1.0); }\n";

/* OSD：一行提示的 RGBA 位图（真 alpha，底条半透明），按 src_alpha 混上去。
 * 和画面 pass 分开编一个程序：片元里不做色彩变换，提示条不该跟着 HDR 走。
 */
static const char *FS_OSD =
	"#version 300 es\n"
	"precision mediump float;\n"
	"uniform sampler2D uTex;\n"
	"in vec2 vUV;\n"
	"out vec4 oCol;\n"
	"void main(){ oCol = texture(uTex, vUV); }\n";

/* 复用调用方已打开的 DRM fd（master 只能有一个，另开 fd 会 SetCrtc EACCES） */
void glout_set_drm_fd(int fd)
{
	g.fd_in = fd;
}

/* ---------- 初始化：DRM + GBM + EGL + GL ---------- */
/* 像素宽高比：必须在 glout_init 之前调用（比例守卫在 init 里定 target 尺寸）。
 * 非方形像素的老片源（如 720x576 SAR 16:15）如果按容器宽高算比例，
 * 会选错 target 并把黑边算歪。VUI 没写就保持默认 1.0。
 */
void glout_set_par(unsigned num, unsigned den)
{
	if (num && den && num < 4096 && den < 4096) {
		g.par = (double)num / den;
	} else {
		g.par = 1.0;
	}
}

/* 片源帧率：必须在 glout_init 之前调用。刷新率匹配靠它——24p 的片子在
 * 60Hz 上只能靠 3:2 重复凑，pan 镜头一眼就看得出「抖」。能拿到跟片源同
 * 刷新率的模式（CEA 的 24/25/30/50 都在）就切过去，1:1 上屏。
 */
void glout_set_fps(double fps)
{
	g.src_fps = fps;
}

/* 一个 vblank 的时长（ms），init 之后才有值。
 * 给调用方的配速用：eglSwapBuffers 的「等下一个 vblank」最多吃掉一整个
 * 刷新周期，不把它算进睡眠目标，每帧就稳定积攒平均 vbl/2 的漂移 ——
 * 24p@60 上五帧就攒满一个帧周期，于是「每五帧丢一帧」，阈值调多大都没用。
 */
double glout_vblank_ms(void)
{
	return g.vbl_ms > 0.0 ? g.vbl_ms : 1000.0 / 60.0;
}

/* 上屏会不会阻塞到下一个 vblank。不等 flip 时 swap 立刻返回，配速就不该
 * 前移（前移是给"swap 自带一个 vblank 等待"留的余量）。 */
/* 上屏流水是不是真开着。调用方（render_gl）靠它决定「本帧 owner 现在
 * 还，还是等下一帧上屏时再还」：流水关着（有 EGL native fence 的盒子，
 * 即 121/123）就必须当场还，别凭空多发一张 busy 的 capbuf 出去。 */
int glout_pipe_on(void)
{
	return g.inited ? g.pipe : 0;
}

int glout_nowait(void)
{
	return g.nowait;
}

/* 源在屏幕上的显示宽高比 */
static double src_ar(unsigned w, unsigned h)
{
	double par = g.par > 0.0 ? g.par : 1.0;

	return (double)w * par / (double)h;
}

/* pass1 的实际渲染尺寸：源等比缩到 1080p 量级以内（GL1MAX 可覆盖高度上限）。
 * 4K 全尺寸做色调映射是白烧 8.3M 片元，缩一半肉眼看不出差别。
 * twopass_frame 和 auto_up 必须用同一份，否则自动倍数会算出「target 比
 * pass1 还小」这种要先缩再放的情况。
 */
static void p1_size(unsigned w, unsigned h, unsigned *pw, unsigned *ph)
{
	unsigned maxw = 1920, maxh = 1080;
	const char *mx = getenv("GL1MAX");	/* 覆盖 pass1 高度上限 */

	if (g.dw < maxw) maxw = g.dw;
	if (g.dh < maxh) maxh = g.dh;
	if (mx) {
		maxh = (unsigned)atoi(mx);
		if (maxh < 240) maxh = 240;
		if (maxh > g.dh) maxh = g.dh;
		maxw = (unsigned)((uint64_t)g.dw * maxh / g.dh);
	}
	*pw = w;
	*ph = h;
	if (w > maxw || h > maxh) {
		double k = (double)maxw / w;

		if ((double)maxh / h < k) k = (double)maxh / h;
		*pw = ((unsigned)(w * k + 0.5)) & ~1u;
		*ph = ((unsigned)(h * k + 0.5)) & ~1u;
	}
}

/* 自动选 DPU 放大倍数。
 *
 * 出发点：pass1 反正只画到 1080p 量级（p1_size），所以 target 比它大就是
 * 白写一遍像素 —— 4K 屏 + 1080p 源的老路径正是「1080p 上做 tone map，
 * 再 GPU 整屏放大到 4K」，多出来的那次 4K fill 纯属浪费，交给 DPU 做。
 * 4K 源同样如此：pass1 本来就缩到 1080p，target 没理由还是 4K。
 *
 * 条件全来自实测的两个死结（见下面 init 里的注释）：target 必须与屏幕同
 * 比例、且只能是整屏的整数分之一，所以直接按屏尺寸整除来取：
 *   1. up 整除屏宽高，且 target 各边为偶数（GBM/DPU 的 2 字节对齐）；
 *   2. target 不小于 pass1 尺寸，否则等于先缩小再放大，白丢清晰度；
 *   3. target 不超过 1920x1080，更大的 target 只是多填一遍像素。
 * 取满足条件的**最大** up：target 越小越省 fill，而且只要 target 不小于
 * pass1 尺寸，多出来的那点放大本来也换不来真细节（720p 源 target 用
 * 1280x720 就等于 pass1 原尺寸 → 走直出、连 pass2 都省掉；用 1920x1080
 * 只是让 GPU 先放大一遍再交给 DPU 放大一遍）。上限 4x。
 * 返回 0 表示不走 DPU 放大，target 就是整屏。
 */
static unsigned auto_up(unsigned w, unsigned h)
{
	unsigned pw, ph, up;

	p1_size(w, h, &pw, &ph);
	for (up = 4; up >= 2; up--) {
		unsigned tw, th;

		if (g.dw % up || g.dh % up) continue;
		tw = g.dw / up;
		th = g.dh / up;
		if ((tw | th) & 1u) continue;
		if (tw > 1920 || th > 1080) continue;
		if (tw < pw || th < ph) continue;
		return up;
	}
	return 0;
}

int glout_init(unsigned sw, unsigned sh)
{
	const char *dev = getenv("DRMDEV") ? getenv("DRMDEV") : "/dev/dri/card0";
	EGLint ncfg = 0, cattr[] = {EGL_CONTEXT_CLIENT_VERSION, 3, EGL_NONE};
	EGLint cfgattr[] = {
		EGL_RENDERABLE_TYPE, EGL_OPENGL_ES2_BIT,
		EGL_SURFACE_TYPE, EGL_WINDOW_BIT,
		EGL_RED_SIZE, 8, EGL_GREEN_SIZE, 8, EGL_BLUE_SIZE, 8,
		EGL_ALPHA_SIZE, 8, EGL_NONE
	};

	if (g.inited) return 0;
	if (g.par <= 0.0) g.par = 1.0;
	g.glfin = getenv("GLFIN") && atoi(getenv("GLFIN"));
	if (g.src_fps <= 1.0)
		g.src_fps = getenv("FPS") ? atof(getenv("FPS")) : 0.0;
	g.sw = sw;
	g.sh = sh;
	if (g.fd_in > 0) {
		g.dfd = g.fd_in;
	} else {
		g.dfd = open(dev, O_RDWR | O_CLOEXEC);
		if (g.dfd < 0) gdie("open card0");
	}
	/* 拿 master 是「能不能上屏」的前提：别人（kinfo/desktop 之类）拿着
	 * master 时，SetCrtc/PageFlip 一律 EACCES，GBM 那边 eglSwapBuffers
	 * 也随之 EGL_BAD_ALLOC——每帧都失败，但解码循环照跑，fps 看着还挺好。
	 * 所以这里显式要一次，失败就喊出来，别让"解码正常"冒充"在放"。
	 */
	/* 只试一次是不够的（2026-12-06 实测）：play.sh 起播时「先踹一脚」停
	 * 桌面，`systemctl is-active` 变 inactive 早于 SDL 真正 drop master，
	 * 那几十～几百毫秒里 SetMaster 拿到的是 -EBUSY。一次失败就认输的后果
	 * 是：解码一路正常、HB 漂亮、EACCES 每帧刷屏，但屏上一帧都没有——停在
	 * 谁最后画的那块上（VT1 的 fbterm，看着就是「打开什么都显示 lite」）。
	 * 所以有界重试 3s（60×50ms），失败才真报错。 */
	{
		int _try, _last = 0;
		for (_try = 0; _try < 60; _try++) {
			if (drmSetMaster(g.dfd) == 0) { g.master = 1; break; }
			_last = errno;
			if (_try == 0)
				printf("GLOUT: DRM master 还被占着（%s），"
				       "等它让出来…\n", strerror(_last));
			usleep(50000);
		}
		if (!g.master)
			printf("GLOUT: 拿不到 DRM master (%s)：显示被别的进程占着，"
			       "画面会一帧都上不去\n", strerror(_last));
	}
	if (kms_pick() < 0) return -1;
	/* ATOMIC=1：上屏改走平面提交，这样「渲染 1280x720、由 DPU 放大到整屏」
	 * 才成立（legacy SetCrtc/PageFlip 对小 fb 一律 ENOSPC）。初始化失败不算
	 * 致命：退回 legacy 继续跑，只是不能开 DPUSCALE。
	 */
	/* 默认就试 atomic：自动 DPU 放大（auto_up）只在 atomic 下成立，而
	 * play.sh 这条真实链路不传 ATOMIC= ——— 不默认试的话「按源自适应」
	 * 只在手工跑测试时才生效（实测 play.sh 起播照样是整屏 target）。
	 * 失败只是回到 legacy（整屏 target + GL 放大），不影响出图，所以
	 * 默认开、ATOMIC=0 显式关。 */
	if (!getenv("ATOMIC") || atoi(getenv("ATOMIC")))
		if (atomic_init() < 0)
			printf("GLOUT: atomic 初始化失败，退回 legacy 上屏（不缩 target）\n");
	g.gbm = gbm_create_device(g.dfd);
	if (!g.gbm) gdie("gbm_create_device");
	/* 渲染目标由 DPU 硬件放大到屏幕（§4.1 形态 A）：片元数从 dw*dh 降到
	 * vw*vh，放大是 DPU 的免费能力。target 不一定等于源尺寸 —— 自动模式下
	 * 它取屏幕的整数分之一（auto_up），只有恰好等于源时才走直出跳 pass2。
	 *
	 * 两个死结都是实测的，别绕：
	 *  1. legacy SetCrtc 不收「fb 比 mode 小」（ENOSPC）→ 只有 atomic 平面
	 *     提交下这条路才成立。atomic 默认就试（见上面那段 init），所以这
	 *     条路在 play.sh 真实链路里默认成立；显式 ATOMIC=0 时下面会把 up
	 *     清零并打日志，退回整屏 target 让 GL 放大。
	 *  2. plane 的 dst 只能是整屏：给子矩形照样进 commit，但 atomic 回
	 *     EINVAL —— 实测 192 帧帧帧失败、全靠 legacy 兜底才上屏
	 *     （`DSTFIT` 那个实验就是这么否掉的）。所以黑边不能靠 dst 偏移，
	 *     只能画进 target。
	 * 两条合起来就是：**target 必须与屏幕同比例**。比例对不上还硬放，
	 * DPU 会把整张拉成全屏 —— 2.35:1 的片子就是纵向 1.35 倍的变形。
	 * 所以比例差超过 0.5% 就退回整屏 target，让 GL 自己画黑边。
	 * 上限 4x：再往上 DPU 的单次放大插值明显发虚。
	 */
	/* 默认 auto_up()（按源+屏现算），不是固定倍数、也不是关。
	 * 曾经默认「跟着 atomic 走 4x」，那个固定倍数的语义是 target 恒等于
	 * 源尺寸；实测站不住 —— 那时 DPU 放大只在「源比屏小」的场合发生，
	 * 而那正是填充最便宜的时候（720p 源 target 1280x720 的 draw 只有
	 * 0.01ms，1080p 源 target 1920x1080 是 0.02ms，开不开 tonemap 都一样），
	 * Mali-G31 在这个量级上根本不是瓶颈；反过来 720p 源上 DPU 路径
	 * 55.5 fps，整屏 target 是 58.9 fps，放大不赚还略亏一层插值。
	 * 但那是 target 恒等于源尺寸时代的数据 —— 4K 屏上 1080p/4K 源都是
	 * 整屏 target，「pass1 在 1080p 上 tone map → pass2 整屏放大到 4K」
	 * 那次 4K fill 是白写的（4K 源 e2e 21.1 fps vs 25.8 fps）。
	 * 所以现在 target 由屏整除得到（auto_up），常命中直出直接跳过 pass2。 */
	/* 自动模式（默认）：倍数由「源 + 屏」现算，DPUAUTO=0 退回整屏 target。
	 * 手动 DPUSCALE=n 仍然优先，语义不变（target = 源尺寸，n 是上限）。 */
	g.up_ok = 1;	/* 探针结论，下面 target 定下来之后才可能改 */
	if (getenv("DPUSCALE")) {
		g.up = (unsigned)atoi(getenv("DPUSCALE"));
	} else if (getenv("DPUAUTO") && !atoi(getenv("DPUAUTO"))) {
		g.up = 0;
	} else {
		g.up = auto_up(sw ? sw : g.dw, sh ? sh : g.dh);
		g.autoup = 1;
	}
	/* 死结 1 的后果：没有 atomic 就只有 legacy SetCrtc/PageFlip，而这两条
	 * 对小 fb 一律 ENOSPC —— 显式要了 DPUSCALE 却忘了 ATOMIC=1，实测就是
	 * 全程黑屏（submit 300 / shown 0，日志只有一行 SetCrtc 失败）。
	 * 与其让人对着黑屏猜，这里直接否掉并说清原因。 */
	if (g.up && !g.atomic) {
		printf("GLOUT: DPU 放大 %ux 需要 ATOMIC=1（legacy 不收小 fb，"
		       "会全程黑屏）；本次按 0 处理（target 退回整屏，GL 自己放大）\n",
		       g.up);
		g.up = 0;
		g.autoup = 0;
	}
	/* 在飞 bo 环深。曾经怀疑 eglSwapBuffers 的阻塞（1080p60 下
	 * swap=11ms）是在等空闲 bo，把环深从 1 加到 2/3 —— 实测
	 * 42.9 / 43.0 / 43.4 fps，24p 下 1 和 2 完全相同：**不是 bo 饥饿**。
	 * 那 11ms 是 pass1+pass2 的真 GPU 时间（GBM 隐式同步，渲染在
	 * eglSwapBuffers 里才结算），环深解决不了。
	 * 4 会直接死：gbm surface 只肯发 3 块 bo，第 4 块永远等不到
	 * （实测 shown=4 drop=287）。默认 1 = 老语义，2/3 留作旋钮。
	 */
	g.hold = getenv("GLHOLD") ? atoi(getenv("GLHOLD")) : 1;
	if (g.hold < 1) g.hold = 1;
	if (g.hold > (int)(sizeof(g.fly) / sizeof(g.fly[0])))
		g.hold = (int)(sizeof(g.fly) / sizeof(g.fly[0]));
	if (g.autoup) {
		/* 自动模式：target 由屏尺寸整除得到，与源尺寸无关。pass1 反正会
		 * 把 4K/1080p 源都缩到 1080p 量级，target 跟着源走只会多填像素
		 * （4K 源尤其明显：以前 target 4K = 1080p 上做 tone map 再放大
		 * 回 4K，白写 8.3M 片元）。
		 * **必须整除**（2026-12-08 血，125 实测）：曾经这里写成"同比例
		 * 就放行"，2560x1440 屏 + 1920x1080 的 pass1 是 1.333x 非整数，
		 * 结果 meson（SM1）主平面把画面切成一格一格的 16x16 块 —— 花屏
		 * + 画面晃动，而且**只挑 16:9 片源**：Sicario 3840x1600 是 2.4:1，
		 * 比例差 >0.5% 被下面的容差挡掉，反而一直干净，这才让 bug 藏了
		 * 很久（同一台机器、同一份二进制，换个片源就好/坏）。
		 * 判据改成 target 必须是屏的整数分之一（g.dw 与 g.dh 都能被
		 * target 整除），否则退回整屏 target 让 GL 自己缩放 —— 4K 源走
		 * GL 4K→2560x1440 这条路实测满帧（Sicario 一直这么跑）。
		 * 显式 DPUSCALE=n 不受这条限制（手动旋钮，语义不变）。 */
		if (!g.up) {
			unsigned pw, ph;

			p1_size(sw ? sw : g.dw, sh ? sh : g.dh, &pw, &ph);
			if (pw < g.dw && pw >= 640 && ph >= 360 &&
			    g.dw % pw == 0 && g.dh % ph == 0 &&
			    (double)g.dw / pw <= 4.0 &&
			    fabs((double)pw / ph - (double)g.dw / g.dh) <=
			    (double)g.dw / g.dh * 0.005) {
				g.vw = pw & ~1u;
				g.vh = ph & ~1u;
				g.up = (g.dw + g.vw - 1) / g.vw;	/* 名义倍数，只用于探针/日志 */
			}
		}
		if (!g.vw) {
			g.vw = g.up ? g.dw / g.up : g.dw;
			g.vh = g.up ? g.dh / g.up : g.dh;
		}
		g.vw &= ~1u;
		g.vh &= ~1u;
		if (!g.vw || !g.vh) { g.vw = g.dw; g.vh = g.dh; g.up = 0; }
	} else {
		g.vw = sw ? sw : g.dw;
		g.vh = sh ? sh : g.dh;
		if (g.vw > g.dw) g.vw = g.dw;
		if (g.vh > g.dh) g.vh = g.dh;
		g.vw &= ~1u;
		g.vh &= ~1u;
		if (!g.vw || !g.vh) { g.vw = g.dw; g.vh = g.dh; }
		{
			double asp_t = (double)g.vw / g.vh;
			double asp_s = (double)g.dw / g.dh;

			if (!g.up || g.vw * g.up < g.dw || g.vh * g.up < g.dh ||
			    fabs(asp_t - asp_s) > asp_s * 0.005) {
				g.vw = g.dw;
				g.vh = g.dh;
			}
		}
	}
	/* 目标尺寸定了，真问一次内核：本机 primary plane 收不收 src≠dst。
	 * 这个能力**没有属性可读** —— min_scale/max_scale 是 struct drm_plane
	 * 的字段，只被 drm_atomic_helper_check_plane_state() 用：DE33（H616/
	 * sun50i）的 sun50i_h616_planes_quirks 把 .scaler_mask 设成 0，两者就
	 * 都留在 DRM_PLANE_NO_SCALING，src 一 != dst 就 -ERANGE（表现：声画
	 * 两条链都在跑、屏幕一帧不上 = 只有声音）。121 的 meson 是另一颗
	 * 驱动，能不能缩放不该由 play.sh 按 SoC 名字一刀切（以前就是
	 * DPUAUTO=0 硬关，等于把 121 的 DPU 放大也一起废掉）。
	 * 探针用「真要用」的配置做一次 ATOMIC_TEST_ONLY 提交：内核完整走
	 * 一遍 check 但不动硬件，不闪屏、不留状态。
	 */
	if (g.vw != g.dw || g.vh != g.dh) {
		int err = 0, can;

		can = g.atomic && plane_can_scale(g.vw, g.vh, &err);
		/* EACCES/EPERM 说明的不是"本机不能缩放"，而是"我们现在不是
		 * DRM master" —— display-adapt.timer 每 2 分钟跑一次 modeset，
		 * 那一瞬间把 master 抢走，探针正好撞上就会把能力永久判成 0。
		 * 一旦判成 0，整个播放期都退回 GL 渲整屏（3840x2160），
		 * Mali-G31 只有 ~17fps —— 实测就是 4K H.264 掉帧的真凶。
		 * 所以抢回 master 再探一次，只有真 -ERANGE/-EINVAL 才认输。 */
		if (!can && (err == EACCES || err == EPERM) &&
		    drmSetMaster(g.dfd) == 0) {
			g.master = 1;
			printf("GLOUT: 缩放探针被 EACCES 挡住（master 被抢），"
			       "重抢 master 后重探\n");
			err = 0;
			can = plane_can_scale(g.vw, g.vh, &err);
		}
		if (!can) {
			printf("GLOUT: 平面缩放探针失败（%s）：本机 primary plane "
			       "不收 src≠dst，%ux%u target 退回整屏，放大改由 GL 做\n",
			       err ? strerror(err) : "无 atomic", g.vw, g.vh);
			g.vw = g.dw;
			g.vh = g.dh;
			g.up = 0;
			g.up_ok = 0;
		} else {
			printf("GLOUT: 平面缩放探针 OK（%ux%u → %ux%u）\n",
			       g.vw, g.vh, g.dw, g.dh);
		}
	}
	printf("GLOUT: target %ux%u -> 屏 %ux%u（DPU %ux 放大%s）\n",
	       g.vw, g.vh, g.dw, g.dh, g.up,
	       g.up ? (g.autoup ? "，自动" : "") : "=0，GL 自己放大");
	g.gs = gbm_surface_create(g.gbm, g.vw, g.vh, GBM_FORMAT_XRGB8888,
				  GBM_BO_USE_SCANOUT | GBM_BO_USE_RENDERING);
	if (!g.gs) gdie("gbm_surface_create");
	g.dpy = eglGetDisplay((EGLNativeDisplayType)g.gbm);
	if (g.dpy == EGL_NO_DISPLAY) { printf("GLOUT: eglGetDisplay 失败\n"); return -1; }
	if (!eglInitialize(g.dpy, NULL, NULL)) {
		printf("GLOUT: eglInitialize 失败 0x%x\n", eglGetError());
		return -1;
	}
	eglBindAPI(EGL_OPENGL_ES_API);
	if (!eglChooseConfig(g.dpy, cfgattr, &g.cfg, 1, &ncfg) || ncfg < 1) {
		printf("GLOUT: eglChooseConfig 失败 n=%d\n", ncfg);
		return -1;
	}
	g.ctx = eglCreateContext(g.dpy, g.cfg, EGL_NO_CONTEXT, cattr);
	if (g.ctx == EGL_NO_CONTEXT) {
		printf("GLOUT: eglCreateContext 失败 0x%x\n", eglGetError());
		return -1;
	}
	g.surf = eglCreateWindowSurface(g.dpy, g.cfg, (EGLNativeWindowType)g.gs, NULL);
	if (g.surf == EGL_NO_SURFACE) {
		printf("GLOUT: eglCreateWindowSurface 失败 0x%x\n", eglGetError());
		return -1;
	}
	if (!eglMakeCurrent(g.dpy, g.surf, g.surf, g.ctx)) {
		printf("GLOUT: eglMakeCurrent 失败 0x%x\n", eglGetError());
		return -1;
	}
	/* EGL native fence：有它才能把「GPU 还没画完」交给 KMS 等，
	 * 省掉逐帧 glFinish（实测 720p pass1 的 glFinish 要 8.3ms，
	 * 其中大部分是等 GPU，本来可以流水到下一帧）。没有就退回 glFinish。
	 */
	{
		const char *e = eglQueryString(g.dpy, EGL_EXTENSIONS);

		if (e && strstr(e, "EGL_ANDROID_native_fence_sync")) {
			g.p_eglCreateSync = (PFNEGLCREATESYNCKHRPROC)
				eglGetProcAddress("eglCreateSyncKHR");
			g.p_eglDestroySync = (PFNEGLDESTROYSYNCKHRPROC)
				eglGetProcAddress("eglDestroySyncKHR");
			g.p_eglDupFenceFd = (PFNEGLDUPNATIVEFENCEFDANDROIDPROC)
				eglGetProcAddress("eglDupNativeFenceFDANDROID");
			if (g.p_eglCreateSync && g.p_eglDestroySync &&
			    g.p_eglDupFenceFd)
				g.nfence = 1;
		}
		printf("GLOUT: EGL native fence %s\n",
		       g.nfence ? "可用（不 glFinish，交给 KMS 等）"
				: "不可用（改走 GL fence 一帧流水）");
	}
	/* 没有 native fence 时用 GL fence 流水顶掉逐帧 glFinish：
	 * glFenceSync 只是往队列里插个标记，不需要任何 EGL 扩展，
	 * GLES3 就有。GLFIN=1 / GLPIPE=0 都能退回老的同步路径。 */
	g.pend_sbi = -1;
	g.pipe = !(g.nfence && !g.glfin);
	if (getenv("GLPIPE") && !atoi(getenv("GLPIPE")))
		g.pipe = 0;
	/* 上屏缓冲：优先 dma_heap（不吃连续 CMA），失败才留 gbm。
	 * 环深跟流水配套：流水把上屏滞后一帧（本帧画、交上一帧），
	 * 环深 3 时"正在画的"那块常常就是刚提交、还在被扫描的那块 ——
	 * 实测局部横条撕裂。环形里必须留出「正在画 / 待交 / 屏幕在扫 /
	 * 上上块」四块，故 pipe 时给 4。
	 */
	sb_init(g.pipe ? 4 : 3);
	printf("GLOUT: 上屏流水 %s（环深 %d）\n",
	       g.pipe ? "开（本帧入队，交上一帧）" : "关（逐帧 glFinish）", g.nsb);
	g.twopass = getenv("GL1PASS") ? 0 : 1;
	g.inited = 1;
	g.first = 1;
	printf("GLOUT: GL %s / 屏 %ux%u 渲染 %ux%u (%s)\n",
	       glGetString(GL_VERSION), g.dw, g.dh, g.vw, g.vh,
	       (g.vw == g.dw && g.vh == g.dh) ? "GPU 放大" : "DPU 放大");
	printf("GLOUT: 渲染器 %s (%s)\n", glGetString(GL_RENDERER),
	       glGetString(GL_VENDOR));
	return 0;
}

/* 源尺寸变了就把渲染 target 跟着改（换片、自适应分辨率）。
 * GBM surface 换尺寸只能重建：gbm_surface_destroy 会释放全部 bo，
 * 上面挂的 fb_id 必须一起删，否则内核对已释放的 GEM 还留着 fb 引用。
 */
static int ensure_surface(unsigned w, unsigned h)
{
	unsigned nw, nh, up = g.up;

	if (g.autoup) {
		/* 换片就是换源尺寸：720p 源能 3x、1080p/4K 源 2x，倍数得重算。
		 * target 永远由屏整除得来，所以这里不看 w/h 的绝对值。 */
		/* up_ok=0（本机 plane 不收 src≠dst，比如 DE33）时换片也
		 * 一律整屏 target：不然换到 720p 源会重算出一个 up=3，
		 * 内核帧帧 -ERANGE，屏幕又只剩声音。 */
		up = g.up_ok ? auto_up(w ? w : g.dw, h ? h : g.dh) : 0;
		if (!up) { nw = g.dw; nh = g.dh; }
		else { nw = (g.dw / up) & ~1u; nh = (g.dh / up) & ~1u; }
	} else {
		nw = w ? w : g.dw;
		nh = h ? h : g.dh;
		if (!up) return 0;
		if (nw > g.dw) nw = g.dw;
		if (nh > g.dh) nh = g.dh;
		if (nw * up < g.dw || nh * up < g.dh) { nw = g.dw; nh = g.dh; }
		nw &= ~1u;
		nh &= ~1u;
		if (!nw || !nh) { nw = g.dw; nh = g.dh; }
	}
	if (nw == g.vw && nh == g.vh) { g.up = up; return 0; }
	/* 差距 10% 以内不值得重建：recreate 要丢两帧 */
	if (abs((int)nw - (int)g.vw) * 10 < (int)g.vw &&
	    abs((int)nh - (int)g.vh) * 10 < (int)g.vh)
		return 0;
	{
		int i;

		for (i = 0; i < g.nfly; i++) {
			uint32_t *slot = gbm_bo_get_user_data(g.fly[i]);

			if (slot && *slot) { drmModeRmFB(g.dfd, *slot); *slot = 0; }
		}
	}
	eglMakeCurrent(g.dpy, EGL_NO_SURFACE, EGL_NO_SURFACE, EGL_NO_CONTEXT);
	eglDestroySurface(g.dpy, g.surf);
	gbm_surface_destroy(g.gs);
	g.gs = gbm_surface_create(g.gbm, nw, nh, GBM_FORMAT_XRGB8888,
				  GBM_BO_USE_SCANOUT | GBM_BO_USE_RENDERING);
	if (!g.gs) { printf("GLOUT: 重建 gbm_surface 失败\n"); return -1; }
	g.surf = eglCreateWindowSurface(g.dpy, g.cfg,
					(EGLNativeWindowType)g.gs, NULL);
	if (g.surf == EGL_NO_SURFACE) {
		printf("GLOUT: 重建 egl surface 失败 0x%x\n", eglGetError());
		return -1;
	}
	if (!eglMakeCurrent(g.dpy, g.surf, g.surf, g.ctx)) {
		printf("GLOUT: 重建后 makeCurrent 失败 0x%x\n", eglGetError());
		return -1;
	}
	g.vw = nw;
	g.vh = nh;
	g.up = up;
	g.first = 1;	/* 老 fb 都删了，下一帧必须 SetCrtc 重新点名 */
	printf("GLOUT: 渲染 target 改为 %ux%u（源 %ux%u → 屏 %ux%u，DPU %ux%s）\n",
	       nw, nh, w, h, g.dw, g.dh, up, g.autoup ? " 自动" : "");
	return 0;
}

/* LUT 纹理上传 + 采样参数（初始化一次；SEI 峰值后到时重建也走这条） */
/* 抖动噪声贴图：128x128 R8，NEAREST+REPEAT，命中纹理缓存基本免费。
 * 内容用 LCG 生成成"蓝噪声近似"（打散 + 固定种子），不做逐帧变化——
 * 抖动只为了打散 8bit 色带，逐帧变化反而会闪。
 */
static void noise_upload(void)
{
	unsigned char n[128 * 128];
	unsigned i, x = 12345;

	for (i = 0; i < sizeof(n); i++) {
		x = x * 1103515245u + 12345u;
		/* 三角分布：两个均匀相加，均值 0.5，比纯均匀少一半的抖动能量 */
		unsigned a = (x >> 16) & 0xff, b = (x >> 8) & 0xff;

		n[i] = (unsigned char)((a + b) >> 1);
	}
	glGenTextures(1, &g.tex_noise);
	glBindTexture(GL_TEXTURE_2D, g.tex_noise);
	glPixelStorei(GL_UNPACK_ALIGNMENT, 1);
	glTexImage2D(GL_TEXTURE_2D, 0, GL_R8, 128, 128, 0, GL_RED,
		     GL_UNSIGNED_BYTE, n);
	glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_NEAREST);
	glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_NEAREST);
	glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_REPEAT);
	glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_REPEAT);
	glPixelStorei(GL_UNPACK_ALIGNMENT, 4);
}

static void lut_upload(const float *lut)
{
	glBindTexture(GL_TEXTURE_2D, g.tex_lut);
	if (getenv("GLLUT8")) {
		unsigned char l8[256 * 4];
		int i;

		for (i = 0; i < 256; i++) {
			float g8 = lut[i * 4 + 1] * (255.0f / 4.0f);

			l8[i * 4 + 0] = (unsigned char)(lut[i * 4 + 0] * 255.0f + 0.5f);
			l8[i * 4 + 1] = (unsigned char)(g8 < 0 ? 0 : g8 > 255 ? 255 : g8 + 0.5f);
			l8[i * 4 + 2] = 0;
			l8[i * 4 + 3] = 255;
		}
		glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA8, 256, 1, 0, GL_RGBA,
			     GL_UNSIGNED_BYTE, l8);
	} else
		glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA32F, 256, 1, 0, GL_RGBA,
			     GL_FLOAT, lut);
	glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_LINEAR);
	glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_LINEAR);
	glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
	glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
}

/* GL 这条路径在开流前就把 LUT 建好了，而 maxCLL 往往跟着第一帧的 SEI 才到。
 * 峰值一变就重建表 + 重拟多项式（uPc/uPg 每帧都上传，不用另外处理），
 * 否则整片都在按兜底的 1000 压。每帧两次比较的代价。
 */
static void tm_peak_sync(void)
{
	float lut[256 * 4];
	double p;

	if (!tp_sat_env && g_cm.primaries != tp_pri) {
		double s;

		tp_pri = g_cm.primaries;
		s = tp.on ? hc_sat_from_primaries(tp_pri, 0.90) : 1.0;
		if (fabs(s - tp.sat) > 0.001) {
			tp.sat = s;
			build_lut(lut);
			lut_upload(lut);
			printf("GLOUT: 色域 -> %s，sat=%.2f，LUT 重建\n",
			       cm_gamut(), tp.sat);
		}
	}
	/* VUI/位深后到（GL 在开流前就建好表）：SDR↔HDR 判定可能整片翻过来，
	 * 不重建就会一直按错的开关跑。 */
	if (g_cm.transfer != tp_tf_used || g_cm.bit_depth != tp_bd_used) {
		struct hdrcolor c;

		build_lut(lut);
		lut_upload(lut);
		c = tp_hc();
		printf("GLOUT: VUI 后到 tf=%d bd=%d → TM %s，LUT 重建\n",
		       g_cm.transfer, g_cm.bit_depth, c.on ? "on" : "off");
	}
	if (tp_peak_env)
		return;
	p = csig_peak();
	if (p <= 0.0 || fabs(p - tp_peak_used) <= 0.5)
		return;
	build_lut(lut);
	lut_upload(lut);
	printf("GLOUT: 内容峰值 -> %.0fnits(sei)，LUT 重建\n", tp.src_peak);
}

/* ---------- GL 资源（懒初始化） ---------- */
static int glout_gl_init(void)
{
	float lut[256 * 4];
	const float verts[] = {-1, -1, 1, -1, -1, 1, 1, 1};

	build_lut(lut);
	build_fsv();
	{
		const char *v = getenv("GLFS");
		int k = v ? atoi(v) : 0;

		if (k < 0 || k > 17) k = 0;
		/* GLFS 没显式指定时，默认用 17 而不是 0（FS）：两者着色公式
		 * 逐项相同（uGm 顺序、uSat、噪声抖动全都一样），唯一差别是
		 * LUT 采样 —— FS 走 texture(uLut, y8/255) 的 LINEAR 过滤，而
		 * RGBA32F 的线性过滤在 Mali-G31 上是**软件模拟**，一帧 18ms
		 * （1080p60 直接丢帧）；17 是两次 texelFetch + mix（整数寻址
		 * 硬件直取，缩放时仍保留小数级插值，12 只有整级量化）。
		 * SDR 透传那条还有更省的 prog_lean（FSV[14]）。
		 * 想 A/B 老行为：GLFS=0。 */
		if (!v) k = 17;
		g.prog = mk_prog(VS, FSV[k]);
		g.glfs_set = v != NULL;
		printf("GLOUT: FS 变体 %d\n", k);
		/* SDR 透传快路径：tm off 时 LUT 恒等、uGm 单位阵、sat=1，
		 * FSV[14] 逐像素等价，省掉 uLut 采样（RGBA32F 线性过滤在
		 * Mali-G31 上软件模拟，一帧要 18ms，1080p60 只能丢帧）。 */
		g.prog_lean = mk_prog(VS, FSV[14]);
	}
	glGenVertexArrays(1, &g.vao);
	glBindVertexArray(g.vao);
	glGenBuffers(1, &g.vbo);
	glBindBuffer(GL_ARRAY_BUFFER, g.vbo);
	glBufferData(GL_ARRAY_BUFFER, sizeof(verts), verts, GL_STATIC_DRAW);
	glEnableVertexAttribArray(0);
	glVertexAttribPointer(0, 2, GL_FLOAT, GL_FALSE, 2 * sizeof(float), (void *)0);
	glGenTextures(1, &g.tex_lut);
	lut_upload(lut);
	noise_upload();
	g.tex_y = 0;
	g.tex_c = 0;
	return 0;
}

/* ---- CPU 上传回退 ---------------------------------------------------
 * panfrost 对线性 NV12 的 stride 要求 16 字节对齐；cedrus 的 bytesperline
 * 是 ALIGN(w,16)，但 w 本身不是 16 的倍数时（如 404），驱动给的 bpl 就是
 * 404，EGLImage 直接被拒（"rejecting image due to unsupported offset or
 * stride alignment"、eglCreateImageKHR 回 0x3003）。这种片子只能 mmap
 * 自己搬：GLES3 有 UNPACK_ROW_LENGTH，按真实 pitch 逐行上传即可，不用
 * 中间 buffer 重排。代价是每帧一次 CPU→GPU 拷贝（小分辨率可忽略）。
 */
static int g_dbg = -1;
#define DBG(...) do { if (g_dbg < 0) g_dbg = getenv("GLOUTDBG") ? 1 : 0; \
	if (g_dbg) { printf(__VA_ARGS__); fflush(stdout); } } while (0)

/* CPU 纹理宽度按 128 对齐（色度自然 64 对齐）。
 * 实测（722a7091.mp4 720x960 R8 pitch=720）：panfrost 对线宽不是 64 倍数的
 * R8/RG8 纹理，glTexSubImage2D/glTexImage2D 往纹理 BO 里搬时会按更大的
 * 步长写，写到 BO 尾直接 SIGSEGV（BO 0xaf000=700*1024，第 700 行越界）。
 * 1920x1080（&63==0）同一条 CPU 上传路径完全正常。补齐到 128 后色度宽度
 * 也是 64 的倍数，采样时用 uniform uTexU=w/padw 把 UV 缩回来。 */
#define CPU_WPAD(w) (((w) + 127u) & ~127u)

static GLuint tex_cpu_make(unsigned w, unsigned h, int chroma)
{
	GLuint t;

	glGenTextures(1, &t);
	glBindTexture(GL_TEXTURE_2D, t);
	glPixelStorei(GL_UNPACK_ALIGNMENT, 1);
	if (chroma)
		glTexImage2D(GL_TEXTURE_2D, 0, GL_RG8, w, h, 0, GL_RG,
			     GL_UNSIGNED_BYTE, NULL);
	else
		glTexImage2D(GL_TEXTURE_2D, 0, GL_R8, w, h, 0, GL_RED,
			     GL_UNSIGNED_BYTE, NULL);
	glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_LINEAR);
	glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_LINEAR);
	glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
	glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
	glPixelStorei(GL_UNPACK_ALIGNMENT, 4);
	return t;
}

/* chroma=1 时 w/h 是色度的（w/2, h/2），pitch 仍是字节/行（GR88 = 2 字节）
 * off 是平面在 dmabuf 里的字节偏移（NV12 单 fd：Y 在 0，UV 在 ysize）。
 *
 * 不要用 GL_UNPACK_ROW_LENGTH 直接传非紧凑的 pitch：panfrost 那条
 * 非紧凑上传路径会按错的步长往纹理 BO 里写，写到 BO 尾就 SIGSEGV
 * （722a7091.mp4 720x960 R8 pitch=720，起播几帧后栈在 gallium memcpy:
 *  BO 0xaf000=700*1024，目的步长按 1024 算，第 700 行越界）。
 * 这里自己按行搬成紧凑 buffer，再用默认（ROW_LENGTH=0）上传，代价
 * 一帧一次 0.7MB memcpy（小分辨率忽略）。 */
static int tex_cpu_upload(GLuint t, int fd, unsigned w, unsigned h,
			  unsigned pitch, unsigned off, int chroma, unsigned wpad)
{
	unsigned bpp = chroma ? 2u : 1u;
	unsigned tight = w * bpp;
	unsigned dstride = wpad * bpp;
	size_t len = (size_t)off + (size_t)pitch * h;
	unsigned char *p, *buf = NULL;
	unsigned y;

	p = mmap(NULL, len, PROT_READ, MAP_SHARED, fd, 0);
	if (p == MAP_FAILED)
		return -1;
	glBindTexture(GL_TEXTURE_2D, t);
	DBG("DBG: upload t=%u %ux%u pad=%u pitch=%u off=%u c=%d\n",
	    t, w, h, wpad, pitch, off, chroma);
	if (pitch != tight || wpad != w) {
		buf = calloc((size_t)dstride, h);
		if (!buf) {
			munmap(p, len);
			return -1;
		}
		for (y = 0; y < h; y++)
			memcpy(buf + (size_t)y * dstride,
			       p + off + (size_t)y * pitch, tight);
	}
	glPixelStorei(GL_UNPACK_ALIGNMENT, 1);
	glPixelStorei(GL_UNPACK_ROW_LENGTH, 0);
	glTexSubImage2D(GL_TEXTURE_2D, 0, 0, 0, wpad, h,
			chroma ? GL_RG : GL_RED, GL_UNSIGNED_BYTE,
			buf ? buf : p + off);
	glPixelStorei(GL_UNPACK_ALIGNMENT, 4);
	free(buf);
	munmap(p, len);
	return 0;
}

/* dmabuf → EGLImage → 纹理 */
static GLuint import_tex(int fd, unsigned w, unsigned h, unsigned pitch,
			 uint32_t fourcc, void **oimg, unsigned off)
{
	PFNEGLCREATEIMAGEKHRPROC create_image =
		(PFNEGLCREATEIMAGEKHRPROC)eglGetProcAddress("eglCreateImageKHR");
	pfn_image_tex target_tex = (pfn_image_tex)eglGetProcAddress("glEGLImageTargetTexture2DOES");
	EGLint attr[16];
	int n = 0;
	EGLImageKHR img;
	GLuint tex;

	if (!create_image || !target_tex) {
		printf("GLOUT: eglGetProcAddress 缺函数 create_image=%p target_tex=%p\n",
		       (void *)create_image, (void *)target_tex);
		return 0;
	}
	attr[n++] = EGL_WIDTH; attr[n++] = (EGLint)w;
	attr[n++] = EGL_HEIGHT; attr[n++] = (EGLint)h;
	attr[n++] = EGL_LINUX_DRM_FOURCC_EXT; attr[n++] = (EGLint)fourcc;
	attr[n++] = EGL_DMA_BUF_PLANE0_FD_EXT; attr[n++] = fd;
	attr[n++] = EGL_DMA_BUF_PLANE0_OFFSET_EXT; attr[n++] = (EGLint)off;
	attr[n++] = EGL_DMA_BUF_PLANE0_PITCH_EXT; attr[n++] = (EGLint)pitch;
	attr[n++] = EGL_NONE;
	img = create_image(g.dpy, EGL_NO_CONTEXT, EGL_LINUX_DMA_BUF_EXT,
			   NULL, attr);
	if (img == EGL_NO_IMAGE_KHR) {
		printf("GLOUT: import %08x %ux%u pitch=%u off=%u 失败 0x%x\n",
		       fourcc, w, h, pitch, off, eglGetError());
		return 0;
	}
	glGenTextures(1, &tex);
	glBindTexture(GL_TEXTURE_2D, tex);
	target_tex(GL_TEXTURE_2D, (void *)img);
	glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_LINEAR);
	glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_LINEAR);
	glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
	glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
	if (oimg) *oimg = (void *)img;
	return tex;
}

/* 换分辨率/缓存满：扔掉所有导入的纹理 */
static void drop_tex(void)
{
	int i;

	PFNEGLDESTROYIMAGEKHRPROC destroy_image =
		(PFNEGLDESTROYIMAGEKHRPROC)eglGetProcAddress("eglDestroyImageKHR");

	for (i = 0; i < g.ntc; i++) {
		if (g.tc[i].ty) glDeleteTextures(1, &g.tc[i].ty);
		if (g.tc[i].tc) glDeleteTextures(1, &g.tc[i].tc);
		/* 关键：先删纹理再销毁 img，dma_buf 引用才会真正释放 */
		if (destroy_image) {
			if (g.tc[i].ey) destroy_image(g.dpy, (EGLImageKHR)g.tc[i].ey);
			if (g.tc[i].ec) destroy_image(g.dpy, (EGLImageKHR)g.tc[i].ec);
		}
		g.tc[i].ey = g.tc[i].ec = NULL;
	}
	g.ntc = 0;
	g.tex_y = g.tex_c = 0;
}

/* seek 后 dmabuf fd 全换了一批：把旧纹理扔掉，按新 fd 重新导入。
 * GL 上下文/EGLDisplay/DRM 都不动，所以屏幕不会黑。
 */
/* 给自检/上层看的统计：片元（含 glFinish 的绘制）累计与峰值、swap 累计 */
void glout_stats(double *draw_sum, double *draw_max, double *swap_sum,
		 unsigned *frames)
{
	if (draw_sum) *draw_sum = g.t_sum;
	if (draw_max) *draw_max = g.t_max;
	if (swap_sum) *swap_sum = g.tsum;
	if (frames) *frames = g.frames;
}

/* 上屏质量：提交了多少次、真上屏多少帧、是不是 master。
 * 调用方（播放器的 PERF 行）必须两者都报：只报成功次数时，
 * 「一帧都没上屏」和「上屏很慢」在数字上长得一模一样。
 */
/* 屏幕模式：PLAY 汇总里的 screen=WxH@Hz 以前在 gl 后端恒为 0x0@0
 * （只有 drm 后端填过），于是一张「看不出放的是哪个模式」的汇总表 ——
 * 4K 片源到底有没有真上 4K、刷新率有没有对上片源，全看不见。
 */
void glout_mode_info(unsigned *dw, unsigned *dh, unsigned *refresh)
{
	if (dw) *dw = g.dw;
	if (dh) *dh = g.dh;
	if (refresh) *refresh = g.dw ? (unsigned)(mode_fps(&g.mode) + 0.5) : 0;
}

void glout_present_stats(long *sub, unsigned *shown, long *drops, int *master)
{
	if (sub) *sub = g.sub;
	if (shown) *shown = (unsigned)g.presented;
	if (drops) *drops = g.drops;
	if (master) *master = g.master;
}

/* 把流水里那一帧真正交出去。
 * 流水的代价是「屏上永远差一帧」——只要有下一帧来接力，差一帧看不出来；
 * 但 EOS、暂停、seek、关窗这类"没有下一帧"的时刻必须显式收尾，否则
 * 最后一帧永远上不了屏（暂停后停在倒数第二帧 = 看完一集往回退一格）。
 */
void glout_flush_pending(void)
{
	if (!g.inited || !g.pipe || g.pend_sbi < 0)
		return;
	if (g.pend_sync) {
		glClientWaitSync(g.pend_sync, GL_SYNC_FLUSH_COMMANDS_BIT,
				 1000000000ULL);
		glDeleteSync(g.pend_sync);
		g.pend_sync = NULL;
	}
	if (present_atomic(g.sb[g.pend_sbi].fb, -1, g.pend_sbi) == 0)
		g.presented++;
	else
		present_fail("dma_heap 环");
	g.pend_sbi = -1;
}

/* 采样栅栏：把「GPU 还在读这张 dmabuf」这件事等掉，而不是拿帧数去赌。
 *
 * 用途收窄了：现在只为 cap_fill_black() 服务（CAPBLACK=1 才走），即「CPU 要
 * 往 GPU 正在采样的那块 capbuf 里写」之前必须先等干净。GPU 的采样指令没有
 * native fence 可查（EGL_ANDROID_native_fence_sync 在 125 上不可用），
 * HOLDREC=n 又只是把回收往后拖 n 帧、帧率一抖就漏，所以直接问 GL：
 * pend_sync 覆盖最近一次绘制，glFinish 兜住其余采样指令。
 *
 * 注意别把它当 4K 花屏的解法 —— 花点是 memset 本身填进去的 16/128（默认已
 * 关掉 cap_fill_black），不是撞车撞出来的。这里只保证开着 CAPBLACK 时不再
 * 额外制造「CPU 写 / GPU 读」的竞争。见 mpvdebug.md §17。
 */
void glout_wait_sampling(void)
{
	if (!g.inited)
		return;
	if (g.pend_sync) {
		/* 只等不清：pend_sync 的删除/present 由 glout_flush_pending 或
		 * 下一次 glout_frame 负责，这里动它会打乱上屏流水。 */
		glClientWaitSync(g.pend_sync, GL_SYNC_FLUSH_COMMANDS_BIT,
				 1000000000ULL);
	}
	glFinish();
}

void glout_reset(void)
{
	if (!g.inited) return;
	glout_flush_pending();	/* seek 前把旧内容交出去，别把它带进新会话 */
	drop_tex();
}

/* 帧级性能结论。故意不打印 fps：fps 是下面四个量的商，看商看不出病因。 */
void glout_perf_print(void)
{
	if (!g.frames) return;
	printf("--- GLOUT 性能（%u 帧, 周期 %.3f ms）---\n", g.frames, g.vbl_ms);
	ps_print(&g.h_draw);
	ps_print(&g.h_swap);
	ps_print(&g.h_flip);
	if (g.h_flip.n) {
		long miss = (long)g.h_flip.over;

		printf("PERF flip  vblank miss %ld 次 / %ld 次翻页 (%.1f%%)"
		       "，最大迟到 %.2f ms = %.2f 个周期\n",
		       miss, g.h_flip.n, 100.0 * miss / g.h_flip.n,
		       g.h_flip.maxv, g.vbl_ms > 0 ? g.h_flip.maxv / g.vbl_ms : 0);
	}
	ps_print(&g.h_int);
	if (g.pipe)
		printf("PERF 流水  交上一帧时 fence 已就绪 %lu 次 / 需真等 %lu 次"
		       "%s\n", g.n_pipe_ok, g.n_pipe_wait,
		       g.n_pipe_wait > g.n_pipe_ok / 4 ?
		       "  ← 真等偏多：渲染跑输片源，该压 pass1 尺寸" : "");
	printf("PERF 上屏 %ld 帧 / 提交 %ld 帧（丢弃 %ld）%s\n",
	       g.presented, g.sub, g.drops,
	       g.presented ? "" : "  ← 一帧都没上屏，屏幕不会变！");
	if (!g.presented && g.sub)
		printf("GLOUT: 全部帧丢弃%s\n",
		       g.master ? "" : "（本进程不是 DRM master，见上面那行）");
}

/* 上屏前抓一帧（GLDUM=/tmp/x.ppm），用来核对色调映射对不对。
 * GLDUM_AT=n 抓第 n 帧（默认 0 = 首帧）：字幕、OSD 这类只在片中出现的
 * 东西首帧看不到，抓早了等于白抓。 */
static void dump_frame(void)
{
	const char *p = getenv("GLDUM");
	static int done;
	static long want = -1;
	/* GLDUM_N=n：从 GLDUM_AT 起连续抓 n 帧（同名 .1 .2 …），
	 * 用来一次跑完拿到一串渲染结果，不用一帧跑一遍播放器。 */
	static long nleft = -1;
	unsigned char *buf;
	FILE *f;
	unsigned x, y;

	if (!p || !g.dw || !g.dh) return;
	if (want < 0) {
		const char *e = getenv("GLDUM_AT");

		want = (e && *e) ? atol(e) : 0;
	}
	if (nleft < 0)
		nleft = getenv("GLDUM_N") ? atol(getenv("GLDUM_N")) : 1;
	if (g.sub < (unsigned)want) return;
	if (done && nleft <= 0) return;
	buf = malloc((size_t)g.vw * g.vh * 4);
	if (!buf) return;
	glReadPixels(0, 0, g.vw, g.vh, GL_RGBA, GL_UNSIGNED_BYTE, buf);
	{
		char nm[512];
		long seq = (long)g.sub - want;

		if (seq <= 0)
			snprintf(nm, sizeof(nm), "%s", p);
		else
			snprintf(nm, sizeof(nm), "%s.%ld", p, seq);
		f = fopen(nm, "wb");
		if (f) printf("GLOUT: 抓帧 n=%ld → %s\n", (long)g.sub, nm);
	}
	if (!f) { free(buf); return; }
	done = 1;
	nleft--;
	fprintf(f, "P6\n%u %u\n255\n", g.vw, g.vh);
	/* glReadPixels 永远从 FBO 左下角起读，而 PPM/PNG 是自上而下。
	 * gbm 的缓冲是 bottom-up，读出来反着 → 必须倒序写。
	 * dma_heap 的缓冲是 top-down（RT 也被 uFlip 镜像过），读出来就是
	 * 正序 → 不能再翻，否则导出图上下颠倒。
	 */
	for (y = 0; y < g.vh; y++) {
		size_t row = g_yflip < 0 ? y : (size_t)(g.vh - 1 - y);
		unsigned char *r = buf + row * g.vw * 4;

		for (x = 0; x < g.vw; x++) fwrite(r + x * 4, 1, 3, f);
	}
	fclose(f);
	free(buf);
	printf("GLOUT: 抓帧 → %s (%ux%u)\n", p, g.vw, g.vh);
}

static void flip_handler(int fd, unsigned seq, unsigned sec, unsigned usec, void *data)
{
	(void)fd; (void)seq; (void)sec; (void)usec;
	/* atomic 提交的 user_data 是 commit 时给的指针；万一没给（NULL），
	 * 这里绝不能写 —— 一写就是段错误，整链重启闪屏。
	 */
	if (data) *(int *)data = 1;
}

/* 把 DRM fd 上堆积的事件（主要是 page-flip 完成）读掉、扔掉。
 * 为什么必须有：不等 flip 时（nowait）我们从不 read 这个 fd，内核给每个
 * file_priv 的事件缓冲（event_space，4KB）填满之后 drm_event_reserve_init
 * 直接返回 -ENOMEM —— 表现就是「原子提交连续失败：Cannot allocate memory」，
 * 画面定格在最后一帧、解码还在跑。实测 128 帧左右必犯，14 秒的片子后半段
 * 全程不上屏。drain 一次就恢复，代价是几次 poll(0)。
 */
static void drain_events(void)
{
	drmEventContext ev;
	struct pollfd p = {g.dfd, POLLIN, 0};
	int guard = 0;

	memset(&ev, 0, sizeof ev);
	ev.version = DRM_EVENT_CONTEXT_VERSION;
	ev.page_flip_handler = flip_handler;
	while (guard++ < 256) {
		p.revents = 0;
		if (poll(&p, 1, 0) <= 0)
			break;
		if (p.revents & (POLLERR | POLLHUP | POLLNVAL))
			break;
		if (drmHandleEvent(g.dfd, &ev) != 0)
			break;
	}
	g.flip_done = 0;
}

static void wait_flip_to(int ms)
{
	drmEventContext ev;

	memset(&ev, 0, sizeof(ev));
	ev.version = DRM_EVENT_CONTEXT_VERSION;
	ev.page_flip_handler = flip_handler;
	g.flip_done = 0;
	/* 硬截止：原来只看 poll 的返回值，一旦 DRM fd 永久可读（事件被暂停/
	 * 冻住时丢掉、或 CRTC 上挂着一条不属于本进程的 flip），poll 立刻返回
	 * >0、drmHandleEvent 又拿不到 flip 事件，这里就死转不出来了 ——
	 * 实测 resume 后卡死在这，画面冻住而进程 CPU 才 3%。
	 * 现在按墙钟限总等待，出错立即返回，由调用方走 SetCrtc 兜底。
	 */
	{
		double t0 = now_s();

		while (!g.flip_done) {
			struct pollfd p = {g.dfd, POLLIN, 0};
			double left = ms - (now_s() - t0) * 1000.0;
			int pr;

			if (left <= 0) break;
			pr = poll(&p, 1, (int)left);
			if (pr <= 0) break;
			if (p.revents & (POLLERR | POLLHUP | POLLNVAL)) break;
			if (drmHandleEvent(g.dfd, &ev) != 0) break;
		}
	}
}

static void wait_flip(void)
{
	wait_flip_to(200);
}

/* 一次上屏的两笔账：
 *   flip 延迟 = 请求翻页 → flip 完成事件。翻页只会落在某个 vblank 边界上，
 *     所以正常值 ≤ 1 个周期；超过 1.5 周期说明这一帧没赶上最近那个 vblank，
 *     也就是真正意义上的 vblank miss（不是"fps 低"，是"交晚了"）。
 *   intv = 两次真正上屏的间隔。24fps@60 应该只有 33.3/50.0 两个峰；出现
 *     16.7 说明某些帧被重复扫了，出现 66.7 说明漏了一个槽。
 */
static void record_flip(double t_req)
{
	double now = now_s(), ms = (now - t_req) * 1000.0;

	ps_add(&g.h_flip, ms);
	if (g.latch_have) ps_add(&g.h_int, (now - g.t_latch_prev) * 1000.0);
	g.t_latch_prev = now;
	g.latch_have = 1;
}

/* GBM 前缓冲 → fb_id（每种 bo 复用） */
static uint32_t bo_to_fb(struct gbm_bo *bo)
{
	uint32_t handles[4] = {0}, pitches[4] = {0}, offsets[4] = {0};
	int fd = gbm_bo_get_fd(bo), ret;
	uint32_t fb = 0;
	uint64_t mod = gbm_bo_get_modifier(bo), mods[4] = {mod, 0, 0, 0};
	uint32_t flags;

	if (fd < 0) return 0;
	if (drmPrimeFDToHandle(g.dfd, fd, &handles[0]) != 0) {
		printf("GLOUT: prime fd->handle 失败: %s\n", strerror(errno));
		close(fd);
		return 0;
	}
	close(fd);
	pitches[0] = gbm_bo_get_stride(bo);
	flags = (mod == DRM_FORMAT_MOD_LINEAR || mod == 0x00ffffffffffffffULL) ?
		DRM_MODE_FB_MODIFIERS : 0;
	/* fb 尺寸 = bo 尺寸 = 渲染 target。比 CRTC 小就是 DPU 硬件放大，
	 * 比它大就是硬件缩小（源比屏大时老路径也在用），两种都免费。
	 */
	ret = drmModeAddFB2WithModifiers(g.dfd, g.vw, g.vh,
					 DRM_FORMAT_XRGB8888, handles, pitches,
					 offsets, mods, &fb, flags);
	if (ret && !(flags & DRM_MODE_FB_MODIFIERS))
		ret = drmModeAddFB2(g.dfd, g.vw, g.vh, DRM_FORMAT_XRGB8888,
				    handles, pitches, offsets, &fb, 0);
	if (ret) {
		printf("GLOUT: AddFB2 失败: %s\n", strerror(errno));
		return 0;
	}
	return fb;
}

/* ---------- scanout 环：按 dma_heap/system 分，不走 gbm ---------- */
#include <linux/dma-heap.h>
#ifndef DMA_HEAP_IOCTL_ALLOC
#define DMA_HEAP_IOCTL_ALLOC _IOWR('H', 0x0, struct dma_heap_allocation_data)
#endif

static void sb_release(void)
{
	int i;

	for (i = 0; i < g.nsb; i++) {
		struct sbuf *b = &g.sb[i];
		PFNEGLDESTROYIMAGEKHRPROC di =
			(PFNEGLDESTROYIMAGEKHRPROC)
			eglGetProcAddress("eglDestroyImageKHR");

		if (b->fbo) glDeleteFramebuffers(1, &b->fbo);
		if (b->tex) glDeleteTextures(1, &b->tex);
		if (b->img && di) di(g.dpy, b->img);
		if (b->fb) drmModeRmFB(g.dfd, b->fb);
		if (b->handle) drmCloseBufferHandle(g.dfd, b->handle);
		if (b->fd >= 0) close(b->fd);
		if (b->ofd >= 0) close(b->ofd);
		memset(b, 0, sizeof(*b));
		b->fd = -1;
		b->ofd = -1;
	}
	g.nsb = 0;
}

static uint32_t sb_to_fb(struct sbuf *b, unsigned w, unsigned h, unsigned pitch)
{
	uint32_t pitches[4] = {pitch, 0, 0, 0}, offsets[4] = {0}, handles[4];
	uint32_t fb = 0;
	int ret;

	if (drmPrimeFDToHandle(g.dfd, b->fd, &b->handle) != 0) {
		printf("GLOUT: sb prime fd->handle 失败: %s\n", strerror(errno));
		return 0;
	}
	handles[0] = b->handle;
	ret = drmModeAddFB2(g.dfd, w, h, DRM_FORMAT_XRGB8888, handles,
			    pitches, offsets, &fb, 0);
	if (ret) {
		uint64_t mods[4] = {DRM_FORMAT_MOD_LINEAR, 0, 0, 0};

		ret = drmModeAddFB2WithModifiers(g.dfd, w, h, DRM_FORMAT_XRGB8888,
						 handles, pitches, offsets, mods,
						 &fb, DRM_MODE_FB_MODIFIERS);
	}
	if (ret) {
		printf("GLOUT: sb AddFB2 失败: %s\n", strerror(errno));
		return 0;
	}
	return fb;
}

/* 分 n 块 vw x vh 的 XRGB8888，导入成纹理 + FBO + fb。失败就返回 0，
 * 上层退回 gbm（小分辨率下 gbm 本来就够用，不必为它冒风险）。
 */
static int sb_init(int n)
{
	unsigned w = g.vw, h = g.vh, pitch = w * 4;
	struct dma_heap_allocation_data a;
	int hfd, i;
	/* CMA 系优先：sun4i-drm 的 GEM 走 drm_gem_cma_prime_import，
	 * 只接受物理连续的 sg_table；system heap 是普通页，import 一律 EINVAL。
	 * reserved 实测 2560x1440 能连开 3 块（gbm/dumb 只能 2 块）。
	 */
	static const char *heaps[] = {
		"/dev/dma_heap/reserved",
		"/dev/dma_heap/default_cma_region",
	};

	if (g.nsb || !n) return g.nsb;
	if (n > (int)(sizeof(g.sb) / sizeof(g.sb[0])))
		n = (int)(sizeof(g.sb) / sizeof(g.sb[0]));
	for (i = 0; i < (int)(sizeof(heaps) / sizeof(heaps[0])); i++) {
		int k;

		hfd = open(heaps[i], O_RDWR);
		if (hfd < 0) continue;
		for (k = 0; k < n; k++) {
			struct sbuf *b = &g.sb[k];

			memset(&a, 0, sizeof(a));
			a.len = (uint64_t)pitch * h;
			a.fd_flags = O_RDWR;
			if (ioctl(hfd, DMA_HEAP_IOCTL_ALLOC, &a)) {
				printf("GLOUT: %s 分配第 %d 块 %uKB: %s\n",
				       heaps[i], k, (unsigned)(a.len >> 10),
				       strerror(errno));
				break;
			}
			b->fd = (int)a.fd;
			b->ofd = -1;
			b->tex = import_tex(b->fd, w, h, pitch,
					    DRM_FORMAT_XRGB8888, &b->img, 0);
			if (!b->tex) {
				printf("GLOUT: %s 第 %d 块导入 EGLImage 失败\n",
				       heaps[i], k);
				close(b->fd);
				b->fd = -1;
				break;
			}
			/* import 成不成功只能靠 DRM 说了算：system heap 的页
			 * 不连续，sun4i-drm 的 GEM 直接 EINVAL。
			 */
			b->fb = sb_to_fb(b, w, h, pitch);
			if (!b->fb) {
				glDeleteTextures(1, &b->tex);
				b->tex = 0;
				{
					PFNEGLDESTROYIMAGEKHRPROC di =
						(PFNEGLDESTROYIMAGEKHRPROC)
						eglGetProcAddress("eglDestroyImageKHR");

					if (di) di(g.dpy, b->img);
				}
				b->img = NULL;
				close(b->fd);
				b->fd = -1;
				break;
			}
			glGenFramebuffers(1, &b->fbo);
			glBindFramebuffer(GL_FRAMEBUFFER, b->fbo);
			glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0,
					       GL_TEXTURE_2D, b->tex, 0);
			if (glCheckFramebufferStatus(GL_FRAMEBUFFER) !=
			    GL_FRAMEBUFFER_COMPLETE) {
				printf("GLOUT: %s 第 %d 块 FBO 不完整\n",
				       heaps[i], k);
				glBindFramebuffer(GL_FRAMEBUFFER, 0);
				break;
			}
			g.nsb++;
		}
		glBindFramebuffer(GL_FRAMEBUFFER, 0);
		close(hfd);
		if (g.nsb >= n) break;
		if (g.nsb) {	/* 半截也不行：整环一起清，换下一个 heap */
			printf("GLOUT: %s 只够 %d/%d 块，换下一个 heap\n",
			       heaps[i], g.nsb, n);
			sb_release();
		}
	}
	if (!g.nsb) {
		printf("GLOUT: 没有能 import 的 dma_heap，退回 gbm scanout\n");
		return 0;
	}
	if (g.nsb < n) {
		/* 少一块就是三缓冲退化成双缓冲，能跑就先跑；一块都没有才放弃 */
		if (g.nsb < 2) {
			printf("GLOUT: dma_heap scanout 只分到 %d 块，退回 gbm\n",
			       g.nsb);
			g.nsb = 0;
			return 0;
		}
		printf("GLOUT: dma_heap scanout 只有 %d 块（够用，双缓冲）\n",
		       g.nsb);
	}
	printf("GLOUT: scanout %d x %ux%u 走 dma_heap（非连续页，不吃 CMA）\n",
	       g.nsb, w, h);
	return g.nsb;
}

/* 上屏缓冲的 Y 方向不一致，必须按目标类型翻：
 *   gbm surface —— bottom-up，低地址是屏幕底。渲染管线的 UV 翻转
 *                  （VS 里 0.5-aPos.y*0.5）正是按这个语义定的。
 *   dma_heap 缓冲 —— top-down，低地址是屏幕顶（DRM 原生方向）。
 * 所以画进 dma_heap 环时把几何整体在 Y 上镜像一次（uFlip=-1），UV
 * 一个都不动 —— 两种目标共用同一套采样逻辑，不会翻两次。
 * g_yflip 由 rt_bind() 和 fbo_rgb 的绑定点分别设。
 */
static int g_yflip = 1;

/* 屏幕坐标（顶端为 0）→ glViewport 的 y。
 * glViewport 的 y 是从帧缓冲低地址算起的：gbm 是 bottom-up（低地址=屏幕底），
 * dma_heap 是 top-down（低地址=屏幕顶，见上面 uFlip 那段）。所以贴一张
 * 「上边缘在 top、高 h」的矩形，两种目标要取不同的原点 —— 否则 dma_heap
 * 下字幕会被贴到屏幕顶部（几何被镜像了，位置没跟着镜像）。
 */
static int fb_y(int top, int h)
{
	if (g_yflip < 0)
		return top;
	return (int)g.vh - top - h;
}

static void flip_apply(GLuint p)
{
	GLint l = glGetUniformLocation(p, "uFlip");

	if (l >= 0) glUniform1f(l, (float)g_yflip);
}

/* 重画第 i 块之前，确认 DPU 已经把它扫完了。
 *
 * 之前这里什么都不看，只靠"环深 4，轮到它时早就离屏了"。这条推理在
 * 稳定 24/25fps 时成立，一旦掉帧/追帧就破：连交两次 flip 都被 EBUSY
 * 打回、真正上屏的节奏落在渲染后面，轮到的那块可能**正被扫描**。
 * Mali 按 16x16 tile 写，我们 glClear 过的黑底已经落进显存、video 还没
 * 盖上，屏上就是一片一片纯黑 tile（实测黑块值精确 (0,0,0)、
 * 14400 个 16x16 块里只有 7 个全黑、其余按散点分布 —— 不是宏块错，
 * 是写读撞车）。
 *
 * OUT_FENCE 就是"这块扫完了"的官方信号，拿它一问就知道，不必赌。
 */
static void sb_wait_done(int i)
{
	struct sbuf *b;
	struct pollfd pf;
	static long nwait;

	if (!g.nsb || i < 0 || i >= g.nsb)
		return;
	b = &g.sb[i];
	if (b->ofd < 0)
		return;
	pf.fd = b->ofd;
	pf.events = POLLIN;
	pf.revents = 0;
	if (poll(&pf, 1, 0) <= 0) {
		/* 还在扫：等它。正常情况这一下是 0，只有追帧时才会真等。 */
		nwait++;
		if (poll(&pf, 1, 100) <= 0)
			err_ratelimit("上屏缓冲等扫描完成", ETIMEDOUT);
	}
	close(b->ofd);
	b->ofd = -1;
}

/* 当前该画进哪块：有环就用环，没有就用 gbm 的默认帧缓冲 */
static void rt_bind(void)
{
	if (g.nsb) {
		sb_wait_done(g.sbi);
		glBindFramebuffer(GL_FRAMEBUFFER, g.sb[g.sbi].fbo);
		g_yflip = -1;
	} else {
		glBindFramebuffer(GL_FRAMEBUFFER, 0);
		g_yflip = 1;
	}
}

/* ---------- 画一帧 ---------- */

/* 两遍渲染：pass1 源分辨率全功能色调映射 → 纹理；pass2 纹理整屏放大 */
/* 画提示条：底部居中再往左偏一点（电视过扫描不留边）。
 * 位置按屏幕高度缩放，1080p 上就是烘出来的原尺寸。
 */
static void osd_draw(void)
{
	int W, H, m;
	unsigned qw, qh, qx, qy;
	double k;
	unsigned char *px;

	if (!osd_active())
		return;
	if (!g.prog_osd) {
		g.prog_osd = mk_prog(VS, FS_OSD);
		if (!g.prog_osd)
			return;
	}
	/* 纹理必须单独建：prog_osd 是 sub_draw 和这里共用的，字幕先出过一句
	 * 就已经把它创建好了 —— 那时候 tex_osd 还从来没生成过，glBindTexture(0)
	 * 采样默认纹理是纯黑 alpha=1，屏幕上就只剩一条不透明的黑条，字没了。
	 */
	if (!g.tex_osd) {
		glGenTextures(1, &g.tex_osd);
		glActiveTexture(GL_TEXTURE0);
		glBindTexture(GL_TEXTURE_2D, g.tex_osd);
		glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_LINEAR);
		glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_LINEAR);
		glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
		glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
		g.osd_gen = 0;
	}
	if (osd_gen() != g.osd_gen) {
		px = osd_rgba(&W, &H);
		if (!px)
			return;
		glActiveTexture(GL_TEXTURE0);
		glBindTexture(GL_TEXTURE_2D, g.tex_osd);
		glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA8, W, H, 0, GL_RGBA,
			     GL_UNSIGNED_BYTE, px);
		free(px);
		g.osd_w = (unsigned)W;
		g.osd_h = (unsigned)H;
		g.osd_gen = osd_gen();
		/* 一行日志：屏幕上有没有提示条，只有这里能看出来（fb0 是死图，
		 * 取画面要读 plane 的 GBM buffer，盒子上一时半会儿拿不到） */
		printf("OSD: 上屏 %dx%d\n", W, H);
		fflush(stdout);
	}
	if (!g.osd_w || !g.osd_h)
		return;
	/* 提示条画在渲染 target 的坐标系里（DPU 会把它一起放大），
	 * 缩放基准因此是 vh，不是屏幕的 dh。
	 */
	k = (double)g.vh / 1080.0;
	qw = (unsigned)(g.osd_w * k + 0.5);
	qh = (unsigned)(g.osd_h * k + 0.5);
	m = (int)(40.0 * k);
	if (osd_menu_active()) {
		/* 菜单是「弹窗」，居中：贴底的提示条位置只适合一行事件提示，
		 * 四档菜单贴左下角会被过扫描吃掉一半，也不像个可选项。 */
		qx = (g.vw > qw) ? (g.vw - qw) / 2 : 0;
		qy = (g.vh > qh) ? (g.vh - qh) / 2 : 0;
	} else {
		qx = (unsigned)m;
		qy = (unsigned)m;
	}
	/* qy 是「离屏幕底边多少」：底条贴底，跟字幕同一套换算 */
	glViewport((int)qx, fb_y((int)g.vh - (int)qy - (int)qh, (int)qh), qw, qh);
	glUseProgram(g.prog_osd);
	flip_apply(g.prog_osd);
	/* VS 里 uTexU 是视频 CPU 纹理的横向补齐缩放；OSD/字幕纹理没补齐，
	 * 必须显式给 1.0 —— 默认 0 会让 vUV.x 全 0，整条提示只剩第一列像素，
	 * 屏幕上就是「菜单弹出来但一个字都看不见」。 */
	glUniform1f(glGetUniformLocation(g.prog_osd, "uTexU"), 1.0f);
	glActiveTexture(GL_TEXTURE0);
	glBindTexture(GL_TEXTURE_2D, g.tex_osd);
	glUniform1i(glGetUniformLocation(g.prog_osd, "uTex"), 0);
	glEnable(GL_BLEND);
	glBlendFunc(GL_SRC_ALPHA, GL_ONE_MINUS_SRC_ALPHA);
	glBindVertexArray(g.vao);
	glDrawArrays(GL_TRIANGLE_STRIP, 0, 4);
	glDisable(GL_BLEND);
}

/* ---------- 字幕叠加 ---------- */

/* sub.c 合成好的 RGBA 矩形交给这里。坐标是片源像素：贴到 glout 自己算出
 * 的视频矩形（dx/dy/dW/dH）上，缩放比例和画面完全一致 —— 所以「输出模式
 * 跟着片源走」「DPU 放大」两种情况下字幕都跟画面同步放大，字号不会漂。
 * gen 是内容版本号：一句字幕只上传一次纹理，逐帧调用不花时间。
 */
void glout_sub(const unsigned char *rgba, int w, int h, int x, int y,
	       unsigned long gen)
{
	g.sub_w = w;
	g.sub_h = h;
	g.sub_x = x;
	g.sub_y = y;
	g.sub_gen = gen;
	if (g.sub_dbg && gen != g.sub_gen_dbg) {
		g.sub_gen_dbg = gen;
		printf("GLOUTSUB: gen=%lu %dx%d @%d,%d show=%d\n",
		       gen, w, h, x, y, !!rgba);
		fflush(stdout);
	}
	if (!rgba || w <= 0 || h <= 0) {
		g.sub_show = 0;
		return;
	}
	g.sub_show = 1;
	if (!g.sub_dbg)		/* 环境只查一次：glout_sub 是逐帧热路径 */
		g.sub_dbg = getenv("SUB_DEBUG") ? 1 : -1;
	if (!g.tex_sub) {
		glGenTextures(1, &g.tex_sub);
		glActiveTexture(GL_TEXTURE0);
		glBindTexture(GL_TEXTURE_2D, g.tex_sub);
		glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_LINEAR);
		glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_LINEAR);
		glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
		glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
		g.sub_uploaded = 0;
	}
	if (gen == g.sub_uploaded)
		return;
	glActiveTexture(GL_TEXTURE0);
	glBindTexture(GL_TEXTURE_2D, g.tex_sub);
	glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA8, w, h, 0, GL_RGBA,
		     GL_UNSIGNED_BYTE, rgba);
	g.sub_uploaded = gen;
}

/* 把字幕画进渲染 target。坐标换算：片源像素 → 视频矩形像素。
 * viewport 的 y 轴是反的（GL 左下原点），所以减一次。
 */
static void sub_draw(void)
{
	double sx, sy;
	int qx, qy_top;
	unsigned qw, qh;

	if (!g.sub_show || !g.sub_w || !g.sub_h || !g.tex_sub)
		return;
	if (!g.sw || !g.sh)
		return;
	sx = (double)g.dW / (double)g.sw;
	sy = (double)g.dH / (double)g.sh;
	qx = g.dx + (int)(g.sub_x * sx + 0.5);
	qy_top = g.dy + (int)(g.sub_y * sy + 0.5);
	qw = (unsigned)(g.sub_w * sx + 0.5);
	qh = (unsigned)(g.sub_h * sy + 0.5);
	if (!qw || !qh)
		return;
	if (!g.prog_osd) {
		g.prog_osd = mk_prog(VS, FS_OSD);
		if (!g.prog_osd)
			return;
	}
	if (g.sub_dbg && g.sub_dbg_n++ < 4)
		printf("GLOUTSUB2: dst %d,%d %ux%u (dxy=%d,%d dWH=%ux%u sw=%u sh=%u)\n",
		       qx, qy_top, qw, qh, g.dx, g.dy, g.dW, g.dH, g.sw, g.sh);
	glViewport(qx, fb_y(qy_top, (int)qh), (int)qw, (int)qh);
	glUseProgram(g.prog_osd);
	flip_apply(g.prog_osd);
	/* VS 里 uTexU 是视频 CPU 纹理的横向补齐缩放；OSD/字幕纹理没补齐，
	 * 必须显式给 1.0 —— 默认 0 会让 vUV.x 全 0，整条提示只剩第一列像素，
	 * 屏幕上就是「菜单弹出来但一个字都看不见」。 */
	glUniform1f(glGetUniformLocation(g.prog_osd, "uTexU"), 1.0f);
	glActiveTexture(GL_TEXTURE0);
	glBindTexture(GL_TEXTURE_2D, g.tex_sub);
	glUniform1i(glGetUniformLocation(g.prog_osd, "uTex"), 0);
	glEnable(GL_BLEND);
	glBlendFunc(GL_SRC_ALPHA, GL_ONE_MINUS_SRC_ALPHA);
	glBindVertexArray(g.vao);
	glDrawArrays(GL_TRIANGLE_STRIP, 0, 4);
	glDisable(GL_BLEND);
}

/* 暂停补画：没有新帧，但提示条要出现/到点消失。
 * 拿上一帧的同一块 dma-buf 重走一遍（纹理按 fd 命中，不重导入），
 * 所以只花一次绘制，不碰解码器也不动时间轴。
 */
int glout_repaint(void)
{
	int rc, save;

	if (!g.inited || !g.have_last)
		return -1;
	/* 暂停时没有下一帧来接力：先把流水里那帧交出去（它才是用户该看见的
	 * 那张），再同步重画一遍 —— 新的提示条/字幕必须这一下就上屏，不能
	 * 留在流水里等下一帧（暂停时根本不会再有下一帧）。 */
	glout_flush_pending();
	save = g.pipe;
	g.pipe = 0;
	rc = glout_frame(g.last_fy, g.last_fc, g.last_w, g.last_h,
			 g.last_yp, g.last_cp);
	g.pipe = save;
	return rc;
}


/* SDR 透传（tp.on==0）走 FS 变体 14 的极简程序；GLFS 显式给了就按它来。 */
static GLuint cur_prog(void)
{
	return (tp.on || g.glfs_set || !g.prog_lean) ? g.prog : g.prog_lean;
}

static int twopass_frame(unsigned w, unsigned h)
{
	unsigned dW, dH, pw, ph;
	double ar_s, ar_d, t0 = now_s();
	double tA = t0, tB = t0, tC = t0, tD = t0, tE = t0;
	int dx, dy, direct;

	/* pass1 只做到 1080p 量级：4K 全尺寸做色调映射是白烧 8.3M 片元，
	 * 缩一半肉眼看不出差别。auto_up() 也用这一份尺寸做除数守卫，
	 * 保证 target 永远不小于 pass1（否则等于先缩再放）。 */
	p1_size(w, h, &pw, &ph);
	/* 等比黑边在渲染 target 坐标系里算（pass2 和"直出"共用同一份）。
	 * target 是 vw x vh（DPUSCALE=2 时 1920x1080），不是物理屏 —— DPU 把
	 * 整张 target 一起放大，黑边比例不变，任意宽高比的源都对。
	 */
	ar_s = src_ar(w, h);
	ar_d = (double)g.vw / g.vh;
	if (ar_s > ar_d) {
		dW = g.vw;
		dH = (unsigned)(g.vw / ar_s + 0.5) & ~1u;
	} else {
		dH = g.vh;
		dW = (unsigned)(g.vh * ar_s + 0.5) & ~1u;
	}
	dx = (g.vw - dW) / 2;
	dy = (g.vh - dH) / 2;
	/* 存一份给 sub_draw：字幕要贴在同一个视频矩形里。以前只算局部变量，
	 * g.dx/dW 恒为 0 → sub_draw 一进门就 return，字幕纹理传了却没画出去
	 * （字幕不显示的根因）。
	 */
	g.dx = dx;
	g.dy = dy;
	g.dW = dW;
	g.dH = dH;
	{
		/* 目标区域正好等于 pass1 的渲染尺寸时，pass2 只是把刚画好的东西
		 * 1:1 搬一遍（整屏采样 + 写），纯浪费。这种情况 pass1 直接画到
		 * target 上，省掉一整遍 fill。
		 * 典型命中：1080p 源 + DPUSCALE=2（target 也是 1920x1080）。
		 * GL1DIRECT=0 关掉做 A/B 对比。
		 */
		static int diron = -1;

		if (diron < 0)
			diron = getenv("GL1DIRECT") ? atoi(getenv("GL1DIRECT")) : 1;
		direct = diron && dW == pw && dH == ph;
	}
	if (!direct && !g.prog2) {
		g.prog2 = mk_prog(VS2, FS_COPY);
		glGenTextures(1, &g.tex_rgb);
		glGenFramebuffers(1, &g.fbo_rgb);
	}
	if (!direct && (pw != g.rw || ph != g.rh)) {
		glBindTexture(GL_TEXTURE_2D, g.tex_rgb);
		glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA8, pw, ph, 0, GL_RGBA,
			     GL_UNSIGNED_BYTE, NULL);
		glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_LINEAR);
		glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_LINEAR);
		glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
		glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
		g.rw = pw; g.rh = ph;
	}
	/* pass1 */
	if (direct) {
		/* 直出：目标是 target 本身，黑边用 clear 打（VS 的 UV 翻转正好
		 * 是上屏需要的方向，pass2 那套不翻的 VS2 只给 FBO 用）。
		 */
		rt_bind();
		glViewport(0, 0, g.vw, g.vh);
		glClearColor(0, 0, 0, 1);
		glClear(GL_COLOR_BUFFER_BIT);
		glViewport(dx, g.vh - dy - dH, dW, dH);
	} else {
		glBindFramebuffer(GL_FRAMEBUFFER, g.fbo_rgb);
		g_yflip = 1;	/* fbo_rgb 是普通纹理，按原语义写 */
		glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0,
				       GL_TEXTURE_2D, g.tex_rgb, 0);
		glViewport(0, 0, pw, ph);
	}
	GLuint pr = cur_prog();

	glUseProgram(pr);
	flip_apply(pr);
	glUniform1f(glGetUniformLocation(pr, "uTexU"), g.tex_u);
	glActiveTexture(GL_TEXTURE0);
	glBindTexture(GL_TEXTURE_2D, g.tex_y);
	glActiveTexture(GL_TEXTURE1);
	glBindTexture(GL_TEXTURE_2D, g.tex_c);
	glActiveTexture(GL_TEXTURE2);
	glBindTexture(GL_TEXTURE_2D, g.tex_lut);
	glActiveTexture(GL_TEXTURE3);
	glBindTexture(GL_TEXTURE_2D, g.tex_noise);
	glActiveTexture(GL_TEXTURE0);
	glUniform1i(glGetUniformLocation(pr, "uY"), 0);
	glUniform1i(glGetUniformLocation(pr, "uC"), 1);
	glUniform1i(glGetUniformLocation(pr, "uLut"), 2);
	glUniform1i(glGetUniformLocation(pr, "uNoise"), 3);
	/* sat 已在 LUT 的色度增益里，片元里那次 mix 保持恒等，避免算两遍。 */
	glUniform1f(glGetUniformLocation(pr, "uSat"), 1.0f);
	gm_upload(pr);
	glUniform1fv(glGetUniformLocation(pr, "uPc"), 12, poly_c);
	glUniform1fv(glGetUniformLocation(pr, "uPg"), 12, poly_g);
	glBindVertexArray(g.vao);
	tB = now_s();
	glDrawArrays(GL_TRIANGLE_STRIP, 0, 4);
	tC = now_s();
	/* pass2：把 FBO 里的成片等比缩放到渲染 target（vw x vh）。
	 * direct 时 pass1 已经画在 target 上了，这遍整个省掉。
	 */
	if (!direct) {
		rt_bind();
		glClearColor(0, 0, 0, 1);
		glClear(GL_COLOR_BUFFER_BIT);
		glViewport(dx, g.vh - dy - dH, dW, dH);
		glUseProgram(g.prog2);
		flip_apply(g.prog2);
		glActiveTexture(GL_TEXTURE0);
		glBindTexture(GL_TEXTURE_2D, g.tex_rgb);
		glUniform1i(glGetUniformLocation(g.prog2, "uTex"), 0);
		glDrawArrays(GL_TRIANGLE_STRIP, 0, 4);
	}
	tD = now_s();
	sub_draw();		/* 字幕贴在视频矩形里，跟着画面一起缩放 */
	osd_draw();		/* 提示条在屏幕坐标里，两 pass 之后再合成 */
	tE = now_s();
	gpu_done(t0);		/* twopass 也要记，别只记单 pass */
	{
		static long n;
		static double ab, bc, cd, de, ef;
		static int on = -1;

		if (on < 0) on = getenv("GLOUT_T") ? 1 : 0;
		if (on) {
			double te = now_s();

			ab += tB - tA; bc += tC - tB; cd += tD - tC;
			de += tE - tD; ef += te - tE;
			if (++n % 60 == 0)
				printf("GLIN setup=%.1f p1=%.1f p2=%.1f osd=%.1f "
				       "fin=%.1f ms/帧%s\n", ab / n * 1000,
				       bc / n * 1000, cd / n * 1000,
				       de / n * 1000, ef / n * 1000,
				       direct ? " [直出,跳 pass2]" : "");
		}
	}
	return 0;
}

/* 流水路径（pipe）在 s_flip 之后直接 return，走不到下面的 GLSPLIT 账，
 * 结果 GLDBG=1 时 4K/1080p 的 in/draw/flip 全看不见。抽成函数两处都用。 */
static void glsplit_note(double tg0, double tg1, double tg2)
{
	if (g.split) {
		g.s_in += tg1 - tg0;
		g.s_draw += tg2 - tg1;
	} else {
		g.s_in = g.s_draw = 0;
	}
	if (g.split && ++g.s_n >= 60) {
		printf("GLSPLIT in=%.1f draw=%.1f swap=%.1f lock=%.1f flip=%.1f "
		       "sum=%.1f ms/帧 (n=%u)\n",
		       g.s_in / g.s_n * 1000.0, g.s_draw / g.s_n * 1000.0,
		       g.s_swap / g.s_n * 1000.0, g.s_lock / g.s_n * 1000.0,
		       g.s_flip / g.s_n * 1000.0,
		       (g.s_in + g.s_draw + g.s_swap + g.s_lock + g.s_flip) /
		       g.s_n * 1000.0, g.frames);
		g.s_swap = g.s_lock = g.s_flip = g.s_in = g.s_draw = 0;
		g.s_n = 0;
	}
}

static int glout_frame_impl(int fd_y, unsigned off_y, int fd_c,
			    unsigned off_c, unsigned w, unsigned h,
			    unsigned ypitch, unsigned cpitch)
{
	struct gbm_bo *bo;
	unsigned fbr, dW, dH;
	int dx, dy;
	double ar_s, ar_d;
	double tg0 = 0, tg1 = 0, tg2 = 0;	/* swap/lock/flip 各自累计进 g.s_*，不需要再打点 */

	if (!g.inited) {
		printf("GLOUT: glout_frame 但未 inited (errno=%d %s)\n",
		       errno, strerror(errno));
		return -1;
	}
	if (!g.prog) {
		glout_gl_init();
		if (!g.prog) {
			printf("GLOUT: glout_gl_init 未产出 prog (errno=%d %s)\n",
			       errno, strerror(errno));
			return -1;
		}
	}
	tg0 = now_s();
	tm_peak_sync();	/* 峰值后到就重建 LUT（每帧两次比较） */
	if (w != g.sw || h != g.sh) {
		drop_tex();
		g.sw = w;
		g.sh = h;
		/* 渲染 target 跟着源走（DPUSCALE=0 时 ensure_surface 直接返回） */
		if (ensure_surface(w, h)) return -1;
	}
	{
		int i, k = -1;

		/* 逐帧的 dmabuf fd 都不一样（20 个 capture buffer 轮转），
		 * 每块各导一次纹理，之后按 fd 复用。
		 */
		for (i = 0; i < g.ntc; i++)
			if (g.tc[i].fy == fd_y && g.tc[i].fc == fd_c &&
			    g.tc[i].oy == off_y && g.tc[i].oc == off_c) { k = i; break; }
		if (k < 0) {
			GLuint ty, tc;
			void *iy = NULL, *ic = NULL;
			int cpu = 0;

			if (g.ntc >= (int)(sizeof(g.tc) / sizeof(g.tc[0]))) drop_tex();
			if ((ypitch & 63u) || (cpitch & 63u) || getenv("GLOUTCPU")) {
				/* panfrost 的线性纹理 import 要求 stride **64** 字节对齐，
				 * 只查 16 是不够的（2026-12-10 125 实测）：
				 * 464x848 h264 → cedrus 给 bpl=480（ALIGN(464,32)），
				 * 480&15=0 所以旧判据放行，eglCreateImageKHR 也成功返回，
				 * 但 GPU 一采样就 js fault（dmesg 一次起播涨 2-3 条），
				 * scanout 全黑；同一份二进制放 1920x1080（1920&63=0）正常。
				 * 改 CPU 上传后同片源立刻出画（max=255、非零像素正常）。
				 * 常见宽度 1280/1920/2560/3840 都是 64 的倍数，不受影响。 */
				static int warned;

				cpu = 1;
				ty = tex_cpu_make(CPU_WPAD(w), h, 0);
				tc = tex_cpu_make(CPU_WPAD(w) / 2, h / 2, 1);
				if (!warned++)
					printf("GLOUT: pitch %u/%u 非 64 对齐（%ux%u），改 CPU 上传\n",
					       ypitch, cpitch, w, h);
				if (!ty || !tc) {
					printf("GLOUT: CPU 纹理创建失败 ty=%u tc=%u\n", ty, tc);
					glDeleteTextures(1, &ty);
					glDeleteTextures(1, &tc);
					return -1;
				}
			} else {
			ty = import_tex(fd_y, w, h, ypitch, DRM_FORMAT_R8, &iy, off_y);
			tc = import_tex(fd_c, w / 2, h / 2, cpitch, DRM_FORMAT_GR88, &ic, off_c);
			}
			if (!ty || !tc) {
				printf("GLOUT: import_tex 返回空 ty=%u tc=%u (errno=%d %s)\n",
				       ty, tc, errno, strerror(errno));
				/* 导入失败的那半张也销毁，别漏 dma_buf 引用 */
				glDeleteTextures(1, &ty);
				glDeleteTextures(1, &tc);
				if (iy) {
					PFNEGLDESTROYIMAGEKHRPROC di =
						(PFNEGLDESTROYIMAGEKHRPROC)eglGetProcAddress("eglDestroyImageKHR");
					if (di) di(g.dpy, (EGLImageKHR)iy);
				}
				if (ic) {
					PFNEGLDESTROYIMAGEKHRPROC di =
						(PFNEGLDESTROYIMAGEKHRPROC)eglGetProcAddress("eglDestroyImageKHR");
					if (di) di(g.dpy, (EGLImageKHR)ic);
				}
				return -1;
			}
			k = g.ntc++;
			g.tc[k].fy = fd_y;
			g.tc[k].fc = fd_c;
			g.tc[k].oy = off_y;
			g.tc[k].oc = off_c;
			g.tc[k].ty = ty;
			g.tc[k].tc = tc;
			g.tc[k].ey = iy;
			g.tc[k].ec = ic;
			g.tc[k].cpu = cpu;
		}
		g.tex_y = g.tc[k].ty;
		g.tex_c = g.tc[k].tc;
		g.tex_u = g.tc[k].cpu ? (float)w / (float)CPU_WPAD(w) : 1.0f;
		DBG("DBG: tex ok k=%d cpu=%d\n", k, g.tc[k].cpu);
		/* CPU 纹理是副本：buffer 每帧内容都在变，必须逐帧重传 */
		if (g.tc[k].cpu) {
			if (tex_cpu_upload(g.tex_y, fd_y, w, h, ypitch, off_y, 0,
					   CPU_WPAD(w)) < 0 ||
			    tex_cpu_upload(g.tex_c, fd_c, w / 2, h / 2, cpitch, off_c, 1,
					   CPU_WPAD(w) / 2) < 0) {
				printf("GLOUT: CPU 上传失败 (errno=%d %s)\n",
				       errno, strerror(errno));
				return -1;
			}
		}
	}
	tg1 = now_s();
	if (g.twopass) {
		g.last_fy = fd_y;
		g.last_fc = fd_c;
		g.last_w = w;
		g.last_h = h;
		g.last_yp = ypitch;
		g.last_cp = cpitch;
		g.have_last = 1;
		if (twopass_frame(w, h)) return -1;
		goto swap;
	}
	ar_s = src_ar(w, h);
	ar_d = (double)g.vw / g.vh;
	if (ar_s > ar_d) {
		dW = g.vw;
		dH = (unsigned)(g.vw / ar_s + 0.5) & ~1u;
	} else {
		dH = g.vh;
		dW = (unsigned)(g.vh * ar_s + 0.5) & ~1u;
	}
	dx = (g.vw - dW) / 2;
	dy = (g.vh - dH) / 2;
	/* 存一份给 sub_draw：字幕要贴在同一个视频矩形里。以前只算局部变量，
	 * g.dx/dW 恒为 0 → sub_draw 一进门就 return，字幕纹理传了却没画出去
	 * （字幕不显示的根因）。
	 */
	g.dx = dx;
	g.dy = dy;
	g.dW = dW;
	g.dH = dH;
	rt_bind();
	glViewport(0, 0, g.vw, g.vh);
	glClearColor(0, 0, 0, 1);
	glClear(GL_COLOR_BUFFER_BIT);
	glViewport(dx, g.vh - dy - dH, dW, dH);
	GLuint pr = cur_prog();

	glUseProgram(pr);
	flip_apply(pr);
	glUniform1f(glGetUniformLocation(pr, "uTexU"), g.tex_u);
	glActiveTexture(GL_TEXTURE0);
	glBindTexture(GL_TEXTURE_2D, g.tex_y);
	glActiveTexture(GL_TEXTURE1);
	glBindTexture(GL_TEXTURE_2D, g.tex_c);
	glActiveTexture(GL_TEXTURE2);
	glBindTexture(GL_TEXTURE_2D, g.tex_lut);
	glActiveTexture(GL_TEXTURE3);
	glBindTexture(GL_TEXTURE_2D, g.tex_noise);
	glActiveTexture(GL_TEXTURE0);
	glUniform1i(glGetUniformLocation(pr, "uY"), 0);
	glUniform1i(glGetUniformLocation(pr, "uC"), 1);
	glUniform1i(glGetUniformLocation(pr, "uLut"), 2);
	glUniform1i(glGetUniformLocation(pr, "uNoise"), 3);
	/* sat 已在 LUT 的色度增益里，片元里那次 mix 保持恒等，避免算两遍。 */
	glUniform1f(glGetUniformLocation(pr, "uSat"), 1.0f);
	gm_upload(pr);
	glUniform1fv(glGetUniformLocation(pr, "uPc"), 12, poly_c);
	glUniform1fv(glGetUniformLocation(pr, "uPg"), 12, poly_g);
	glBindVertexArray(g.vao);
	{
		double t0 = now_s(), t1, t2;

		glDrawArrays(GL_TRIANGLE_STRIP, 0, 4);
		gpu_done(t0);
		t1 = now_s();
		if (getenv("GLPHASE") && g.sub < 24)
			printf("GLPHASE n=%ld setup=%.1f draw+fin=%.1f ms\n",
			       g.sub, (t0 - tg1) * 1000.0, (t1 - t0) * 1000.0);
		t2 = t1;
		(void)t2;
	}
	DBG("DBG: draw done\n");
	g.last_fy = fd_y;
	g.last_fc = fd_c;
	g.last_w = w;
	g.last_h = h;
	g.last_yp = ypitch;
	g.last_cp = cpitch;
	g.have_last = 1;
	DBG("DBG: osd begin\n");
	{
		double to = now_s();

		sub_draw();	/* 字幕在提示条下面：黄条要压住字幕 */
		osd_draw();
		if (getenv("GLPHASE") && g.sub < 24)
			printf("GLPHASE n=%ld osd=%.1f ms\n",
			       g.sub, (now_s() - to) * 1000.0);
	}
	DBG("DBG: osd done\n");

swap:
	g.sub++;
	tg2 = now_s();
	rt_bind();		/* dump_frame 的 glReadPixels 读当前 FBO */
	dump_frame();
	/* 有 dma_heap 环就完全绕开 GBM：这块 sb 已经被 GL 画好，直接交 plane。
	 * eglSwapBuffers 在这里只会去 GBM 再要一块连续 CMA，4K 上必 ENOMEM。
	 * present_atomic 默认等 flip 完成再返回，所以 sbi 指向的那块必然是
	 * 已经扫描完的，环深 3 只是给 nowait 留余量。
	 */
	if (g.nsb) {
		int ff = -1;
		double tf = now_s();

		if (g.pipe) {
			/* 一帧流水：本帧只把 GL 命令塞进队列并挂一个 fence，
			 * 真正交给 KMS 的是**上一帧**——它的 GPU 活已经隔了
			 * 整整一帧（41.7 ms 预算 vs 20.5 ms 绘制），到这儿
			 * 必已 signal，等它是 0 开销。这么一来那 20.5 ms 片元
			 * 运算就和下一帧的读帧/导入/直方图重叠，不再整段串进
			 * submit（改前 submit 39-40 ms，只剩 2 ms 余量）。
			 * 环深 3 对一帧延迟正好：正在画的、刚交出去的、屏上
			 * 正扫的各一块，重画某块之前它已离屏两帧。
			 */
			GLsync s = glFenceSync(GL_SYNC_GPU_COMMANDS_COMPLETE, 0);

			glFlush();	/* 不 flush 命令永不执行，fence 永不 signal */
			if (g.pend_sbi >= 0) {
				GLenum w = glClientWaitSync(g.pend_sync, 0, 0);

				if (w == GL_ALREADY_SIGNALED ||
				    w == GL_CONDITION_SATISFIED) {
					g.n_pipe_ok++;
				} else {
					/* 上一帧还没画完 = 渲染跑输片源：这里必须
					 * 老实等，半张画交给 KMS 就是撕裂/花屏。
					 * 等完照常交，不丢帧（丢帧由播放器决定）。 */
					g.n_pipe_wait++;
					glClientWaitSync(g.pend_sync,
							 GL_SYNC_FLUSH_COMMANDS_BIT,
							 1000000000ULL);
				}
				glDeleteSync(g.pend_sync);
				g.pend_sync = NULL;
				if (present_atomic(g.sb[g.pend_sbi].fb, -1, g.pend_sbi) == 0)
					g.presented++;
				else
					present_fail("dma_heap 环");
			}
			g.pend_sync = s;
			g.pend_sbi = g.sbi;
			g.s_flip += now_s() - tf;
			g.sbi = (g.sbi + 1) % g.nsb;
			glsplit_note(tg0, tg1, tg2);
			return 0;
		}
		if (g.nfence && !g.glfin) ff = make_fence();
		else glFinish();
		if (present_atomic(g.sb[g.sbi].fb, ff, g.sbi) == 0)
			g.presented++;
		else
			present_fail("dma_heap 环");
		g.s_flip += now_s() - tf;
		g.sbi = (g.sbi + 1) % g.nsb;
		glsplit_note(tg0, tg1, tg2);	/* 非流水 atomic 也要拆账 */
		return 0;
	}
	{
		double ts = now_s(), dt;

		if (!eglSwapBuffers(g.dpy, g.surf)) {
			{
				static int en;
				unsigned e = eglGetError();

				/* 0x3003 = EGL_BAD_ALLOC：GBM 分不出新 back buffer，
				 * 常见于「不是 DRM master」或 surface 尺寸被改过。
				 */
				if (en++ < 3 || !(en % 60))
					printf("GLOUT: eglSwapBuffers 失败 0x%x%s\n",
					       e, e == 0x3003 ?
					       " (EGL_BAD_ALLOC：分不出 back buffer)" : "");
			}
			g.drops++;
			return -1;
		}
		DBG("DBG: swap ok\n");
		dt = now_s() - ts;
		g.tsum += dt;
		g.s_swap += dt;
		ps_add(&g.h_swap, dt * 1000.0);
	}
	if (0) {
		printf("GLOUT: swap 失败 0x%x\n", eglGetError());
		return -1;
	}
	{
		double tl = now_s();

		bo = gbm_surface_lock_front_buffer(g.gs);
		g.s_lock += now_s() - tl;
	}
	if (!bo) { printf("GLOUT: lock_front 失败\n"); g.drops++; return -1; }
	fbr = gbm_bo_get_user_data(bo) ? *(uint32_t *)gbm_bo_get_user_data(bo) : 0;
	if (!fbr) {
		uint32_t *slot = calloc(1, sizeof(uint32_t));

		fbr = bo_to_fb(bo);
		if (!fbr) { g.drops++; return -1; }
		*slot = fbr;
		gbm_bo_set_user_data(bo, slot, NULL);
	}
	if (g.atomic) {
		int ff = -1;
		double tf;

		if (g.nfence && !g.glfin) ff = make_fence();
		else glFinish();	/* 没有 in-fence（或 GLFIN=1），自己等 GPU 画完 */
		tf = now_s();
		if (present_atomic(fbr, ff, -1) == 0)
			g.presented++;
		else
			present_fail("GBM+atomic");
		g.s_flip += now_s() - tf;
	} else {
	double tf = now_s();

	if (g.first) {
		int tries = 0;

		/* 首帧也会失主（起播那刻桌面还没让出 card0）。这里以前只认
		 * EBUSY，EACCES 直接掉出去 → g.first 永不归零 → 之后每帧都
		 * 卡在首帧分支、每帧被拒，桌面停了也救不回。 */
		while (drmModeSetCrtc(g.dfd, g.crtc_id, fbr, 0, 0, &g.conn_id, 1,
				      &g.mode)) {
			if (errno == EACCES || errno == EPERM) {
				if (master_reclaim() == 0) {
					usleep(1000);
					if (++tries > 60) break;
					continue;
				}
				err_ratelimit("SetCrtc", errno);
				return -1;
			}
			if (errno != EBUSY || ++tries > 20) {
				err_ratelimit("SetCrtc", errno);
				return -1;
			}
			wait_flip_to(20);
			usleep(1000);
		}
		g.first = 0;
	} else {
		int tries = 0, ok = 0;
		double t_req = now_s();

		/* EBUSY = 上一个 flip 还挂在 CRTC 上没完成（内核同一时刻
		 * 只允许一个 pending flip）。以前这里直接放弃 → 进程 die →
		 * 上层整链重启闪屏。现在先把挂起的事件收掉再重试。
		 *
		 * 但真机上这个 pending flip 能一直收不掉（桌面 suspend 时留下
		 * 的那笔事后没人再收），于是每帧空转 60×(20+1)ms ≈ 1.26s，
		 * 把一帧的时间预算吃光 → 解码器下游堵住 → 整链掉到 1fps，
		 * 音频线程跟着饿出 xrun（听感就是「没声音」）。所以重试预算
		 * 砍到 3 次；连续失败就记住这台机器 legacy flip 不可用，之后
		 * 直接走 SetCrtc 直切，每 120 帧再探一次 flip，能通了就回退。
		 */
		static int dead, dead_n;

		if (dead && (dead_n = (dead_n + 1) % 120)) {
			errno = EBUSY;		/* 已知不可用：直通兜底 */
		} else {
			while (tries++ < 3) {
				if (!drmModePageFlip(g.dfd, g.crtc_id, fbr,
						     DRM_MODE_PAGE_FLIP_EVENT,
						     &g.flip_done)) {
					ok = 1;
					break;
				}
				/* 失主和 EBUSY 是两回事：失主要先抢回来，
				 * 否则下面兜底 SetCrtc 也一样被拒。 */
				if (errno == EACCES || errno == EPERM) {
					if (master_reclaim() == 0) {
						usleep(1000);
						continue;
					}
					break;
				}
				if (errno != EBUSY) break;
				wait_flip_to(20);	/* 收掉旧的 flip 完成事件 */
				usleep(1000);
			}
		}
		if (ok) {
			dead = 0;
			dead_n = 0;
			wait_flip();
			record_flip(t_req);
		} else {
			/* 兜底：SetCrtc 会同步等旧 flip 收尾，代价是一次
			 * 直切（可能轻微闪），但比整链重启强得多。
			 */
			if (!dead)
				printf("GLOUT: PageFlip 连续失败(%s)，改走 SetCrtc 直切"
				       "（之后每 120 帧再试一次 flip）\n",
				       strerror(errno));
			dead = 1;
			if (drmModeSetCrtc(g.dfd, g.crtc_id, fbr, 0, 0,
					   &g.conn_id, 1, &g.mode)) {
				/* 兜底也被拒：最常见就是失主。抢回来再切
				 * 一次，别让「桌面抢 master」直接判死整条链。 */
				if ((errno == EACCES || errno == EPERM) &&
				    master_reclaim() == 0 &&
				    drmModeSetCrtc(g.dfd, g.crtc_id, fbr, 0, 0,
						   &g.conn_id, 1, &g.mode) == 0)
					goto setcrtc_ok;
				printf("GLOUT: SetCrtc 兜底也失败: %s\n",
				       strerror(errno));
				g.drops++;
				return -1;
			}
setcrtc_ok:
			record_flip(t_req);	/* 直切也算一次上屏，别漏样本 */
		}
	}
	g.s_flip += now_s() - tf;
	}
	/* 在飞 bo 环：只持有 1 块时 eglSwapBuffers 必须等上一块扫出去
	 * 才能拿回空闲 bo，实测 swap 阻塞 11ms（1080p60 的主瓶颈）。
	 * 环深 g.hold 让"当前块 + 上一块"同时在飞，最老的一块到点释放。
	 */
	if (g.nfly >= g.hold) {
		int i, dup = 0;

		for (i = 0; i < g.nfly; i++)
			if (g.fly[i] == bo) { dup = 1; break; }
		if (!dup) {
			gbm_surface_release_buffer(g.gs, g.fly[0]);
			memmove(&g.fly[0], &g.fly[1],
				sizeof(g.fly[0]) * (g.nfly - 1));
			g.nfly--;
		}
	}
	if (g.nfly < g.hold &&
	    g.nfly < (int)(sizeof(g.fly) / sizeof(g.fly[0]))) {
		int i, dup = 0;

		for (i = 0; i < g.nfly; i++)
			if (g.fly[i] == bo) { dup = 1; break; }
		if (!dup) g.fly[g.nfly++] = bo;
	}
	g.prev_bo = bo;
	g.frames++;		/* 画完并交出去了（= 提交，未必上屏） */
	if (!g.atomic) g.presented++;	/* legacy 走到这里是真的 flip 成功了 */
	glsplit_note(tg0, tg1, tg2);
	return 0;
}

/* 同一块 dmabuf 里 Y/UV 分居两段（cedrus / v4l2request 都是这样子）：
 * 两个平面共用一个 fd，只靠 offset 区分 —— 4K 硬解零拷贝要用。 */
int glout_frame_off(int fd_y, unsigned off_y, int fd_c, unsigned off_c,
		    unsigned w, unsigned h, unsigned ypitch, unsigned cpitch)
{
	return glout_frame_impl(fd_y, off_y, fd_c, off_c, w, h, ypitch, cpitch);
}

int glout_frame(int fd_y, int fd_c, unsigned w, unsigned h,
		unsigned ypitch, unsigned cpitch)
{
	return glout_frame_impl(fd_y, 0, fd_c, 0, w, h, ypitch, cpitch);
}

/* ---------- 独立测试卡：造一块 PQ 编码的 NV12 ---------- */
static void put_yuv(unsigned char *yp, unsigned char *cp, unsigned ys, unsigned cs,
		    unsigned x, unsigned y, double Yp, double cb, double cr)
{
	double yc = 16.0 + 219.0 * Yp;
	double uc = 128.0 + 224.0 * cb;
	double vc = 128.0 + 224.0 * cr;

	yp[y * ys + x] = (unsigned char)(yc < 0 ? 0 : yc > 255 ? 255 : yc + 0.5);
	if (!(y & 1) && !(x & 1)) {
		cp[(y / 2) * cs + x] = (unsigned char)(uc < 0 ? 0 : uc > 255 ? 255 : uc + 0.5);
		cp[(y / 2) * cs + x + 1] = (unsigned char)(vc < 0 ? 0 : vc > 255 ? 255 : vc + 0.5);
	}
}

/* RGB(0..1 线性, BT.2020 原色) → PQ 编码的 Y'/Cb/Cr */
static void rgb_to_yuv2020(const double rgb[3], double *Yp, double *cb, double *cr)
{
	double r = rgb[0], gg = rgb[1], b = rgb[2];
	double lr = pq_oetf(r), lg = pq_oetf(gg), lb = pq_oetf(b);
	double y = 0.2627 * lr + 0.6780 * lg + 0.0593 * lb;

	*Yp = y;
	*cb = (lb - y) / 1.8814;
	*cr = (lr - y) / 1.4746;
}

static int mk_dumb(unsigned w, unsigned h, int bpp, int *fd_out,
		   void **map, uint32_t *stride_out)
{
	struct drm_mode_create_dumb cd;
	struct drm_mode_map_dumb md;
	uint32_t fb = 0;
	int fd;

	memset(&cd, 0, sizeof(cd));
	cd.width = w; cd.height = h; cd.bpp = bpp;
	if (drmIoctl(g.dfd, DRM_IOCTL_MODE_CREATE_DUMB, &cd)) {
		printf("GLOUT: CREATE_DUMB 失败: %s\n", strerror(errno));
		return -1;
	}
	memset(&md, 0, sizeof(md));
	md.handle = cd.handle;
	if (drmIoctl(g.dfd, DRM_IOCTL_MODE_MAP_DUMB, &md)) {
		printf("GLOUT: MAP_DUMB 失败: %s\n", strerror(errno));
		return -1;
	}
	*map = mmap(NULL, cd.size, PROT_READ | PROT_WRITE, MAP_SHARED, g.dfd, md.offset);
	if (*map == MAP_FAILED) {
		printf("GLOUT: dumb mmap 失败: %s\n", strerror(errno));
		return -1;
	}
	if (drmPrimeHandleToFD(g.dfd, cd.handle, DRM_CLOEXEC, fd_out)) {
		printf("GLOUT: prime handle->fd 失败: %s\n", strerror(errno));
		return -1;
	}
	*stride_out = cd.pitch;
	(void)fb;
	fd = *fd_out;
	return fd;
}

int gen_testcard(unsigned w, unsigned h, int *fy, int *fc,
			unsigned *sy_out, unsigned *sc_out)
{
	void *my = NULL, *mc = NULL;
	uint32_t sy = 0, sc = 0;
	unsigned char *yp, *cp;
	unsigned x, y;
	static const double bars[6][3] = {
		{1, 1, 1}, {1, 0, 0}, {0, 1, 0}, {0, 0, 1}, {0, 1, 1}, {1, 0, 1}
	};

	if (mk_dumb(w, h, 8, fy, &my, &sy) < 0) return -1;
	if (mk_dumb(w / 2, h / 2, 16, fc, &mc, &sc) < 0) return -1;
	*sy_out = sy;
	*sc_out = sc;
	yp = my;
	cp = mc;
	for (y = 0; y < h; y++) {
		for (x = 0; x < w; x++) {
			double Yp = 0.0, cb = 0.0, cr = 0.0;
			double rgb[3] = {0, 0, 0};

			if (x < w / 2) {		/* 左：0.05 → 1000 nits 亮度斜坡 */
				double t = (double)x / (w / 2 - 1);
				double nits = 0.05 * pow(1000.0 / 0.05, t);

				rgb[0] = rgb[1] = rgb[2] = nits / 1000.0;
			} else if (y < h / 2) {	/* 右上：彩条（各 300 nits）*/
				int idx = (x - w / 2) * 6 / (w / 2);

				if (idx > 5) idx = 5;
				rgb[0] = bars[idx][0] * 0.3;
				rgb[1] = bars[idx][1] * 0.3;
				rgb[2] = bars[idx][2] * 0.3;
			} else {		/* 右下：灰阶 1/5/20/100/1000 nits */
				static const double g_nt[5] = {1, 5, 20, 100, 1000};
				int idx = (x - w / 2) * 5 / (w / 2);

				if (idx > 4) idx = 4;
				rgb[0] = rgb[1] = rgb[2] = g_nt[idx] / 1000.0;
			}
			rgb_to_yuv2020(rgb, &Yp, &cb, &cr);
			put_yuv(yp, cp, sy, sc, x, y, Yp, cb, cr);
		}
	}
	(void)my; (void)mc;
	return 0;
}

/* ---------- 独立测试程序 ---------- */
#ifndef GLOUT_NO_MAIN
int main(int argc, char **argv)
{
	unsigned w = 1280, h = 720, i, n = 60;
	int fdy = -1, fdc = -1;
	unsigned sy = 0, sc = 0;
	double t0, fps;

	if (argc > 1 && !strcmp(argv[1], "-f")) {	/* 只看 LUT 拟合误差 */
		float lut[256 * 4], c[MAXD + 1], gg[MAXD + 1];
		int d;

		build_lut(lut);
		if (argc > 2 && !strcmp(argv[2], "dump")) {
			for (d = 0; d < 256; d++)
				printf("%d %.6f %.6f %.6f\n", d, lut_n(d),
				       lut[d * 4], lut[d * 4 + 1]);
			return 0;
		}
		for (d = 3; d <= 12; d++) {
			double e1 = fit_poly(lut, 0, c, d);
			double e2 = fit_poly(lut, 1, gg, d);

			printf("deg %2d: code 误差 %.5f (%.2f/255 码)  gain 误差 %.5f\n",
			       d, e1, e1 * 219.0, e2);
		}
		return 0;
	}
	if (argc > 2) w = atoi(argv[2]);
	if (argc > 3) h = atoi(argv[3]);
	if (argc > 1 && !strcmp(argv[1], "-t")) {
		/* 测试卡 */
	} else {
		printf("用法: %s -t [源宽 源高] [帧数]\n", argv[0]);
		return 1;
	}
	if (argc > 4) n = atoi(argv[4]);
	if (getenv("PAR")) {		/* PAR=16:15 模拟非方形像素，看黑边对不对 */
		unsigned a = 1, b = 1;

		sscanf(getenv("PAR"), "%u:%u", &a, &b);
		glout_set_par(a, b);
	}
	if (glout_init(w, h) < 0) return 1;
	if (gen_testcard(w, h, &fdy, &fdc, &sy, &sc) < 0) return 1;
	t0 = now_s();
	for (i = 0; i < n; i++) {
		if (glout_frame(fdy, fdc, w, h, sy, sc) < 0) {
			printf("第 %u 帧失败\n", i);
			break;
		}
	}
	fps = i / (now_s() - t0);
	glout_perf_print();
	printf("GLOUT: %u 帧, %.1f fps (源 %ux%u → 屏 %ux%u)\n",
	       i, fps, w, h, g.dw, g.dh);
	return 0;
}
#endif /* GLOUT_NO_MAIN */
