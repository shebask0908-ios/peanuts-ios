// OpenGL → Metal layer for games that render with OpenGL through EGL (Digimon Story Cyber Sleuth: Complete Edition: Media.Vision's MVGL engine on NVIDIA's desktop GL 4.5 core
// driver, subsdk0, which the host does not load; Balatro: LÖVE 11.4 on SDL, the same driver). main imports the EGL functions, which bind to the ones here through the host's import
// table (hle.h swhle). GL functions use that same table for direct imports and eglGetProcAddress (a glad loader asks for 2,956 names; Digimon's code calls 79 of them,
// LÖVE's about 150, counted with dm/tools/loader_census.py). Only those are implemented; every other loader name gets a null pointer (DM_GL_STUBS=1: a stub that reports its first call).
// LÖVE takes the core profile's paths (GL_CONTEXT_PROFILE_MASK): its vertex streams are persistently mapped buffers (glBufferStorage, glMapBufferRange) that fences
// (glFenceSync / glClientWaitSync) keep the CPU from rewriting while a frame reads them; with a compatibility profile it would draw from client memory, which Metal cannot.
// Model:
//   · one context, used from the thread that made it current; GL calls are encoded into Metal as they come: one MTLCommandBuffer per frame on this layer's own queue,
//     committed at eglSwapBuffers (signalling g_ev with its serial for the present path), a render encoder per stretch of draws into one framebuffer;
//   · rendering keeps GL's orientation: images are stored bottom row first, viewports are flipped (negative height), the winding is reversed, and the present flips the
//     window image (lower-left origin passed to mtl_present_ext); scissor rectangles and gl_FragCoord then need no change;
//   · the window surface is three textures registered with the NVN layer's present path (mtl_ext_tex), as the Vulkan layer's swapchain, plus a depth / stencil texture;
//   · buffers are shared MTLBuffers; glBufferData on a buffer the GPU may still read gets a new one (orphaning, as GL drivers do);
//   · textures are created on first use from the levels given so far (the game defines a texture level by level, and Metal needs the level count up front); an upload into a
//     texture the GPU may still read goes through a blit in command order, any other is a CPU write;
//   · shaders come from the offline library built by dm/gfx/tools/gl_shaders.py (<DM_MSL_DIR>/gl/): a shader is found by the hash of its source and its stage; its table row lists the
//     vertex inputs, the members of its default uniform block (glUniform* writes CPU copies, snapshotted into transient buffers) and its samplers. Each stage reads all its
//     resources through one argument buffer at buffer(0), independent of GL's binding numbers and Metal's 16 direct sampler slots. Mac capture uses the same compiler for missing stages.
//     glGetAttribLocation returns the Metal attribute index of the input, so the game's attribute index is the Metal one; vertex buffers are at slot 30 − index.
// Environment: DM_GL_LOG=1 logs object creation and the deletion of shaders and programs; DM_GL_CAPTURE=<dir> writes every shader source the game compiles (<key>.vert / <key>.frag, read by gl_shaders.py).
#include "../../host/hle.h"
#include "../nvn/nvn_mtl.h"
#include "../nvn/host_msl.h"
#include "gl_aliases.h"
#import <Metal/Metal.h>
#include <CommonCrypto/CommonDigest.h>
#include <TargetConditionals.h>
#include <mach/mach.h>
#include <math.h>
#include <limits.h>   /* r159 (02-4): INT_MAX propio, no de rebote */
#include <stdatomic.h>
#include <time.h>
#include <fcntl.h>   /* r199 (03-2/03-5): open O_NONBLOCK/O_NOFOLLOW */
#include <sys/stat.h>
#include <unistd.h>
#include "../../../peanuts/host/bounded_row.h"   /* r199 (03-2): filas de tabla acotadas, como el gemelo VK */
#if TARGET_OS_OSX
#include <crt_externs.h>
#include <signal.h>
#include <spawn.h>
#include <sys/wait.h>
#endif

int mtl_fps_target(void);
int mtl_link_active(void); int mtl_link_wait_tick(int vsyncs, uint64_t timeout_ns);   // nvn_mtl.m
void dm_vi_layer_size(int *w, int *h);   // hle_vi.c: the size of the last sized vi::CreateLayer

#define GLOG(...) LOG("[gl] " __VA_ARGS__)
/* r129 (02-9): atomico como el de VK (r125 02-5) */
/* r160 (02-1): exchange por repeticion ya dicha; cargar primero */
#define RED1(...) do { static _Atomic int once_; if (!atomic_load_explicit(&once_, memory_order_relaxed) && !atomic_exchange(&once_, 1)) { LOG("[gl] [RED] " __VA_ARGS__); } } while (0)
static _Atomic int g_log;
#define OLOG(...) do { if (atomic_load(&g_log)) GLOG(__VA_ARGS__); } while (0)
/* r138 (03-6/03-7): los bool GL se leian por presencia o atoi:
 * DM_GL_FBLOG=0/false encendia, DM_GL_LOG=1junk/2 encendia y un
 * atoi enorme es UB. Bool exacto como el resto del arbol, basura
 * en rojo y apagado, sin ecoar el valor. */
/* r140 (03-10): DM_GL_CAPTURE/COMPILER guardaban el puntero de
 * getenv (un setenv posterior lo liberaba, como DM_GLSLC_CAPTURE
 * en r139) y solo-espacios o con espacio final creaba otra
 * carpeta / buscaba otro compilador. Copia recortada, vive lo
 * que el proceso; vacio = no puesto. */
static const char *gl_env_copy(const char *name) {
    const char *e = getenv(name);
    if (!e || strnlen(e, 4353) > 4352) return NULL;   /* r198 (03-2): recorte/strlen/malloc escaneaban y copiaban un env enorme entero por una ruta/comando (PATH_MAX y margen de recorte) */
    while (*e == ' ' || *e == '\t' || *e == '\r' || *e == '\n') e++;   /* r152 (03-9): CRLF de cabeza, como la cola */
    size_t n = strlen(e);
    while (n && (e[n - 1] == ' ' || e[n - 1] == '\t' || e[n - 1] == '\r' || e[n - 1] == '\n')) n--;
    if (!n) return NULL;
    char *copy = malloc(n + 1);
    if (!copy) return NULL;
    memcpy(copy, e, n); copy[n] = 0;
    return copy;
}
static int gl_env_bool(const char *name) {
    /* r142 (03-9): bool exacto sin recorte: " 1"/"1\r\n" de env.txt
     * apagaba con [RED]. Recorte como gl_env_copy; solo-espacios =
     * no puesto. */
    const char *e = getenv(name);
    if (!e) return 0;
    if (strnlen(e, 257) > 256) { GLOG("[RED] %s: not a boolean (want 1/true/on or 0/false/off); off", name); return 0; }   /* r198 (03-2): idem, por un bool corto */
    while (*e == ' ' || *e == '\t' || *e == '\r' || *e == '\n') e++;   /* r152 (03-9): CRLF de cabeza, como la cola */
    size_t n = strlen(e);
    while (n && (e[n - 1] == ' ' || e[n - 1] == '\t' || e[n - 1] == '\r' || e[n - 1] == '\n')) n--;
    int on = (n == 1 && e[0] == '1') || (n == 4 && !strncmp(e, "true", 4)) || (n == 2 && !strncmp(e, "on", 2));
    int off = !n || (n == 1 && e[0] == '0') || (n == 5 && !strncmp(e, "false", 5)) || (n == 3 && !strncmp(e, "off", 3));
    if (!on && !off)
        GLOG("[RED] %s: not a boolean (want 1/true/on or 0/false/off); off", name);
    return on;
}
/* r142 (03-9): copia recortada en pila de un env de ruta/comando;
 * NULL si no puesto/solo-espacios/demasiado largo (sin truncar). */
static const char *gl_env_path(const char *name, char *buf, size_t cap) {
    const char *e = getenv(name);
    if (!e || !buf || !cap || cap > SIZE_MAX - 257 || strnlen(e, cap + 257) > cap + 256) return NULL;   /* r198 (03-2): idem, con el margen de recorte sobre cap */
    while (*e == ' ' || *e == '\t' || *e == '\r' || *e == '\n') e++;   /* r152 (03-9): CRLF de cabeza, como la cola */
    size_t n = strlen(e);
    while (n && (e[n - 1] == ' ' || e[n - 1] == '\t' || e[n - 1] == '\r' || e[n - 1] == '\n')) n--;
    if (!n || n >= cap) return NULL;
    memcpy(buf, e, n); buf[n] = 0;
    return buf;
}

typedef uint32_t GLenum, GLuint, GLbitfield; typedef int32_t GLint, GLsizei; typedef float GLfloat; typedef double GLdouble; typedef char GLchar; typedef intptr_t GLsizeiptr, GLintptr;
typedef void *EGLDisplay, *EGLConfig, *EGLContext, *EGLSurface; typedef int32_t EGLint; typedef uint32_t EGLBoolean, EGLenum;

// GL: one GL function, registered in the host's import table for both direct imports and eglGetProcAddress. GLB: the same, run on the thread's big host stack
// (hle_bigstack.c, register arguments only) for the functions that call into Metal: a game thread's stack can be small. EGL uses the same import table and big-stack entry.
// GLboolean and other arguments narrower than 32 bits are taken as uint32_t and truncated here (hle.h: Switch callers do not extend them)
// Serialize entry to the GL encoder and select the calling thread's EGL state.
// Stack arguments use the guest ABI. GL_SPLIT_STACK names the few calls with
// arguments beyond x0–x7 that pack them before entering the big host stack.
static void gl_enter(void) __attribute__((used));
static void gl_leave(void) __attribute__((used));
static void gl_wait_begin(void);
static void gl_wait_end(void);
static int sync_wait(id<MTLSharedEvent> event, uint64_t serial, uint64_t timeout_ns);   /* r206 (02-3): query_result espera su serial, no el drain entero */
__asm__(
    ".text\n.p2align 2\n_dm_gl_call:\n"
    "    sub sp, sp, #0xf0\n"
    "    stp x29, x30, [sp, #0xe0]\n"
    "    add x29, sp, #0xe0\n"
    "    stp x0, x1, [sp, #0x40]\n"
    "    stp x2, x3, [sp, #0x50]\n"
    "    stp x4, x5, [sp, #0x60]\n"
    "    stp x6, x7, [sp, #0x70]\n"
    "    stp x8, x16, [sp, #0x80]\n"
    "    stp d0, d1, [sp, #0x90]\n"
    "    stp d2, d3, [sp, #0xa0]\n"
    "    stp d4, d5, [sp, #0xb0]\n"
    "    stp d6, d7, [sp, #0xc0]\n"
    "    cbz x17, 1f\n"
    "    add x9, sp, #0xf0\n"
    "    mov x10, sp\n"
    "2:  ldr x11, [x9], #8\n"
    "    str x11, [x10], #8\n"
    "    subs x17, x17, #8\n"
    "    b.ne 2b\n"
    "1:  bl _gl_enter\n"
    "    ldp x0, x1, [sp, #0x40]\n"
    "    ldp x2, x3, [sp, #0x50]\n"
    "    ldp x4, x5, [sp, #0x60]\n"
    "    ldp x6, x7, [sp, #0x70]\n"
    "    ldp x8, x16, [sp, #0x80]\n"
    "    ldp d0, d1, [sp, #0x90]\n"
    "    ldp d2, d3, [sp, #0xa0]\n"
    "    ldp d4, d5, [sp, #0xb0]\n"
    "    ldp d6, d7, [sp, #0xc0]\n"
    "    blr x16\n"
    "    str x0, [sp, #0x40]\n"
    "    str d0, [sp, #0x90]\n"
    "    bl _gl_leave\n"
    "    ldr x0, [sp, #0x40]\n"
    "    ldr d0, [sp, #0x90]\n"
    "    ldp x29, x30, [sp, #0xe0]\n"
    "    add sp, sp, #0xf0\n"
    "    ret\n");

#define GL_STRING_INNER(x) #x
#define GL_STRING(x) GL_STRING_INNER(x)
#define GL_GUARD(fn, stack)                                                                     \
    extern const char fn##_ctx[];                                                              \
    __asm__(".text\n.p2align 2\n_" #fn "_ctx:\n"                                             \
            "    adrp x16, _" #fn "@PAGE\n    add x16, x16, _" #fn "@PAGEOFF\n"                 \
            "    mov x17, #" GL_STRING(stack) "\n    b _dm_gl_call\n")
#define GL_SPLIT_STACK(name, ret, stack, ...)                                                    \
    static ret h_##name(__VA_ARGS__) __attribute__((used));                                     \
    GL_GUARD(h_##name, stack);                                                                 \
    DM_REGISTER("swhle", hle_ent, e_##name, {#name, (void *)h_##name##_ctx});                    \
    static ret h_##name(__VA_ARGS__)
#define GL(name, ret, ...) GL_SPLIT_STACK(name, ret, 0, __VA_ARGS__)
#define BIGSTUB_AS(entry, fn)                                                                  \
    extern const char entry[];                                                                \
    __asm__(".text\n.p2align 2\n.globl _" #entry "\n.private_extern _" #entry "\n_" #entry ":\n" \
            "    adrp x16, _" #fn "@PAGE\n    add x16, x16, _" #fn "@PAGEOFF\n"                 \
            "    b _dm_bigstack_enter\n")
#define BIGSTUB(fn) BIGSTUB_AS(fn##_bs, fn)
#define GLB(name, ret, ...)                                                                     \
    static ret h_##name(__VA_ARGS__) __attribute__((used));                                     \
    GL_GUARD(h_##name, 0);                                                                     \
    BIGSTUB_AS(h_##name##_bs, h_##name##_ctx);                                                   \
    DM_REGISTER("swhle", hle_ent, e_##name, {#name, (void *)h_##name##_bs});                     \
    static ret h_##name(__VA_ARGS__)
#define EGL(name, ret, ...) GLB(name, ret, __VA_ARGS__)

// ---------- GL enums ----------
enum {
    GL_NO_ERROR = 0, GL_INVALID_ENUM = 0x500, GL_INVALID_VALUE, GL_INVALID_OPERATION, GL_OUT_OF_MEMORY = 0x505,
    GL_POINTS = 0, GL_LINES, GL_LINE_LOOP, GL_LINE_STRIP, GL_TRIANGLES, GL_TRIANGLE_STRIP, GL_TRIANGLE_FAN, GL_QUADS,
    GL_NEVER = 0x200, GL_SRC_COLOR = 0x300, GL_ONE_MINUS_SRC_COLOR, GL_SRC_ALPHA, GL_ONE_MINUS_SRC_ALPHA, GL_DST_ALPHA, GL_ONE_MINUS_DST_ALPHA, GL_DST_COLOR,
    GL_ONE_MINUS_DST_COLOR, GL_SRC_ALPHA_SATURATE,
    GL_FRONT = 0x404, GL_BACK = 0x405, GL_FRONT_AND_BACK = 0x408,
    GL_CULL_FACE = 0xb44, GL_DEPTH_TEST = 0xb71, GL_STENCIL_TEST = 0xb90, GL_VIEWPORT = 0xba2, GL_BLEND = 0xbe2, GL_SCISSOR_TEST = 0xc11,
    GL_UNPACK_ROW_LENGTH = 0xcf2, GL_UNPACK_ALIGNMENT = 0xcf5, GL_MAX_TEXTURE_SIZE = 0xd33, GL_INDEX_SHIFT = 0xd12, GL_INDEX_OFFSET = 0xd13,
    GL_TEXTURE_2D = 0xde1, GL_TEXTURE_BORDER_COLOR = 0x1004,
    GL_BYTE = 0x1400, GL_UNSIGNED_BYTE, GL_SHORT, GL_UNSIGNED_SHORT, GL_INT, GL_UNSIGNED_INT, GL_FLOAT, GL_HALF_FLOAT = 0x140b,
    GL_INVERT = 0x150a, GL_COLOR_INDEX = 0x1900, GL_STENCIL_INDEX = 0x1901, GL_DEPTH_COMPONENT = 0x1902, GL_RED = 0x1903, GL_GREEN, GL_BLUE, GL_ALPHA, GL_RGB, GL_RGBA,
    GL_LUMINANCE, GL_LUMINANCE_ALPHA,
    GL_KEEP = 0x1e00, GL_REPLACE, GL_INCR, GL_DECR, GL_VENDOR = 0x1f00, GL_RENDERER, GL_VERSION, GL_EXTENSIONS,
    GL_CLIP_DISTANCE0 = 0x3000, GL_MAX_CLIP_DISTANCES = 0xd32,
    GL_NEAREST = 0x2600, GL_LINEAR, GL_NEAREST_MIPMAP_NEAREST = 0x2700, GL_LINEAR_MIPMAP_NEAREST, GL_NEAREST_MIPMAP_LINEAR, GL_LINEAR_MIPMAP_LINEAR,
    GL_TEXTURE_MAG_FILTER = 0x2800, GL_TEXTURE_MIN_FILTER, GL_TEXTURE_WRAP_S, GL_TEXTURE_WRAP_T, GL_CLAMP = 0x2900, GL_REPEAT,
    GL_FUNC_ADD = 0x8006, GL_MIN, GL_MAX, GL_FUNC_SUBTRACT = 0x800a, GL_FUNC_REVERSE_SUBTRACT,
    GL_UNSIGNED_SHORT_4_4_4_4 = 0x8033, GL_UNSIGNED_SHORT_5_5_5_1, GL_POLYGON_OFFSET_FILL = 0x8037,
    GL_RGB8 = 0x8051, GL_RGBA4 = 0x8056, GL_RGB5_A1, GL_RGBA8, GL_RGB10_A2, GL_RGBA16 = 0x805b,
    GL_TEXTURE_WRAP_R = 0x8072, GL_COLOR_TABLE = 0x80d0, GL_BGRA = 0x80e1,
    GL_MAX_ELEMENTS_VERTICES = 0x80e8, GL_MAX_ELEMENTS_INDICES = 0x80e9,
    GL_CLAMP_TO_BORDER = 0x812d, GL_CLAMP_TO_EDGE = 0x812f, GL_TEXTURE_MIN_LOD = 0x813a, GL_TEXTURE_MAX_LOD, GL_TEXTURE_MAX_LEVEL = 0x813d,
    GL_GENERATE_MIPMAP = 0x8191,
    GL_DEPTH_COMPONENT16 = 0x81a5, GL_DEPTH_COMPONENT24, GL_DEPTH_COMPONENT32,
    GL_MAJOR_VERSION = 0x821b, GL_MINOR_VERSION, GL_NUM_EXTENSIONS, GL_RG = 0x8227, GL_RG_INTEGER, GL_R8, GL_RG8 = 0x822b, GL_RG16, GL_R16F, GL_R32F, GL_RG16F, GL_RG32F,
    GL_R16UI = 0x8234, GL_RG32UI = 0x823c, GL_RGBA32UI = 0x8d70, GL_RED_INTEGER = 0x8d94, GL_RGBA_INTEGER = 0x8d99, GL_INT_2_10_10_10_REV = 0x8d9f,
    GL_UNSIGNED_SHORT_5_6_5 = 0x8363, GL_UNSIGNED_INT_2_10_10_10_REV = 0x8368, GL_MIRRORED_REPEAT = 0x8370,
    GL_COMPRESSED_RGB_S3TC_DXT1 = 0x83f0, GL_COMPRESSED_RGBA_S3TC_DXT1, GL_COMPRESSED_RGBA_S3TC_DXT3, GL_COMPRESSED_RGBA_S3TC_DXT5,
    GL_TEXTURE0 = 0x84c0, GL_MAX_RENDERBUFFER_SIZE = 0x84e8, GL_DEPTH_STENCIL = 0x84f9, GL_UNSIGNED_INT_24_8 = 0x84fa, GL_MAX_TEXTURE_LOD_BIAS = 0x84fd,
    GL_TEXTURE_MAX_ANISOTROPY = 0x84fe, GL_MAX_TEXTURE_MAX_ANISOTROPY, GL_TEXTURE_LOD_BIAS = 0x8501,
    GL_INCR_WRAP = 0x8507, GL_DECR_WRAP, GL_TEXTURE_CUBE_MAP = 0x8513, GL_TEXTURE_CUBE_MAP_POSITIVE_X = 0x8515, GL_TEXTURE_CUBE_MAP_NEGATIVE_Z = 0x851a,
    GL_MAX_VERTEX_ATTRIBS = 0x8869, GL_MAX_TEXTURE_IMAGE_UNITS = 0x8872, GL_RGBA32F = 0x8814, GL_RGB32F, GL_RGBA16F = 0x881a, GL_RGB16F,
    GL_TEXTURE_COMPARE_MODE = 0x884c, GL_TEXTURE_COMPARE_FUNC,
    GL_ARRAY_BUFFER = 0x8892, GL_ELEMENT_ARRAY_BUFFER, GL_DEPTH24_STENCIL8 = 0x88f0, GL_UNIFORM_BUFFER = 0x8a11,
    GL_FRAGMENT_SHADER = 0x8b30, GL_VERTEX_SHADER, GL_MAX_COMBINED_TEXTURE_IMAGE_UNITS = 0x8b4d, GL_SHADER_TYPE = 0x8b4f, GL_DELETE_STATUS = 0x8b80, GL_COMPILE_STATUS,
    GL_LINK_STATUS, GL_VALIDATE_STATUS, GL_INFO_LOG_LENGTH, GL_ATTACHED_SHADERS, GL_ACTIVE_UNIFORMS, GL_ACTIVE_UNIFORM_MAX_LENGTH, GL_SHADER_SOURCE_LENGTH,
    GL_ACTIVE_ATTRIBUTES, GL_ACTIVE_ATTRIBUTE_MAX_LENGTH, GL_SHADING_LANGUAGE_VERSION = 0x8b8c, GL_CURRENT_PROGRAM,
    GL_R11F_G11F_B10F = 0x8c3a, GL_UNSIGNED_INT_10F_11F_11F_REV = 0x8c3b, GL_SRGB8_ALPHA8 = 0x8c43,
    GL_TEXTURE_BUFFER = 0x8c2a, GL_MAX_TEXTURE_BUFFER_SIZE, GL_TEXTURE_BINDING_BUFFER,
    GL_SAMPLER_BUFFER = 0x8dc2, GL_UNSIGNED_INT_SAMPLER_2D = 0x8dd2,
    GL_COMPRESSED_SRGB_S3TC_DXT1 = 0x8c4c, GL_COMPRESSED_SRGB_ALPHA_S3TC_DXT1, GL_COMPRESSED_SRGB_ALPHA_S3TC_DXT3,
    GL_COMPRESSED_SRGB_ALPHA_S3TC_DXT5, GL_DEPTH_COMPONENT32F = 0x8cac, GL_DEPTH32F_STENCIL8,
    GL_FRAMEBUFFER_BINDING = 0x8ca6, GL_RENDERBUFFER_BINDING, GL_COLOR_ATTACHMENT0 = 0x8ce0, GL_DEPTH_ATTACHMENT = 0x8d00, GL_STENCIL_ATTACHMENT = 0x8d20,
    GL_FRAMEBUFFER = 0x8d40, GL_RENDERBUFFER, GL_STENCIL_INDEX8 = 0x8d48, GL_RGB565 = 0x8d62, GL_MAX_SAMPLES = 0x8d57,
    GL_COMPRESSED_RED_RGTC1 = 0x8dbb, GL_COMPRESSED_SIGNED_RED_RGTC1, GL_COMPRESSED_RG_RGTC2, GL_COMPRESSED_SIGNED_RG_RGTC2,
    GL_SHADER_BINARY_FORMATS = 0x8df8, GL_NUM_SHADER_BINARY_FORMATS, GL_SHADER_COMPILER,
    GL_MAX_VERTEX_UNIFORM_VECTORS = 0x8dfb, GL_MAX_VARYING_VECTORS, GL_MAX_FRAGMENT_UNIFORM_VECTORS,
    GL_COMPRESSED_RGBA_BPTC_UNORM = 0x8e8c, GL_COMPRESSED_SRGB_ALPHA_BPTC_UNORM, GL_COMPRESSED_RGB_BPTC_SIGNED_FLOAT, GL_COMPRESSED_RGB_BPTC_UNSIGNED_FLOAT,
    GL_COMPRESSED_R11_EAC = 0x9270, GL_COMPRESSED_SIGNED_R11_EAC, GL_COMPRESSED_RG11_EAC, GL_COMPRESSED_SIGNED_RG11_EAC,
    GL_COMPRESSED_RGB8_ETC2, GL_COMPRESSED_SRGB8_ETC2, GL_COMPRESSED_RGB8_PUNCHTHROUGH_ALPHA1_ETC2, GL_COMPRESSED_SRGB8_PUNCHTHROUGH_ALPHA1_ETC2,
    GL_COMPRESSED_RGBA8_ETC2_EAC, GL_COMPRESSED_SRGB8_ALPHA8_ETC2_EAC,
    GL_COMPRESSED_RGBA_ASTC_4x4 = 0x93b0, GL_COMPRESSED_SRGB8_ALPHA8_ASTC_4x4 = 0x93d0,
    GL_DEPTH_STENCIL_ATTACHMENT = 0x821a,
    GL_BLEND_COLOR = 0x8005, GL_SAMPLE_MASK = 0x8e51, GL_MAX_SAMPLE_MASK_WORDS = 0x8e59,
    GL_QUERY_RESULT = 0x8866, GL_QUERY_RESULT_AVAILABLE, GL_SAMPLES_PASSED = 0x8914, GL_TIMESTAMP = 0x8e28,
    GL_READ_ONLY = 0x88b8, GL_WRITE_ONLY = 0x88b9, GL_READ_WRITE = 0x88ba,
    GL_PIXEL_PACK_BUFFER = 0x88eb, GL_PIXEL_UNPACK_BUFFER = 0x88ec, GL_PIXEL_PACK_BUFFER_BINDING = 0x88ed, GL_PIXEL_UNPACK_BUFFER_BINDING = 0x88ef,
    GL_GEOMETRY_SHADER = 0x8dd9,
    GL_ANY_SAMPLES_PASSED = 0x8c2f, GL_ANY_SAMPLES_PASSED_CONSERVATIVE = 0x8d6a,
    GL_CW = 0x900, GL_CCW, GL_POINT_SIZE = 0xb11, GL_POINT_SIZE_RANGE, GL_CULL_FACE_MODE = 0xb45, GL_FRONT_FACE, GL_SCISSOR_BOX = 0xc10, GL_PACK_ALIGNMENT = 0xd05,
    GL_MAX_VIEWPORT_DIMS = 0xd3a, GL_COLOR = 0x1800, GL_DEPTH, GL_STENCIL, GL_ZERO = 0, GL_ONE = 1,
    GL_TEXTURE_BINDING_3D = 0x806a, GL_TEXTURE_3D = 0x806f, GL_MAX_3D_TEXTURE_SIZE = 0x8073, GL_SAMPLE_BUFFERS = 0x80a8, GL_SAMPLES, GL_CONTEXT_FLAGS = 0x821e,
    GL_ALIASED_POINT_SIZE_RANGE = 0x846d, GL_TEXTURE_BINDING_CUBE_MAP = 0x8514, GL_MAX_CUBE_MAP_TEXTURE_SIZE = 0x851c, GL_MAX_DRAW_BUFFERS = 0x8824, GL_MAX_ARRAY_TEXTURE_LAYERS = 0x88ff,
    GL_FLOAT_VEC2 = 0x8b50, GL_FLOAT_VEC3, GL_FLOAT_VEC4, GL_INT_VEC2, GL_INT_VEC3, GL_INT_VEC4, GL_BOOL, GL_FLOAT_MAT2 = 0x8b5a, GL_FLOAT_MAT3, GL_FLOAT_MAT4, GL_SAMPLER_2D = 0x8b5e,
    GL_SAMPLER_3D, GL_SAMPLER_CUBE, GL_SAMPLER_2D_SHADOW = 0x8b62, GL_FLOAT_MAT2x3 = 0x8b65, GL_FLOAT_MAT2x4, GL_FLOAT_MAT3x2, GL_FLOAT_MAT3x4, GL_FLOAT_MAT4x2, GL_FLOAT_MAT4x3, GL_TEXTURE_2D_ARRAY = 0x8c1a, GL_TEXTURE_BINDING_2D_ARRAY = 0x8c1d,
    GL_READ_FRAMEBUFFER = 0x8ca8, GL_DRAW_FRAMEBUFFER, GL_READ_FRAMEBUFFER_BINDING, GL_RENDERBUFFER_SAMPLES, GL_FRAMEBUFFER_COMPLETE = 0x8cd5,
    GL_FRAMEBUFFER_INCOMPLETE_ATTACHMENT = 0x8cd6, GL_FRAMEBUFFER_INCOMPLETE_MISSING_ATTACHMENT = 0x8cd7, GL_FRAMEBUFFER_UNSUPPORTED = 0x8cdd,
    GL_MAX_COLOR_ATTACHMENTS = 0x8cdf, GL_FRAMEBUFFER_INCOMPLETE_MULTISAMPLE = 0x8d56,
    GL_RENDERBUFFER_WIDTH = 0x8d42, GL_RENDERBUFFER_HEIGHT, GL_RENDERBUFFER_INTERNAL_FORMAT, GL_FRAMEBUFFER_SRGB = 0x8db9, GL_SAMPLER_2D_ARRAY = 0x8dc1,
    GL_UNSIGNED_INT_VEC2 = 0x8dc6, GL_UNSIGNED_INT_VEC3, GL_UNSIGNED_INT_VEC4, GL_TEXTURE_SWIZZLE_R = 0x8e42, GL_TEXTURE_SWIZZLE_A = 0x8e45, GL_TEXTURE_SWIZZLE_RGBA = 0x8e46,
    GL_OBJECT_TYPE = 0x9112, GL_SYNC_CONDITION, GL_SYNC_STATUS, GL_SYNC_FLAGS, GL_SYNC_FENCE, GL_SYNC_GPU_COMMANDS_COMPLETE, GL_UNSIGNALED, GL_SIGNALED,
    GL_ALREADY_SIGNALED, GL_TIMEOUT_EXPIRED, GL_CONDITION_SATISFIED, GL_CONTEXT_PROFILE_MASK = 0x9126,
};
#define GL_MAP_READ_BIT 0x1
#define GL_MAP_WRITE_BIT 0x2
#define GL_MAP_INVALIDATE_RANGE_BIT 0x4
#define GL_MAP_INVALIDATE_BUFFER_BIT 0x8
#define GL_MAP_UNSYNCHRONIZED_BIT 0x20
#define GL_MAP_PERSISTENT_BIT 0x40
#define GL_DYNAMIC_STORAGE_BIT 0x100
#define GL_SYNC_FLUSH_COMMANDS_BIT 0x1
#define GL_COLOR_BUFFER_BIT 0x4000
#define GL_DEPTH_BUFFER_BIT 0x100
#define GL_STENCIL_BUFFER_BIT 0x400
#define NGL_COLORS 8
#define NUNITS 96

static uint32_t umin(uint32_t a, uint32_t b) { return a < b ? a : b; }
static uint32_t umax(uint32_t a, uint32_t b) { return a > b ? a : b; }
static void *zalloc(size_t n) { void *p = calloc(1, n); if (!p) die("[gl] out of memory %zu", n); return p; }

// ---------- Device-wide state ----------
static id<MTLDevice> g_dev;
static id<MTLCommandQueue> g_q;
static id<MTLSharedEvent> g_ev;                  // signalled with a command buffer's serial at its end
static id<MTLTexture> g_tex0, g_cube0, g_tex3d0, g_arr0, g_uint0, g_tbuf0;   // opaque black for incomplete textures
static id<MTLSamplerState> g_samp0;
static id<MTLLibrary> g_lib, g_util;             // the game's shaders; the layer's own (clears)
/* r228 (02-1): g_util solo se pedia en dev_init (pthread_once): un
 * fallo transitorio de host_msl_lib dejaba los clears parciales y
 * el readback BC sin libreria para todo el proceso, aunque la
 * cache negativa de host_msl caduca al minuto. Reintentar al usar;
 * host_msl ya frena la recompilacion. */
static id<MTLLibrary> util_lib(void) {
    if (!g_util && g_dev) { NSError *err = nil; g_util = host_msl_lib(g_dev, nil, "gl_util", &err); }
    return g_util;
}
static const char *g_capture_dir, *g_capture_compiler;
static uint64_t g_serial = 1;                    // serial of the command buffer being recorded (g_cb); committed ones have lower serials
static _Atomic uint64_t g_done;                  // highest serial whose command buffer has completed

// r24: classic-Metal device lost, as in hle_vk.m: tell the front end once
// instead of only logging the first failed command buffers.
__attribute__((weak_import)) void front_gpu_lost(void);   /* r128 (02-2): weak no es weak_import en Mach-O */
static _Atomic int g_gl_gpu_lost;
static int gl_gpu_err_revoked(NSError *e, int depth) {
    if (!e || depth > 3) return 0;
    if ([e.domain isEqualToString:MTLCommandBufferErrorDomain] &&
        (e.code == MTLCommandBufferErrorAccessRevoked ||
         e.code == MTLCommandBufferErrorDeviceRemoved))
        return 1;
    for (NSError *u in e.underlyingErrors)
        if (gl_gpu_err_revoked(u, depth + 1)) return 1;
    return 0;
}
static void gl_gpu_lost_check(NSError *e) {
    if (atomic_load(&g_gl_gpu_lost) || !gl_gpu_err_revoked(e, 0) || atomic_exchange(&g_gl_gpu_lost, 1)) return;   /* r162 (02-5): ya perdido, ni recorrer underlyingErrors ni exchange por error repetido */
    GLOG("[RED] GPU access revoked/device removed: no more GPU work will run");
    if (front_gpu_lost) front_gpu_lost();
}
static id<MTLCommandBuffer> g_cb;
static NSMutableSet<id<MTLSamplerState>> *g_cb_samplers;   // argument buffers do not retain the sampler states they reference
static __unsafe_unretained id g_cb_smp_fast[64];   /* r154 (02-10): 16 se quedaba corto y cada bind posterior pagaba addObject al set por draw */
static int g_cb_smp_n;
static id<MTLRenderCommandEncoder> g_enc;
static _Atomic uint64_t g_n_draw, g_n_pass, g_n_up, g_n_blit, g_n_pso, g_n_cb;
static _Atomic uint64_t g_sk_prog, g_sk_pass, g_sk_attr, g_sk_pso;   // draws dropped in draw_setup, by reason

// ---------- Shader table (<DM_MSL_DIR>/gl/gl_shaders.tsv) ----------
enum { T_FLOAT, T_VEC2, T_VEC3, T_VEC4, T_INT, T_IVEC2, T_IVEC3, T_IVEC4, T_UINT, T_UVEC2, T_UVEC3, T_UVEC4, T_BOOL,
       T_MAT2, T_MAT3, T_MAT4, T_MAT2X3, T_MAT2X4, T_MAT3X2, T_MAT3X4, T_MAT4X2, T_MAT4X3,
       T_SAMP2D, T_SAMPCUBE, T_SAMP3D, T_SAMP2DARR, T_SAMP2DSH, T_SAMPBUF, T_USAMP2D, T_OTHER };
static const char *const g_tnames[] = {"float", "vec2", "vec3", "vec4", "int", "ivec2", "ivec3", "ivec4", "uint", "uvec2", "uvec3", "uvec4", "bool",
                                       "mat2", "mat3", "mat4", "mat2x3", "mat2x4", "mat3x2", "mat3x4", "mat4x2", "mat4x3",
                                       "sampler2D", "samplerCube", "sampler3D", "sampler2DArray", "sampler2DShadow", "samplerBuffer", "usampler2D"};
static const GLenum g_tenums[] = {GL_FLOAT, GL_FLOAT_VEC2, GL_FLOAT_VEC3, GL_FLOAT_VEC4, GL_INT, GL_INT_VEC2, GL_INT_VEC3, GL_INT_VEC4, GL_UNSIGNED_INT, GL_UNSIGNED_INT_VEC2,
                                  GL_UNSIGNED_INT_VEC3, GL_UNSIGNED_INT_VEC4, GL_BOOL,
                                  GL_FLOAT_MAT2, GL_FLOAT_MAT3, GL_FLOAT_MAT4, GL_FLOAT_MAT2x3, GL_FLOAT_MAT2x4, GL_FLOAT_MAT3x2, GL_FLOAT_MAT3x4, GL_FLOAT_MAT4x2, GL_FLOAT_MAT4x3,
                                  GL_SAMPLER_2D, GL_SAMPLER_CUBE, GL_SAMPLER_3D, GL_SAMPLER_2D_ARRAY, GL_SAMPLER_2D_SHADOW, GL_SAMPLER_BUFFER, GL_UNSIGNED_INT_SAMPLER_2D, GL_FLOAT};   // glGetActiveUniform's types
/* r165 (02-8): strcmp contra los 29 nombres por token de la tabla
 * de shaders; la primera letra acota el rango (u+usampler aparte). */
static int tcode(const char *s) {
    int lo, hi;
    switch (s[0]) {
        case 'f': lo = hi = T_FLOAT; break;
        case 'v': lo = T_VEC2; hi = T_VEC4; break;
        case 'i': lo = T_INT; hi = T_IVEC4; break;
        case 'u': if (s[1] == 's') lo = hi = T_USAMP2D; else { lo = T_UINT; hi = T_UVEC4; } break;
        case 'b': lo = hi = T_BOOL; break;
        case 'm': lo = T_MAT2; hi = T_MAT4X3; break;
        case 's': lo = T_SAMP2D; hi = T_SAMPBUF; break;
        default: return T_OTHER;
    }
    for (int i = lo; i <= hi; i++) if (!strcmp(s, g_tnames[i])) return i;
    return T_OTHER;
}
static int tcomps(int t) { static const int c[] = {1, 2, 3, 4, 1, 2, 3, 4, 1, 2, 3, 4, 1, 4, 9, 16, 6, 8, 6, 12, 8, 12}; return t < T_SAMP2D ? c[t] : 1; }
static int tcols(int t) { static const int c[] = {2, 3, 4, 2, 2, 3, 3, 4, 4}; return t >= T_MAT2 && t <= T_MAT4X3 ? c[t - T_MAT2] : 0; }
static int is_samp(int t) { return t >= T_SAMP2D && t < T_OTHER; }
static int is_intt(int t) { return t >= T_INT && t <= T_BOOL; }
typedef struct { char name[48]; uint8_t slot, type; } shattr;                         // a vertex input
typedef struct { char name[48]; uint16_t off, count, stride; uint8_t type; } shuni;   // a default block member (count 0 = not an array)
typedef struct { char name[48]; uint16_t slot, count; uint8_t type; int sampler, unit; } shsamp;   // combined sampler, count 0 for scalar, unit -1 for implicit binding
#define NUBO 72   // uniform buffer binding points, GL 4.5's minimum GL_MAX_UNIFORM_BUFFER_BINDINGS
typedef struct { char name[48]; uint16_t slot; uint32_t size; int binding; } shblk; // a named uniform block: argument ID, size and GLSL binding (-1 if omitted)
typedef struct { char name[96]; uint16_t slot, count, stride, mstride; uint32_t off; uint8_t type, row_major; } shbm;   // a named block's member: its block argument ID, offset and reflected layout
typedef struct { char key[17]; int frag, depth_output, clip, ub_slot, ub_size, arg_slot, nargs, na, nu, nt, nb, nm; shattr *a; shuni *u; shsamp *t; shblk *b; shbm *m; } shinfo;
static shinfo *g_sh; static int g_nsh;
static int sh_cmp(const void *a, const void *b) { int c = memcmp(((const shinfo *)a)->key, ((const shinfo *)b)->key, 16); return c ? c : ((const shinfo *)a)->frag - ((const shinfo *)b)->frag; }
static size_t sh_chomp(char *line) {
    size_t n = strlen(line);
    if (n && line[n - 1] == '\n') { line[--n] = 0; if (n && line[n - 1] == '\r') line[--n] = 0; }
    return n;
}
static int sh_read_abi(FILE *f) {
    char line[64];
    /* r257 (03-1): fgets + strlen se detenian en un NUL embebido:
     * "# GL shader ABI 5\0basura" se aceptaba y la basura se
     * descartaba en silencio, mientras las filas de la tabla ya
     * rechazan NUL con pn_bounded_row (r199). La cabecera tambien
     * se lee como fila acotada entera: NUL, exceso o error de
     * lectura la invalidan; las cabeceras ABI 2-5 no cambian. */
    size_t got = 0; int bad = 0;
    int rc = pn_bounded_row(f, line, sizeof line, &got, &bad);
    if (rc <= 0 || bad) {
        if (rc < 0) GLOG("[RED] cannot read GL shader table header: %s", strerror(errno));
        return 0;
    }
    size_t n = sh_chomp(line);   /* r169 (02-1): el largo ya medido por sh_chomp se tiraba y strcmp recorria el prefijo comun cuatro veces */
    return n == 17 && !memcmp(line, "# GL shader ABI ", 16) && line[16] >= '2' && line[16] <= '5';   /* r169 (02-1): las mismas cuatro cabeceras exactas */
}
static void sh_free(shinfo *s) { free(s->a); free(s->u); free(s->t); free(s->b); free(s->m); }
/* r199 (03-1): sscanf %d/%u de un numero enorme de la tabla es UB
 * (el gemelo VK parsea con sh_number acotado). Parseo manual con
 * cota: signo solo donde el campo es con signo, y el valor tiene
 * que caber en el tipo; lo demas marca la fila mala como antes. */
static int sh_u32(const char **p, unsigned *out) {
    if (**p < '0' || **p > '9') return 0;
    unsigned long long v = 0;
    while (**p >= '0' && **p <= '9') { v = v * 10 + (unsigned)(*(*p)++ - '0'); if (v > 0xffffffffull) return 0; }
    *out = (unsigned)v; return 1;
}
static int sh_i32(const char **p, int *out) {
    int neg = **p == '-'; if (neg || **p == '+') (*p)++;
    unsigned v; if (!sh_u32(p, &v) || v > (neg ? 0x80000000u : 0x7fffffffu)) return 0;
    *out = neg ? (v == 0x80000000u ? INT_MIN : -(int)v) : (int)v; return 1;
}
static int sh_field(const char **p, char *out, size_t cap, char sep) {   // nombre/tipo hasta sep (o el fin si sep es 0), como %[^=] / %[^:]
    size_t n = 0;
    while (**p && **p != sep) { if (n + 1 < cap) out[n] = **p; n++; (*p)++; }
    if (!n || n >= cap) return 0;
    out[n] = 0; return 1;
}
/* r267 (03-2): el nombre de un token se guardaba tal cual: un
 * control o ESC artesanal viajaba a la introspeccion del guest
 * y a los logs que lo nombran (la clave ya se exige hex desde
 * r199). Ningun identificador GLSL lleva controles. */
static int sh_name_ctl(const char *nm) {
    for (const unsigned char *q = (const unsigned char *)nm; *q; q++)
        if (*q < 0x20 || *q == 0x7f) return 1;
    return 0;
}
static int sh_read_row(char *line, shinfo *s) {
    sh_chomp(line);
    char *rest = line, *key = strsep(&rest, "\t"), *stage = strsep(&rest, "\t"), *res = strsep(&rest, "\t");
    int is_frag = stage && !strcmp(stage, "frag");   /* r166 (02-9): strcmp(stage,"frag") dos veces por fila */
    /* r199 (03-3): la clave son 16 hex en minuscula (el hash de la
     * fuente); una con controles/ESC se aceptaba, nunca casaba, se
     * ecoaba cruda en los RED y entraba en el nombre de funcion
     * Metal. Como el gemelo VK r139: no hex, fila rechazada. */
    if (!key || !stage || strlen(key) != 16 || strspn(key, "0123456789abcdef") != 16 || (!is_frag && strcmp(stage, "vert")) || rest) return 0;   /* r249 (03-3): un campo extra tras los recursos se ignoraba */
    *s = (shinfo){.frag = is_frag, .ub_slot = -1, .arg_slot = -1, .nargs = -1};
    memcpy(s->key, key, 16);
    const char *rp = res;
    if (!res || strncmp(rp, "r:", 2) || !(rp += 2, sh_i32(&rp, &s->arg_slot)) || *rp++ != ':' || !sh_i32(&rp, &s->nargs) || (*rp && *rp != ' ') || s->nargs < 0 || s->nargs > 512 || (s->nargs ? s->arg_slot != 0 : s->arg_slot != -1)) {
        GLOG("[RED] shader %s: invalid argument buffer in the GL shader table", s->key);
        return 0;
    }
    int nargs = s->nargs;   /* r186 (02-7): s->nargs releido en cada token t/b/n/m y s->frag teniendo is_frag */
    int na = 0, nu = 0, nt = 0, nb = 0, nmem = 0;
    for (const char *c = res; *c; c++) if (c == res || c[-1] == ' ') {   /* r166 (02-9): cinco comparaciones por token */
        switch (*c) { case 'a': na++; break; case 'u': nu++; break; case 't': nt++; break; case 'n': nb++; break; case 'm': nmem++; break; } }
    s->a = zalloc((na + 1) * sizeof *s->a); s->u = zalloc((nu + 1) * sizeof *s->u); s->t = zalloc((nt + 1) * sizeof *s->t); s->b = zalloc((nb + 1) * sizeof *s->b);
    s->m = zalloc((nmem + 1) * sizeof *s->m);
    int bad = 0, seen_r = 0, seen_d = 0, seen_c = 0;   /* r249 (03-3) */
    char *save;
    for (char *t = strtok_r(res, " ", &save); t; t = strtok_r(NULL, " ", &save)) {
        char nm[96], ty[32]; unsigned a1, a2, a3; int sa;
        const char *q;   // r103: token malformado/truncado se ignoraba y la fila se aceptaba
        if (t[0] == 'd' && t[1] == ':' && t[2] == '1' && !t[3] && is_frag) {   /* r180 (02-1): strcmp contra d:1/c:1 en cada token de recursos */
            if (seen_d) bad = 1; seen_d = 1;   /* r249 (03-3): token repetido */
            s->depth_output = 1;
        } else if (t[0] == 'a' && (unsigned)s->na < (unsigned)na && (q = t + 2, t[1] == ':' && sh_field(&q, nm, 64, '=') && *q++ == '=' && sh_u32(&q, &a1) && *q++ == ':' && sh_field(&q, ty, 32, ':') && !*q) && a1 < 16 && strlen(nm) < 48) {   /* r199 (03-1) */
            shattr *x = &s->a[s->na++]; strlcpy(x->name, nm, sizeof x->name); x->slot = a1; x->type = tcode(ty);
        } else if (t[0] == 'c' && t[1] == ':' && t[2] == '1' && !t[3] && !is_frag) {   /* r180 (02-1) */
            if (seen_c) bad = 1; seen_c = 1;   /* r249 (03-3) */
            s->clip = 1;
        } else if (t[0] == 'u' && (unsigned)s->nu < (unsigned)nu && (q = t + 2, t[1] == ':' && sh_field(&q, nm, 64, '=') && *q++ == '=' && sh_u32(&q, &a1) && *q++ == ':' && sh_field(&q, ty, 32, ':') && *q++ == ':' && sh_u32(&q, &a2) && *q++ == ':' && sh_u32(&q, &a3) && !*q) && strlen(nm) < 48 && a1 <= 65535 && a2 <= 65535 && a3 <= 65535) {   /* r199 (03-1) */
            shuni *x = &s->u[s->nu++]; strlcpy(x->name, nm, sizeof x->name); x->off = a1; x->type = tcode(ty); x->count = a2; x->stride = a3;
        } else if (t[0] == 't' && (unsigned)s->nt < (unsigned)nt) {
            unsigned count = 0; int unit = -1;
            const char *q2 = t + 2;   /* r199 (03-1): sin sscanf %d/%u */
            int n = t[1] == ':' && sh_field(&q2, nm, 64, '=') && *q2++ == '=' && sh_u32(&q2, &a1) && *q2++ == ':' && sh_i32(&q2, &sa) && *q2++ == ':' && sh_field(&q2, ty, 32, ':') ? 4 : 0;
            if (n == 4 && *q2 == ':') { q2++; n = sh_i32(&q2, &unit) ? 5 : 0; }
            if (n == 5 && *q2 == ':') { q2++; n = sh_u32(&q2, &count) ? 6 : 0; }
            if (n >= 4 && !*q2) {
                unsigned span = count ? count : 1;
                if (span > NUNITS || a1 >= (unsigned)nargs || span > (unsigned)nargs - a1 ||
                    sa < -1 || (sa >= 0 && sa > nargs - (int)span) || unit < -1 || unit >= NUNITS ||
                    (unit >= 0 && unit + (int)span > NUNITS)) { bad = 1; continue; }
                if (strlen(nm) >= 48 || count > 65535 || a1 > 65535) { bad = 1; continue; }
                shsamp *x = &s->t[s->nt++]; strlcpy(x->name, nm, sizeof x->name);
                x->slot = a1; x->sampler = sa; x->type = tcode(ty); x->unit = unit; x->count = count;
            } else bad = 1;
        } else if (t[0] == 'b' && (q = t + 2, t[1] == ':' && sh_u32(&q, &a1) && *q++ == ':' && sh_u32(&q, &a2) && !*q)) {   /* r199 (03-1) */
            /* r202 (03-2): ub_size hasta INT_MAX hacia overflow con
             * signo en zalloc(ub_size + 16) al enlazar (y die() por
             * OOM con cientos de MB); cota del MAX_UNIFORM_BLOCK_SIZE
             * anunciado (65536). */
            if (a1 >= (unsigned)nargs || a2 > 65536 || s->ub_slot >= 0) { bad = 1; continue; } s->ub_slot = a1; s->ub_size = a2;
        } else if (t[0] == 'n' && (unsigned)s->nb < (unsigned)nb) {
            int binding = -1;
            const char *q2 = t + 2;   /* r199 (03-1): sin sscanf %d/%u */
            int n = t[1] == ':' && sh_field(&q2, nm, 64, '=') && *q2++ == '=' && sh_u32(&q2, &a1) && *q2++ == ':' && sh_u32(&q2, &a2) ? 3 : 0;
            if (n == 3 && *q2 == ':') { q2++; n = sh_i32(&q2, &binding) ? 4 : 0; }
            /* r202 (03-3): el tamano del bloque no tenia cota; la
             * introspeccion devolvia >65536 (y negativo pasado
             * INT_MAX) contra el MAX_UNIFORM_BLOCK_SIZE anunciado. */
            if (!(n >= 3 && !*q2 && (n == 3 || (binding >= 0 && binding < NUBO))) || a1 >= (unsigned)nargs || strlen(nm) >= 48 || a1 > 65535 || a2 > 65536) {
                bad = 1; continue;
            }
            shblk *x = &s->b[s->nb++]; strlcpy(x->name, nm, sizeof x->name); x->slot = a1; x->size = a2; x->binding = binding;
        } else if (t[0] == 'm' && (unsigned)s->nm < (unsigned)nmem) {
            unsigned a4, a5, a6;
            const char *q2 = t + 2;   /* r199 (03-1): sin sscanf %u */
            if (!(t[1] == ':' && sh_field(&q2, nm, 96, '=') && *q2++ == '=' && sh_u32(&q2, &a1) && *q2++ == ':' && sh_u32(&q2, &a2) && *q2++ == ':' && sh_field(&q2, ty, 32, ':') && *q2++ == ':' && sh_u32(&q2, &a3) && *q2++ == ':' && sh_u32(&q2, &a4) && *q2++ == ':' && sh_u32(&q2, &a5) && *q2++ == ':' && sh_u32(&q2, &a6) && !*q2)) { bad = 1; continue; }
            /* r202 (03-4): el offset del miembro no tenia cota; un
             * layout imposible (>65536) pasaba a la introspeccion. */
            if (a1 >= (unsigned)nargs || a6 > 1 || a1 > 65535 || a2 > 65536 || a3 > 65535 || a4 > 65535 || a5 > 65535) { bad = 1; continue; }
            shbm *x = &s->m[s->nm++]; strlcpy(x->name, nm, sizeof x->name);
            x->slot = a1; x->off = a2; x->type = tcode(ty); x->count = a3; x->stride = a4; x->mstride = a5; x->row_major = a6;
        } else if (strncmp(t, "r:", 2) || ++seen_r > 1) bad = 1;   // r103: token desconocido / malformado; r249 (03-3): un segundo r:... (incluso r:basura) se ignoraba
    }
    /* r249 (03-3): dentro de la fila no se miraban duplicados ni
     * colisiones de argument ID: dos atributos/uniformes/samplers/
     * bloques con el mismo nombre (o slot), un sampler y un bloque
     * en el mismo argument ID, o un miembro de un bloque que no
     * existe (o fuera de su tamano) se enlazaban pisandose o se
     * descartaban en silencio al enlazar. Fila mala, como un token
     * malformado. */
    /* r250 (03-4): el barrido por parejas de abajo era cuadratico
     * sin cota util: una fila artesanal de 64 KiB con miles de
     * a/t/n pagaba millones de comparaciones al cargar. Por
     * palomar, mas atributos que slots (16), o mas samplers/
     * bloques que argument IDs (nargs, spans/slots distintos
     * dentro de nargs), ya es fila mala sin barrer; ninguna fila
     * legitima se rechaza. u/m quedan acotados solo por la fila. */
    if (!bad && (s->na > 16 || s->nt > nargs || s->nb > nargs)) bad = 1;
    if (!bad) {
        for (int i = 0; i < s->na && !bad; i++) for (int j = i + 1; j < s->na; j++)
            if (!strcmp(s->a[i].name, s->a[j].name) || s->a[i].slot == s->a[j].slot) bad = 1;
        for (int i = 0; i < s->nu && !bad; i++) for (int j = i + 1; j < s->nu; j++)
            if (!strcmp(s->u[i].name, s->u[j].name)) bad = 1;
        for (int i = 0; i < s->nt && !bad; i++) for (int j = i + 1; j < s->nt; j++)
            if (!strcmp(s->t[i].name, s->t[j].name)) bad = 1;
        for (int i = 0; i < s->nb && !bad; i++) for (int j = i + 1; j < s->nb; j++)
            if (!strcmp(s->b[i].name, s->b[j].name) || s->b[i].slot == s->b[j].slot) bad = 1;
        for (int i = 0; i < s->nm && !bad; i++) {
            const shblk *blk = NULL;
            for (int j = 0; j < s->nb; j++) if (s->b[j].slot == s->m[i].slot) blk = &s->b[j];
            if (!blk || s->m[i].off >= blk->size) bad = 1;
            /* r260 (03-1): gemelo del u de r257 (03-4) sin cerrar:
             * del miembro m solo se miraba que off cayera dentro
             * del bloque; count/stride/mstride podian sacar su
             * span entero del bloque y la introspeccion anunciaba
             * un layout imposible. Span minimo (elementos sin
             * solapar, vale std140 y std430): matriz por sus
             * vectores con mstride, array con stride; si ese
             * minimo ya no cabe, fila mala.*/
            if (blk && !bad) {
                const shbm *mm = &s->m[i]; int cols = tcols(mm->type);
                uint64_t elem = (uint64_t)tcomps(mm->type) * 4;
                if (cols && mm->mstride) {
                    int vecs = mm->row_major ? tcomps(mm->type) / cols : cols;
                    uint64_t mspan = (uint64_t)(vecs - 1) * mm->mstride + (uint64_t)(tcomps(mm->type) / (mm->row_major ? tcomps(mm->type) / cols : cols)) * 4;
                    if (mspan > elem) elem = mspan;
                }
                uint64_t stride = mm->stride ? mm->stride : elem;
                uint64_t span = mm->count > 1 ? (uint64_t)(mm->count - 1) * stride + elem : elem;
                if ((uint64_t)mm->off + span > blk->size) bad = 1;
            }
            for (int j = i + 1; j < s->nm; j++)
                if (s->m[i].slot == s->m[j].slot && !strcmp(s->m[i].name, s->m[j].name)) bad = 1;
        }
        /* argument IDs ocupados: t (textura y sampler), n y b */
        for (int i = 0; i < s->nt && !bad; i++) {
            unsigned span = s->t[i].count ? s->t[i].count : 1;
            for (int j = 0; j < s->nb; j++)
                if (s->b[j].slot >= s->t[i].slot && s->b[j].slot < s->t[i].slot + span) bad = 1;
            if (s->ub_slot >= 0 && s->ub_slot >= s->t[i].slot && s->ub_slot < (int)(s->t[i].slot + span)) bad = 1;
            if (s->t[i].sampler >= 0) {
                for (int j = 0; j < s->nb; j++)
                    if (s->b[j].slot >= s->t[i].sampler && s->b[j].slot < s->t[i].sampler + (int)span) bad = 1;
                if (s->ub_slot >= s->t[i].sampler && s->ub_slot < s->t[i].sampler + (int)span) bad = 1;
                if (s->t[i].slot < s->t[i].sampler + (int)span && s->t[i].sampler < (int)(s->t[i].slot + span)) bad = 1;
            }
            for (int j = i + 1; j < s->nt; j++) {
                unsigned span_j = s->t[j].count ? s->t[j].count : 1;
                if (s->t[i].slot < s->t[j].slot + span_j && s->t[j].slot < s->t[i].slot + span) bad = 1;
                if (s->t[i].sampler >= 0 && s->t[i].sampler < (int)(s->t[j].slot + span_j) && s->t[j].slot < s->t[i].sampler + (int)span) bad = 1;
                if (s->t[j].sampler >= 0 && s->t[j].sampler < (int)(s->t[i].slot + span) && s->t[i].slot < s->t[j].sampler + (int)span_j) bad = 1;
                if (s->t[i].sampler >= 0 && s->t[j].sampler >= 0 &&
                    s->t[i].sampler < s->t[j].sampler + (int)span_j && s->t[j].sampler < s->t[i].sampler + (int)span) bad = 1;
            }
        }
        if (!bad && s->ub_slot >= 0) for (int j = 0; j < s->nb; j++)
            if (s->b[j].slot == s->ub_slot) bad = 1;
    }
    /* r257 (03-2): el tipo conocido no se casaba con la clase del
     * token: a/u/m con tipo sampler y t con tipo no sampler se
     * enlazaban por la ruta equivocada (is_samp decide unidades y
     * limites; un t float no enlazaba como sampler y un u sampler
     * entraba por el offset del bloque por defecto). Solo se
     * rechaza la incompatibilidad con tipos conocidos; T_OTHER
     * sigue pasando, como hasta ahora, por si el generador emite
     * tipos reales no listados. */
    if (!bad) {
        for (int i = 0; i < s->na && !bad; i++) if (is_samp(s->a[i].type)) bad = 1;
        for (int i = 0; i < s->nu && !bad; i++) if (is_samp(s->u[i].type)) bad = 1;
        for (int i = 0; i < s->nm && !bad; i++) if (is_samp(s->m[i].type)) bad = 1;
        for (int i = 0; i < s->nt && !bad; i++) if (s->t[i].type != T_OTHER && !is_samp(s->t[i].type)) bad = 1;
    }
    /* r257 (03-4): un u es miembro del bloque por defecto, pero
     * sin token b no hay bloque que enlazar y con off/span fuera
     * de ub_size la escritura se perdia en silencio (uni_write
     * corta en ub_size + 16 y al dibujar solo se copia ub_size):
     * la introspeccion anunciaba uniformes que nunca llegaban.
     * Fila mala si hay u sin b o si el span std140 del uniforme
     * (elemento de 16, matriz cols*16, stride de array) no cabe
     * entero en ub_size. */
    if (!bad && s->nu && s->ub_slot < 0) bad = 1;
    for (int i = 0; i < s->nu && !bad; i++) {
        const shuni *u = &s->u[i];
        uint64_t elem = tcols(u->type) ? (uint64_t)tcols(u->type) * 16 : 16;
        uint64_t stride = u->stride ? u->stride : elem;
        uint64_t span = u->count > 1 ? (uint64_t)(u->count - 1) * stride + elem : elem;
        if ((uint64_t)u->off + span > (uint64_t)s->ub_size) bad = 1;
    }
    if (!bad) {   /* r267 (03-2) */
        for (int i = 0; i < s->na && !bad; i++) bad = sh_name_ctl(s->a[i].name);
        for (int i = 0; i < s->nu && !bad; i++) bad = sh_name_ctl(s->u[i].name);
        for (int i = 0; i < s->nt && !bad; i++) bad = sh_name_ctl(s->t[i].name);
        for (int i = 0; i < s->nb && !bad; i++) bad = sh_name_ctl(s->b[i].name);
        for (int i = 0; i < s->nm && !bad; i++) bad = sh_name_ctl(s->m[i].name);
    }
    if (bad) { GLOG("[RED] shader %s: invalid argument IDs in the GL shader table", s->key); sh_free(s); }
    return !bad;
}
static id<MTLLibrary> sh_library(const char *path) {
    NSError *err = nil;
    id<MTLLibrary> lib = [g_dev newLibraryWithURL:[NSURL fileURLWithPath:@(path)] error:&err];
    if (!lib) GLOG("[RED] shader library failed to load %s: %s", path, err.localizedDescription.UTF8String ?: "no error given");   /* r201 (03-2) */
    return lib;
}
static id<MTLFunction> sh_function(id<MTLLibrary> lib, const shinfo *s, id<MTLFunction> __strong *no_depth) {
    NSString *name = [NSString stringWithFormat:@"gl_%s_%c", s->key, s->frag ? 'f' : 'v'];
    if (!s->depth_output) return [lib newFunctionWithName:name];
    MTLFunctionConstantValues *constants = [MTLFunctionConstantValues new];
    bool write_depth = false;
    NSError *err = nil;
    [constants setConstantValue:&write_depth type:MTLDataTypeBool atIndex:0];
    *no_depth = [lib newFunctionWithName:name constantValues:constants error:&err];
    if (*no_depth) {
        write_depth = true;
        [constants setConstantValue:&write_depth type:MTLDataTypeBool atIndex:0];
        id<MTLFunction> fn = [lib newFunctionWithName:name constantValues:constants error:&err];
        if (fn) return fn;
    }
    GLOG("[RED] cannot specialize depth output of %s: %s", s->key, err.localizedDescription.UTF8String ?: "Metal function unavailable");
    *no_depth = nil;   /* r217 (02-4): la variante sin depth quedaba retenida en un shader sin fn, inutilizable hasta recompilar/borrar */
    return nil;
}
static void sh_load(void) {
    const char *d = getenv("DM_MSL_DIR"); char p[1024];
    /* r140 (03-9): el gemelo VK se cerro en r125/r126/r139 y este
     * no: "" buscaba en "/gl/...", solo-espacios o con espacio
     * final en otra carpeta, uno largo se truncaba en p y abria
     * otra ruta, y el fallo ecoaba la ruta cruda. Recorte, cota
     * y sin eco, como en hle_vk.m. */
    if (d && strnlen(d, sizeof p + 257) > sizeof p + 256) { GLOG("[RED] DM_MSL_DIR too long: the GL shader library cannot be found"); return; }   /* r198 (03-3): recorte/strlen escaneaban un env enorme entero para rechazarlo por largo */
    if (d) { while (*d == ' ' || *d == '\t' || *d == '\r' || *d == '\n') d++;   /* r152 (03-9) */ }
    size_t dl = d ? strlen(d) : 0;
    while (dl && (d[dl - 1] == ' ' || d[dl - 1] == '\t' || d[dl - 1] == '\r' || d[dl - 1] == '\n')) dl--;
    if (!dl) { GLOG("[RED] DM_MSL_DIR not set: the GL shader library cannot be found"); return; }
    if (dl + sizeof "/gl/gl_shaders.metallib" > sizeof p) { GLOG("[RED] DM_MSL_DIR too long: the GL shader library cannot be found"); return; }
    snprintf(p, sizeof p, "%.*s/gl/gl_shaders.tsv", (int)dl, d);
    /* r199 (03-2): fopen sobre un FIFO plantado colgaba la carga, una
     * fila de mas de 64 KiB se leia en trozos como filas sueltas, un
     * NUL embebido truncaba la fila que luego se fiaba, no habia cota
     * total (una tabla artesanal de GiB colgaba/OOM al cargar, el
     * gemelo VK acota a 128 MiB desde r30) y un error de lectura a
     * mitad se tomaba por EOF con la tabla parcial en silencio.
     * Solo regular sin bloquear, filas acotadas enteras, mismo tope
     * total y el error dicho en rojo; las filas leidas sirven. */
    int tfd = open(p, O_RDONLY | O_NONBLOCK | O_CLOEXEC);
    struct stat tst; FILE *f = tfd >= 0 && !fstat(tfd, &tst) && S_ISREG(tst.st_mode) ? fdopen(tfd, "r") : NULL;
    if (!f) {
        if (tfd >= 0) close(tfd);
        if (!g_capture_compiler || errno != ENOENT) GLOG("[RED] cannot open the GL shader table (run dm/gfx/tools/gl_shaders.py first)");
        return;
    }
    static char line[65536]; int cap = g_nsh;
    if (!sh_read_abi(f)) {
        GLOG("[RED] GL shader table has an incompatible ABI; rebuild with dm/gfx/tools/gl_shaders.py"); fclose(f); return;
    }
    size_t total = 0;
    for (;;) {
        size_t got = 0; int row_bad = 0;
        int rc = pn_bounded_row(f, line, sizeof line, &got, &row_bad);
        if (rc <= 0) { if (rc < 0) GLOG("[RED] GL shader table read error; the rows read so far stand"); break; }
        if (got > (128u << 20) || total > (128u << 20) - got) { GLOG("[RED] GL shader table over %d bytes, the rest was not read", 128 << 20); break; }
        total += got;
        if (row_bad) { GLOG("[RED] GL shader table row over %zu bytes or with an embedded NUL; shader refused", sizeof line); continue; }
        if (!sh_chomp(line) || line[0] == '#') continue;
        shinfo s; if (!sh_read_row(line, &s)) continue;
        if (g_nsh == cap) {   /* r158 (02-2): die() y cap int sin cota (el doble desbordaba) con una tabla enorme; se para de leer y las filas leidas sirven, como el gemelo VK r158 (02-1) */
            int ncap = cap ? cap * 2 : 1024;
            shinfo *grown = cap > (1 << 23) ? NULL : realloc(g_sh, (size_t)ncap * sizeof *g_sh);
            if (!grown) { GLOG("[RED] GL shader table too large or out of memory; the rest was not read"); break; }
            cap = ncap; g_sh = grown;
        }
        g_sh[g_nsh++] = s;
    }
    fclose(f);
    qsort(g_sh, g_nsh, sizeof *g_sh, sh_cmp);
    /* r105: filas duplicadas (key, frag) quedaban en la tabla y bsearch
     * servia una arbitraria (qsort inestable); si diferian en recursos, el
     * mismo shader enlazaba distinto entre ejecuciones. Grupo identico:
     * una fila. Grupo que difiere: ninguna, con RED (como el gemelo VK). */
    { int kept = 0;
      for (int i = 0; i < g_nsh;) {
          int j = i + 1;
          while (j < g_nsh && !memcmp(g_sh[j].key, g_sh[i].key, 16) && g_sh[j].frag == g_sh[i].frag) j++;
          if (j == i + 1) { g_sh[kept++] = g_sh[i]; i = j; continue; }
          int same = 1;
          for (int k = i + 1; k < j && same; k++) {
              const shinfo *a = &g_sh[i], *b = &g_sh[k];
              same = a->depth_output == b->depth_output && a->clip == b->clip && a->ub_slot == b->ub_slot &&
                     a->ub_size == b->ub_size && a->arg_slot == b->arg_slot && a->nargs == b->nargs &&
                     a->na == b->na && a->nu == b->nu && a->nt == b->nt && a->nb == b->nb && a->nm == b->nm &&
                     !memcmp(a->a, b->a, a->na * sizeof *a->a) && !memcmp(a->u, b->u, a->nu * sizeof *a->u) &&
                     !memcmp(a->t, b->t, a->nt * sizeof *a->t) && !memcmp(a->b, b->b, a->nb * sizeof *a->b) &&
                     !memcmp(a->m, b->m, a->nm * sizeof *a->m);
          }
          if (same) { for (int k = i + 1; k < j; k++) sh_free(&g_sh[k]); g_sh[kept++] = g_sh[i]; }
          else { GLOG("[RED] shader %s %s: %d table rows for one shader that differ; shader refused", g_sh[i].key, g_sh[i].frag ? "frag" : "vert", j - i);
                 for (int k = i; k < j; k++) sh_free(&g_sh[k]); }
          i = j;
      }
      g_nsh = kept; }
    snprintf(p, sizeof p, "%.*s/gl/gl_shaders.metallib", (int)dl, d);   /* r140 (03-9) */
    g_lib = sh_library(p);
}
static const shinfo *sh_find(const char *key, int frag) { shinfo k; memcpy(k.key, key, 16); k.frag = frag; return g_nsh ? bsearch(&k, g_sh, g_nsh, sizeof *g_sh, sh_cmp) : NULL; }


static void dev_init_once(void) {
    @autoreleasepool {
        atomic_store(&g_log, gl_env_bool("DM_GL_LOG"));   /* r138 (03-7) */
        g_capture_dir = gl_env_copy("DM_GL_CAPTURE");   /* r140 (03-10): copia recortada; vacio escribia en "/<key>.vert" (r138) */
#if TARGET_OS_OSX
        if (g_capture_dir) g_capture_compiler = gl_env_copy("DM_GL_CAPTURE_COMPILER");   /* r140 (03-10) */
#endif
        if (g_capture_dir) GLOG("shader capture on (DM_GL_CAPTURE)");   /* r138 (03-8): sin ecoar la ruta */
        g_dev = (__bridge id<MTLDevice>)mtl_device_classic();
        g_q = [g_dev newCommandQueueWithMaxCommandBufferCount:64]; g_q.label = @"gl";
        g_ev = [g_dev newSharedEvent];
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:1 height:1 mipmapped:NO];
        const uint32_t black = 0xff000000u, blk6[6] = {black, black, black, black, black, black};
        g_tex0 = [g_dev newTextureWithDescriptor:td];
        [g_tex0 replaceRegion:MTLRegionMake2D(0, 0, 1, 1) mipmapLevel:0 withBytes:&black bytesPerRow:4];
        td = [MTLTextureDescriptor textureCubeDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm size:1 mipmapped:NO];
        g_cube0 = [g_dev newTextureWithDescriptor:td];
        for (int f = 0; f < 6; f++) [g_cube0 replaceRegion:MTLRegionMake2D(0, 0, 1, 1) mipmapLevel:0 slice:f withBytes:&blk6[f] bytesPerRow:4 bytesPerImage:4];
        td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:1 height:1 mipmapped:NO];
        td.textureType = MTLTextureType3D; g_tex3d0 = [g_dev newTextureWithDescriptor:td];
        [g_tex3d0 replaceRegion:MTLRegionMake3D(0, 0, 0, 1, 1, 1) mipmapLevel:0 slice:0 withBytes:&black bytesPerRow:4 bytesPerImage:4];
        td.textureType = MTLTextureType2DArray; g_arr0 = [g_dev newTextureWithDescriptor:td];
        [g_arr0 replaceRegion:MTLRegionMake2D(0, 0, 1, 1) mipmapLevel:0 slice:0 withBytes:&black bytesPerRow:4 bytesPerImage:0];
        td.textureType = MTLTextureType2D; td.pixelFormat = MTLPixelFormatRGBA32Uint;
        g_uint0 = [g_dev newTextureWithDescriptor:td];
        const uint32_t black_uint[] = {0, 0, 0, 1};
        [g_uint0 replaceRegion:MTLRegionMake2D(0, 0, 1, 1) mipmapLevel:0 withBytes:black_uint bytesPerRow:sizeof black_uint];
        MTLSamplerDescriptor *sd = [MTLSamplerDescriptor new]; sd.supportArgumentBuffers = YES;
        g_samp0 = [g_dev newSamplerStateWithDescriptor:sd];
        NSError *err = nil;
        g_util = host_msl_lib(g_dev, nil, "gl_util", &err);   // dm/gfx/msl/gl_util.metal: a quad that clears what a scissored or masked glClear covers (a render pass can only clear its attachments whole)
        if (!g_util) GLOG("[RED] the layer's own shaders do not compile: %s", err.localizedDescription.UTF8String ?: "no error given");   /* r201 (03-2) */
        sh_load();
        GLOG("Metal device %s; %d shader table entries", g_dev.name.UTF8String, g_nsh);
    }
}
static void dev_init(void) { static pthread_once_t once = PTHREAD_ONCE_INIT; pthread_once(&once, dev_init_once); }

// ---------- Command buffers ----------
// Transient memory (converted indices, staging for blits, large uniform blocks): bump allocation in 4 MB shared buffers, each reused once the command buffer that last used it completed
typedef struct { __strong id<MTLBuffer> buf; size_t used; uint64_t serial; } arena_t;
static arena_t g_arena[64]; static int g_narena, g_cur_arena = -1;
static id<MTLBuffer> arena_alloc(size_t n, size_t *off) {
    if (n > SIZE_MAX - 255) die("[gl] transient allocation too large %zu", n);   /* r47 */
    n = (n + 255) & ~(size_t)255;
    /* r170 (02-3): a->used/a->buf leidos en la cota, al asignar y al
     * devolver, por alloc transitorio (por draw); idem el reuso y el
     * bloque nuevo con g_arena[k]. El die() por OOM no cambia. */
    if (g_cur_arena >= 0) { arena_t *a = &g_arena[g_cur_arena]; size_t used = a->used; id<MTLBuffer> buf = a->buf; if (used <= buf.length && n <= buf.length - used) { *off = used; a->used = used + n;   /* r253 (10-1): used+n envolvia con n cerca de SIZE_MAX y cabia en el bloque actual */ a->serial = g_serial; return buf; } }
    size_t sz = n > (4u << 20) ? n : (4u << 20);   /* r47: (uint32_t)n truncaba: n=4 GiB+16 pedía un bloque de 4 MiB y el llamante escribía n bytes en él */
    /* r262 (03-4): cuota agregada de la arena: un bloque enorme de un
     * transitorio raro quedaba retenido para siempre (el reemplazo
     * elige el completado mas pequeno, nunca el grande). Pasada la
     * cuota se suelta el completado mas grande que no sea el actual
     * ni quepa justo para este pedido; su ranura se reusa luego. */
    { uint64_t done_q = atomic_load(&g_done); size_t total = 0;
      for (int i = 0; i < g_narena; i++) total += g_arena[i].buf.length;
      while (total > (256u << 20)) {
          int big = -1;
          for (int i = 0; i < g_narena; i++)
              if (i != g_cur_arena && g_arena[i].serial <= done_q && g_arena[i].buf.length > (4u << 20)   /* r266 (03-2): sobre el minimo, no sobre el pedido, o la cuota no se aplicaba con bloques todos del tamano pedido */
                  && (big < 0 || g_arena[i].buf.length > g_arena[big].buf.length)) big = i;
          if (big < 0) break;
          total -= g_arena[big].buf.length; g_arena[big].buf = nil; g_arena[big].used = 0;
      } }
    /* r178 (02-2): atomic_load(&g_done) por candidato en los dos
     * barridos; una foto por barrido basta (un serial <= la foto
     * ya completo; perder un completado de hace microsegundos
     * solo manda al siguiente barrido, que relee). */
    uint64_t done = g_narena ? atomic_load(&g_done) : 0;
    /* r240 (10-1): best-fit, no el primer bloque que quepa: un
     * bloque enorme de un transitorio raro quedaba de arena
     * actual para pedidos de 4 MiB (serial renovado en cada
     * alloc, nunca completado) y el siguiente transitorio
     * enorme asignaba otro bloque enorme habiendo uno libre.
     * Se reusa el completado mas pequeno que quepa; al
     * reemplazar con la arena llena, cae el completado mas
     * pequeno, no el primero. r241 (10-1): la actual tambien
     * es candidata si ya completo (serial <= done: sin allocs
     * del frame en curso, que pondrian serial = g_serial >
     * done); excluirla crecia la arena o, llena, destruia un
     * bloque completado para asignar otro igual habiendo la
     * actual libre y llena. VK ya no la excluye. */
    int mejor = -1;
    for (int i = 0; i < g_narena; i++) {
        arena_t *a = &g_arena[i]; id<MTLBuffer> buf = a->buf;   /* r170 (02-3) */
        if (a->serial <= done && buf.length >= sz
            && (mejor < 0 || buf.length < g_arena[mejor].buf.length)) mejor = i;
    }
    if (mejor >= 0) { arena_t *a = &g_arena[mejor]; g_cur_arena = mejor; a->used = n; a->serial = g_serial; *off = 0; return a->buf; }
    int k = -1;
    if (g_narena < 64) k = g_narena++;
    else { uint64_t done2 = atomic_load(&g_done);   /* r178 (02-2) */
        for (int i = 0; i < 64; i++) if (g_arena[i].serial <= done2
            && (k < 0 || g_arena[i].buf.length < g_arena[k].buf.length)) k = i; }
    if (k < 0) { RED1("transient memory: all 64 blocks in flight"); k = (g_cur_arena + 1) % 64; }
    arena_t *a = &g_arena[k];   /* r170 (02-3) */
    /* r243 (02-2): el bloque nuevo pide 4 MiB aunque el pedido
     * sea de bytes; bajo presion de memoria ese minimo fallaba
     * y die() tumbaba el host habiendo sitio para el pedido.
     * Reintentar a la mitad hasta el pedido redondeado (n): el
     * bloque queda mas pequeno y el siguiente alloc crece otro. */
    id<MTLBuffer> buf = nil;
    for (;;) {
        buf = [g_dev newBufferWithLength:sz options:MTLResourceStorageModeShared];
        if (buf || sz <= n) break;
        sz = sz / 2 > n ? sz / 2 : n;
    }
    a->buf = buf;
    if (!buf) die("[gl] out of transient memory %zu", sz);   /* r47: nil.contents=NULL y el llamante hacía memcpy ahí */
    a->used = n; a->serial = g_serial;
    g_cur_arena = k; *off = 0; return buf;
}
// The last command buffer committed (frame or upload): the GPU runs them in order, so waiting for it waits for all (dm_gl_drain, when the app goes to the background)
static id<MTLCommandBuffer> g_last_cb; static pthread_mutex_t g_last_mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_mutex_t g_ev_mu = PTHREAD_MUTEX_INITIALIZER;   /* r231 (02-3): check-then-set de signaledValue en handlers de error */
static void cb_commit_one(id<MTLCommandBuffer> cb) {
    /* r242 (02-2): un cb nil (commandBuffer sin device/OOM en
     * una subida/mipmap) ponia g_last_cb=nil: dm_gl_drain ya no
     * esperaba el ultimo cb real al pasar a fondo. Sin cb no
     * hay nada que commitear ni que recordar. */
    if (!cb) return;
    /* r244 (02-1): el cb de frame trae su handler de error
     * (cb_commit), pero el propio de una subida/mipmap se
     * commiteaba sin ninguno: un fallo (GPU revocada incluida)
     * se tragaba entero, la textura quedaba sin subir dada por
     * hecha y front_gpu_lost no se enteraba por esta via. */
    if (cb != g_cb) {
        NSString *label = cb.label;
        [cb addCompletedHandler:^(id<MTLCommandBuffer> c) {
            if (c.status == MTLCommandBufferStatusError) {
                gl_gpu_lost_check(c.error);
                static _Atomic int n; if (atomic_load(&n) < 10 && atomic_fetch_add(&n, 1) < 10)
                    GLOG("[RED] %s command buffer failed: %s",
                         label.UTF8String ?: "gl upload",
                         c.error.localizedDescription.UTF8String ?: "no error given");
            }
        }];
    }
    if (cb == g_cb && g_cb_samplers.count) {
        NSSet *samplers = g_cb_samplers; g_cb_samplers = nil; g_cb_smp_n = 0;
        [cb addCompletedHandler:^(id<MTLCommandBuffer> done) { (void)done; (void)samplers.count; }];
    } else if (cb == g_cb) {
        g_cb_smp_n = 0;
    }
    pthread_mutex_lock(&g_last_mu); [cb commit]; g_last_cb = cb; pthread_mutex_unlock(&g_last_mu); g_n_cb++;
}
void dm_gl_drain(void) {   // dm_gfx_suspend (hle_nvn.c)
    pthread_mutex_lock(&g_last_mu); id<MTLCommandBuffer> cb = g_last_cb; pthread_mutex_unlock(&g_last_mu);
    [cb waitUntilCompleted];
}
static id<MTLCommandBuffer> cb_get(void) {
    if (!g_cb) { g_cb = [g_q commandBuffer]; g_cb.label = @"gl frame"; }
    return g_cb;
}
static void pass_end(void);
// Commit the frame's command buffer: the event and g_done reach its serial when it completes
static uint64_t cb_commit(void) {
    pass_end();
    id<MTLCommandBuffer> cb = cb_get();
    uint64_t s = g_serial++;
    /* r242 (02-2): con cb nil el serial se consumia sin handler
     * que lo publicara: g_done/evento nunca llegaban a s y las
     * esperas de fence/query/arena de ese serial colgaban o
     * quedaban viejas para siempre. Publicarlo como un cb
     * fallido, como hace el handler de error de abajo. */
    if (!cb) {
        RED1("no Metal command buffer for frame serial %llu: frame dropped, serial signalled as failed", (unsigned long long)s);
        pthread_mutex_lock(&g_ev_mu);
        if (g_ev && g_ev.signaledValue < s) g_ev.signaledValue = s;
        pthread_mutex_unlock(&g_ev_mu);
        uint64_t d = atomic_load(&g_done); while (d < s && !atomic_compare_exchange_weak(&g_done, &d, s)) {}
        g_cb = nil;
        return s;
    }
    [cb encodeSignalEvent:g_ev value:s];
    [cb addCompletedHandler:^(id<MTLCommandBuffer> c) {
        if (c.status == MTLCommandBufferStatusError) {
            gl_gpu_lost_check(c.error);
            /* r131 (02-9): handler en hilo arbitrario; contador atomico */ static _Atomic int n; if (atomic_load(&n) < 10 && atomic_fetch_add(&n, 1) < 10)   /* r161 (02-7): fetch_add por fallo para siempre */ GLOG("[RED] command buffer %llu failed: %s", (unsigned long long)s, c.error.localizedDescription.UTF8String ?: "no error given");   /* r201 (03-2) */
            /* r231 (02-3): handlers en hilos arbitrarios; el de
             * serial 9 leia < 9, el de 10 ponia 10 y el primero
             * escribia 9 despues: el evento compartido retrocedia
             * y esperas/present ya satisfechos volvian a esperar.
             * VK ya lo hace bajo g_done_mu (done_advance). */
            pthread_mutex_lock(&g_ev_mu);
            if (g_ev.signaledValue < s) g_ev.signaledValue = s;
            pthread_mutex_unlock(&g_ev_mu);
        }
        uint64_t d = atomic_load(&g_done); while (d < s && !atomic_compare_exchange_weak(&g_done, &d, s)) {}
    }];
    cb_commit_one(cb);
    g_cb = nil;
    return s;
}

// ---------- Objects ----------
// GL names index plain tables; a name is handed out by glGen* / glCreate* and its slot freed by glDelete*
/* r43 (pendiente r42): la cota glGen* era por llamada; llamadas repetidas acumulaban objetos hasta
 * jetsam (tex_t ~3 KiB: 65536 por llamada ya son ~200 MiB) y name_new barría la tabla entera por
 * nombre. Ahora cada tabla lleva free-list (los glDelete* empujan el hueco; validación perezosa al
 * sacar, así un hueco ocupado luego por name_at o un empuje duplicado se descarta) y cuenta de
 * vivos con tope total NAME_LIVE_MAX por tabla —el mismo 65536 de r42, pero acumulado entre
 * llamadas—: al llegar, name_new devuelve 0 / name_at NULL con GL_OUT_OF_MEMORY y no aloca nada.
 * Los huecos que name_at deja al saltar a un nombre disperso (<=2^20 en los bind) se recogen en un
 * barrido único cuando la free-list se vacía y quedan huecos (n-1 > vivos): amortizado O(1). */
#define NAMES(T, tab, n, cap) static T **tab; static uint32_t n, cap, tab##_live, tab##_nfree, tab##_capfree; static uint32_t *tab##_free;
#define NAME_LIVE_MAX 65536u
static void gl_error_at(GLenum e, const char *fn);
typedef struct { void ***tab; uint32_t *n, *cap, *live, **free_list, *nfree, *capfree; } name_tab;
#define NAME_TAB(tab, n, cap) (&(name_tab){(void ***)&tab, &n, &cap, &tab##_live, &tab##_free, &tab##_nfree, &tab##_capfree})
/* r158 (02-3): die() por OOM en las tablas de nombres guest (un bind disperso a 2^20 y el barrido de huecos ya piden MBs); sin sitio el hueco se pierde o el nombre no nace con GL_OUT_OF_MEMORY, como el tope de vivos. */
static int name_push_raw(name_tab *t, uint32_t k) {
    uint32_t nfree = *t->nfree, capfree = *t->capfree; uint32_t *free_list = *t->free_list;   /* r185 (02-6): *t->nfree/capfree/free_list releidos en guarda, realloc y alta por nombre liberado */
    if (nfree >= capfree) {
        if (capfree > UINT32_MAX / 2) return 0;
        uint32_t ncap = capfree ? capfree * 2 : 256;
        uint32_t *nf = realloc(free_list, (size_t)ncap * sizeof *nf);
        if (!nf) return 0;
        *t->free_list = free_list = nf; *t->capfree = ncap;
    }
    free_list[nfree] = k; *t->nfree = nfree + 1;
    return 1;
}
static void name_release(name_tab *t, uint32_t k) {   // a deleted name: its slot is a hole again
    if (!k) return;
    if (*t->live) (*t->live)--;
    name_push_raw(t, k);
}
static int name_live_full(name_tab *t) {
    if (*t->live < NAME_LIVE_MAX) return 0;
    RED1("GL name table at %u live objects: no more names", NAME_LIVE_MAX);
    gl_error_at(GL_OUT_OF_MEMORY, "glGen*");
    return 1;
}
static uint32_t name_new(name_tab *t, size_t sz) {
    if (name_live_full(t)) return 0;
    for (;;) {
        while (*t->nfree) {
            uint32_t k = (*t->free_list)[--(*t->nfree)];
            if (k && k < *t->n && !(*t->tab)[k]) { void *obj = calloc(1, sz); if (!obj) { gl_error_at(GL_OUT_OF_MEMORY, "glGen*"); return 0; } (*t->tab)[k] = obj; (*t->live)++; return k; }   /* r158 (02-3) */
        }
        uint32_t sweep_n = *t->n; void **sweep_tab = *t->tab;   /* r187 (02-5): *t->n/*t->tab releidos por hueco en el barrido (name_push_raw no los toca; residual de r185 (02-6/02-7)) */
        if (sweep_n > 1 && sweep_n - 1 > *t->live) {   // holes name_at left behind a sparse name: collect once
            int pushed = 0;
            for (uint32_t i = 1; i < sweep_n; i++) if (!sweep_tab[i]) pushed |= name_push_raw(t, i);
            if (pushed) continue;   /* r158 (02-3): sin memoria ni para un hueco, barrer otra vez seria un bucle; se añade al final */
            break;
        }
        break;
    }
    uint32_t n = *t->n, cap = *t->cap; void **tab = *t->tab;   /* r185 (02-7): *t->n/cap/tab releidos en guarda, realloc, memset y alta al crecer la tabla */
    if (n == 0) { n = 1; *t->n = 1; }
    if (n >= cap) {
        if (cap > UINT32_MAX / 2) { gl_error_at(GL_OUT_OF_MEMORY, "glGen*"); return 0; }   /* r158 (02-3) */
        uint32_t ncap = cap ? cap * 2 : 256;
        void **nt = realloc(tab, (size_t)ncap * sizeof *tab);
        if (!nt) { gl_error_at(GL_OUT_OF_MEMORY, "glGen*"); return 0; }
        *t->tab = tab = nt; memset(tab + n, 0, (ncap - n) * sizeof *tab); *t->cap = ncap;
    }
    void *obj = calloc(1, sz);
    if (!obj) { gl_error_at(GL_OUT_OF_MEMORY, "glGen*"); return 0; }   /* r158 (02-3): zalloc moria */
    tab[n] = obj; (*t->live)++; *t->n = n + 1; return n;
}
static void *name_at(name_tab *t, uint32_t k, size_t sz) {   // the object of name k, made if it is not there
    uint32_t n0 = *t->n, cap0 = *t->cap; void **tab0 = *t->tab;   /* r180 (02-2): *t->n/cap/tab releidos en cada guarda y al devolver */
    if (k < n0 && tab0[k]) return tab0[k];   /* r180 (02-2) */
    if (name_live_full(t)) return NULL;
    if (k > (1u << 20)) { RED1("GL name %u past the sparse bound", k); gl_error_at(GL_OUT_OF_MEMORY, "glBind*"); return NULL; }   /* r158 (02-3): los llamantes ya acotan a 2^20; sin cota el doble de c envolvia a 0 y no salia del bucle */
    if (k >= cap0) { uint32_t c = cap0 ? cap0 : 256; while (c <= k) c *= 2; void **nt = realloc(tab0, (size_t)c * sizeof *tab0); if (!nt) { gl_error_at(GL_OUT_OF_MEMORY, "glBind*"); return NULL; } *t->tab = tab0 = nt; memset(tab0 + cap0, 0, (c - cap0) * sizeof *tab0); *t->cap = c; }   /* r180 (02-2) */
    if (n0 <= k) *t->n = k + 1;   /* r180 (02-2) */
    void *obj0 = tab0[k];   /* r180 (02-2) */
    if (!obj0) { obj0 = calloc(1, sz); if (!obj0) { gl_error_at(GL_OUT_OF_MEMORY, "glBind*"); return NULL; } tab0[k] = obj0; (*t->live)++; }   /* r180 (02-2) */
    return obj0;   /* r180 (02-2) */
}

// use: serial of the last command buffer that read it; immutable: made by glBufferStorage (LÖVE's persistently mapped streams), never orphaned, the game keeps a pointer into it.
// created: made by glCreateBuffers or bound at least once (DSA rejects names that glGenBuffers only reserved);
// refs: 1 for the name-table slot (g_bufs) plus one per live context binding, VAO binding or buffer-texture attachment (OpenGL §5.1.3).
typedef struct { __strong id<MTLBuffer> mb; size_t size; uint64_t use, write_use; int immutable; GLenum usage; uint8_t dynamic_storage, created, mapped; void *map_ptr; unsigned refs;
    int64_t map_off, map_len; uint32_t map_access, storage_flags; } buf_t;   /* r70 */
typedef struct { GLuint name; buf_t *obj; } buf_bind_t;
NAMES(buf_t, g_bufs, g_nbufs, g_capbufs)
static buf_t *buf_of(GLuint n) { return n && n < g_nbufs ? g_bufs[n] : NULL; }
static buf_t *buf_at(GLuint n) { buf_t *b = name_at(NAME_TAB(g_bufs, g_nbufs, g_capbufs), n, sizeof(buf_t)); if (b && !b->refs) b->refs = 1; return b; }   /* r254 (03-2): como tex_at/rb_at */
static void buf_free(buf_t *b) { b->mb = nil; free(b); }
static void buf_release(buf_t *b) { if (b && --b->refs == 0) buf_free(b); }
static void buf_bind_set(buf_bind_t *slot, GLuint name, buf_t *obj) {
    if (obj) obj->refs++;
    buf_release(slot->obj);
    slot->name = name;
    slot->obj = obj;
}

// The sampling parameters GL keeps both in a texture and in a sampler object (GL 3.3): filters, wraps, the LOD range and bias, the depth comparison, anisotropy and border colour.
// A sampler object bound to a unit replaces all of them for the texture that unit samples; the texture's own levels (GL_TEXTURE_MAX_LEVEL, the levels it has) still bound the LOD.
// cmode: GL_TEXTURE_COMPARE_MODE on, cfunc: GL_TEXTURE_COMPARE_FUNC (kept apart, so a function set before the mode is not lost); lodbias: GL_TEXTURE_LOD_BIAS
typedef struct { GLint minf, magf, ws, wt, wr, cmode, cfunc; float aniso, lodbias, minlod, maxlod, border[4]; } samp_p;
static const samp_p SAMP_P0 = {.minf = GL_NEAREST_MIPMAP_LINEAR, .magf = GL_LINEAR, .ws = GL_REPEAT, .wt = GL_REPEAT, .wr = GL_REPEAT, .cfunc = 0x203 /* LEQUAL */,
                               .aniso = 1, .minlod = -1000, .maxlod = 1000};
// A texture: target, format, levels given so far (pend[face][level], until the Metal texture is made), its sampling parameters. d: depth (3D) or layers (2D array);
// slevels: the level count glTexStorage gave (LÖVE allocates every level up front); swz: GL_TEXTURE_SWIZZLE_R..A (LÖVE's LA8 is RG8 read as R, R, R, G in a core profile)
#define MAXLV 16
typedef struct { void *data; size_t pitch, size; uint32_t w, h, d; } level_t;
typedef struct {
    GLenum target; int made, fmt, levels, slevels, ilevels; uint32_t w, h, d; uint64_t use, gen;   /* r201 (02-2): ilevels, niveles de storage inmutable (slevels se pisa en tex_generate_mipmap) */
    level_t pend[6][MAXLV]; int defined;   // defined: bit per level whose face(s) were given
    __strong id<MTLTexture> tex, linear_rt; __strong id<MTLSamplerState> smp;   // smp: the Metal sampler of its own parameters, made again when smp_dirty
    samp_p sp; GLint maxlv, swz[4]; int smp_dirty, gen_mip;
    GLint ifmt;   // GL base image format, including RGB images expanded to RGBA in Metal
    buf_t *buffer; uint64_t buf_off, buf_size;   // GL_TEXTURE_BUFFER object (survives until detached) and its range (r64: glTexBufferRange; size 0 = to the end)
    unsigned refs;   // 1 for g_texs slot plus one per live context texture-unit binding or framebuffer attachment (OpenGL §5.1.3)
} tex_t;
typedef struct { GLuint name; tex_t *obj; } tex_bind_t;
NAMES(tex_t, g_texs, g_ntexs, g_captexs)
static tex_t *tex_of(GLuint n) { return n && n < g_ntexs ? g_texs[n] : NULL; }
static void tex_release(tex_t *t);
static void tex_bind_set(tex_bind_t *slot, GLuint name, tex_t *obj) {
    if (obj) obj->refs++;
    tex_release(slot->obj);
    slot->name = name;
    slot->obj = obj;
}
static GLuint tex_new(void) { GLuint n = name_new(NAME_TAB(g_texs, g_ntexs, g_captexs), sizeof(tex_t)); if (n) g_texs[n]->refs = 1; return n; }
static tex_t *tex_at(GLuint n) { tex_t *t = name_at(NAME_TAB(g_texs, g_ntexs, g_captexs), n, sizeof(tex_t)); if (t && !t->refs) t->refs = 1; return t; }
// A sampler object (glGenSamplers): its parameters only; glBindSampler puts it on a unit (Mega Man Legacy Collection sets its filters and wraps on one per unit, none on its textures)
// refs: 1 for g_sos slot plus one per live context sampler-unit binding (OpenGL §5.1.3)
typedef struct { samp_p sp; unsigned refs; } so_t;
typedef struct { GLuint name; so_t *obj; } so_bind_t;
NAMES(so_t, g_sos, g_nsos, g_capsos)
static so_t *so_of(GLuint n) { return n && n < g_nsos ? g_sos[n] : NULL; }
static void so_release(so_t *s) { if (s && --s->refs == 0) free(s); }
static void so_bind_set(so_bind_t *slot, GLuint name, so_t *obj) {
    if (obj) obj->refs++;
    so_release(slot->obj);
    slot->name = name;
    slot->obj = obj;
}
static GLuint so_new(void) { GLuint n = name_new(NAME_TAB(g_sos, g_nsos, g_capsos), sizeof(so_t)); if (n) { g_sos[n]->sp = SAMP_P0; g_sos[n]->refs = 1; } return n; }

// ifmt: the internal format glRenderbufferStorage was given, which GL_RENDERBUFFER_INTERNAL_FORMAT reports (0 before any storage: GL's initial value, GL_RGBA, or GL_RGBA4 in OpenGL ES)
// refs: 1 for g_rbs slot plus one per live context GL_RENDERBUFFER binding or framebuffer attachment (OpenGL §5.1.3)
typedef struct { int fmt; GLint ifmt; uint32_t w, h; __strong id<MTLTexture> tex, linear_rt; uint64_t gen; uint8_t bound; unsigned refs; } rb_t;
typedef struct { GLuint name; rb_t *obj; } rb_bind_t;
NAMES(rb_t, g_rbs, g_nrbs, g_caprbs)
static rb_t *rb_of(GLuint n) { return n && n < g_nrbs ? g_rbs[n] : NULL; }
static void rb_release(rb_t *r);
static void rb_bind_set(rb_bind_t *slot, GLuint name, rb_t *obj) {
    if (obj) obj->refs++;
    rb_release(slot->obj);
    slot->name = name;
    slot->obj = obj;
}
static GLuint rb_new(void) { GLuint n = name_new(NAME_TAB(g_rbs, g_nrbs, g_caprbs), sizeof(rb_t)); if (n) g_rbs[n]->refs = 1; return n; }
static rb_t *rb_at(GLuint n) { rb_t *r = name_at(NAME_TAB(g_rbs, g_nrbs, g_caprbs), n, sizeof(rb_t)); if (r && !r->refs) r->refs = 1; return r; }

typedef struct { int kind; GLuint name; int level, face; tex_t *tex; rb_t *rb; } att_t;   // kind 0 none, 1 texture, 2 renderbuffer; face: a cube face, an array layer or a 3D slice
// The draw table maps output locations to attachments (+1, with 0 for GL_NONE).
typedef struct { att_t col[NGL_COLORS], depth, stencil; uint64_t gen; uint8_t draw[NGL_COLORS], read, bound; GLint def[5]; } fb_t;   /* r199 (02-1): FRAMEBUFFER_DEFAULT_* por framebuffer */
NAMES(fb_t, g_fbs, g_nfbs, g_capfbs)
static fb_t *fb_of(GLuint n) { return n && n < g_nfbs ? g_fbs[n] : NULL; }

// A vertex array as GL 4.3 keeps it: 16 attributes and the 16 buffer bindings they read (glVertexAttribFormat, glVertexAttribBinding, glBindVertexBuffer).
// vattr_t: on (the array enabled), the format (size, type, norm), rel: the attribute's offset in its binding's element, bind: its binding + 1, 0 = its own
//   (attribute i reads binding i, GL's default).
// vbind_t: buf and off: the buffer and where its first element starts; client: no buffer, off points into the game's memory (glVertexAttribPointer with no
//   array buffer bound). stride: bytes between elements, 0 = every vertex reads the first (glBindVertexBuffer's 0 is literal); div: an element per div
//   instances, 0 = per vertex.
// glVertexAttribPointer is GL's shorthand for a format, binding i and that binding's buffer, offset and stride; glVertexAttribDivisor for binding i and its
// divisor. A draw reads an attribute through its binding (vb_of), so every attribute on a binding follows a change to it.
typedef struct { uint8_t on, size, norm, bind, integer; GLenum type; uint32_t rel; } vattr_t;   /* r66: integer = IFormat/IPointer */
typedef struct { buf_bind_t buf; GLsizei stride; GLuint div; uint8_t client; uint64_t off; } vbind_t;   /*r71: divisor >255 se truncaba*/
typedef struct { vattr_t a[16]; vbind_t b[16]; buf_bind_t ebo; uint8_t bound; } vao_t;
static vbind_t *vb_of(vao_t *v, int i) { int b = v->a[i].bind; return &v->b[b ? b - 1 : i]; }
static void vao_release_buffers(vao_t *v) {
    buf_bind_set(&v->ebo, 0, NULL);
    for (int i = 0; i < 16; i++) buf_bind_set(&v->b[i].buf, 0, NULL);
}
NAMES(vao_t, g_vaos, g_nvaos, g_capvaos)
static vao_t g_vao0;   // the default vertex array (GL core has none, the compatibility profile does)

// refs: the programs it is attached to; deleted: glDeleteShader flagged it while attached (it keeps its name and goes with its last attachment, as in GL)
typedef struct { GLenum type; char *src; size_t len; char key[17]; const shinfo *si; __strong id<MTLFunction> fn, no_depth; int compiled, refs, deleted; char info_log[192]; } shader_t;   /* r102: diagnóstico de compilación para el juego */
typedef struct {
    char name[48]; uint8_t type; uint16_t count; int32_t off[2]; uint16_t stride[2];
    int slot[2], sampler[2]; uint16_t samp_count[2]; GLint unit, *array_units, loc;
} puni_t;   // [0] vertex, [1] fragment
typedef struct {
    uint32_t vf[16]; uint16_t stride[16]; uint32_t div[16];   /* r102: divisor >255 se truncaba en la clave PSO (256->0) */
    uint32_t cpf[NGL_COLORS], dpf, spf;
    uint8_t mask[NGL_COLORS], blend[NGL_COLORS], bsrc[NGL_COLORS], bdst[NGL_COLORS], bsa[NGL_COLORS], bda[NGL_COLORS], eqc[NGL_COLORS], eqa[NGL_COLORS], samples, a2c, a2one;   /* r60: samples; r61: a2c; r63: blend por attachment + alpha-to-one */
} pkey_t;
typedef struct { pkey_t k; void *pso; } pent_t;   // pso: a retained id<MTLRenderPipelineState>, NULL = failed
// amap: the game's attribute index of each Metal vertex input (glBindAttribLocation before the link, else the input's own number, which glGetAttribLocation returns);
// LÖVE binds VertexPosition, VertexTexCoord, VertexColor and ConstantColor to 0–3 in every program
typedef struct { char *name; int index; } abind_t;
// A linked uniform block: argument slot per stage (−1 if absent), size and the GL binding point (declared in GLSL or set by glUniformBlockBinding).
typedef struct { char name[48]; int slot[2]; uint32_t size; int binding; } pblk_t;
// A member of a named block, as GL lists it after the default uniforms (glGetActiveUniform, glGetActiveUniformsiv): its block index in blk, offset and reflected layout
typedef struct { char name[96]; int blk; uint32_t off; uint16_t count, stride, mstride; uint8_t type, row_major; } pbm_t;
// vs, fs: the attached shaders, each counted in its refs; deleted: glDeleteProgram flagged it while current (it goes at the next glUseProgram of another);
// what the link took from them (si, fn, the uniform table) is the program's own, so attaching, detaching or deleting a shader later leaves the linked program as it is
typedef struct {
    GLuint vs, fs, other; int linked, deleted, validated; char validation_log[160]; const shinfo *si[2]; __strong id<MTLFunction> fn[2], no_depth;
    int nu; puni_t *u; uint8_t *ub[2]; uint64_t ub_gen[2]; uint32_t serial;
    __strong id<MTLArgumentEncoder> ae[2]; __strong id<MTLBuffer> ub_buf[2]; size_t ub_off[2]; uint64_t ub_serial[2], ub_written_gen[2];
    pent_t *pc; int npc, cappc, pc_last;   /* r152 (02-4): ultimo acierto de pso_get */
    abind_t *bind; int nbind, capbind; int8_t amap[16];
    abind_t *fbind; int nfbind, capfbind; uint8_t separable, bin_retr;   /* r66 */
    pblk_t *blk; int nblk;
    pbm_t *bm; int nbm;
} prog_t;
// Shaders and programs share one name space, as in GL
typedef struct { int is_prog; union { shader_t s; prog_t p; }; } sp_t;
NAMES(sp_t, g_sps, g_nsps, g_capsps)
static shader_t *shader_of(GLuint n) { return n && n < g_nsps && g_sps[n] && !g_sps[n]->is_prog ? &g_sps[n]->s : NULL; }
static prog_t *prog_of(GLuint n) { return n && n < g_nsps && g_sps[n] && g_sps[n]->is_prog ? &g_sps[n]->p : NULL; }
// GL's error flag: the first error since the last glGetError, which returns it and clears it; another error is not recorded while one is (GL lets an implementation keep
// one flag). Recorded only where GL requires an error and the host does what GL does: a call or a value the host does not implement says so in a red line instead and
// records nothing. A link the offline library cannot serve still reports success and its draws are skipped. The capture compiler reports the actual compile and link outcomes.
// The first 8 errors are logged with the call that recorded them (a game's misuse, not a host fault: no red line)
static GLenum g_gl_error;
static void gl_error_at(GLenum e, const char *fn) {
    if (!g_gl_error) g_gl_error = e;
    static int n; if (n < 8) { n++; GLOG("GL error %#x recorded by %s (glGetError returns it once)%s", e, fn, n == 8 ? "; no more of these lines" : ""); }
}
#define gl_error(e) gl_error_at(e, __func__)
/* r42: cuentas guest en glGen/glCreate dimensionaban memoria host sin cota: cada nombre aloca su objeto
 * (zalloc muere al fallar), la tabla se duplica y name_new barre la tabla por nombre (O(n^2): 2^20 nombres
 * cuelga el host), y out[] se escribía muy fuera del array dado. 65536 por llamada va muy por encima de
 * cualquier juego; fuera de eso GL_OUT_OF_MEMORY y no se escribe nada. glDelete* leía ids[] sin cota:
 * 2^20. Arrays de consulta/fuente: 65536. Negativo: GL_INVALID_VALUE, como manda la especificación
 * (varias vías Gen/Delete ni lo comprobaban). */
static int gen_count_ok(GLsizei n, const void *a, const char *fn) {   /*r71*/
    if (n < 0 || (n && !a)) { gl_error_at(GL_INVALID_VALUE, fn); return 0; }
    if (n > 65536) { RED1("%s with %d names", fn, n); gl_error_at(GL_OUT_OF_MEMORY, fn); return 0; }
    return 1;
}
static int del_count_ok(GLsizei n, const void *a, const char *fn) {   /*r71*/
    if (n < 0 || (n && !a) || n > (1 << 20)) { if (n > (1 << 20)) RED1("%s with %d names", fn, n); gl_error_at(GL_INVALID_VALUE, fn); return 0; }
    return 1;
}
static int arr_count_ok(GLsizei n, const char *fn) {
    if (n < 0 || n > 65536) { if (n > 65536) RED1("%s with %d entries", fn, n); gl_error_at(GL_INVALID_VALUE, fn); return 0; }
    return 1;
}
#define GEN_OK(n,a) gen_count_ok(n, a, __func__)   /*r71*/
#define DEL_OK(n,a) del_count_ok(n, a, __func__)   /*r71*/
#define ARR_OK(n) arr_count_ok(n, __func__)
static int out_ok(const void *v, const char *fn) { if (!v) gl_error_at(GL_INVALID_VALUE, fn); return v != 0; }   /*r72*/
#define OUT_OK(v) out_ok(v, __func__)
/* r132 (02): guest-en-sitio en GL/EGL. Ningun puntero guest se
 * desreferencia en sitio: al entrar se copia acotado a memoria host
 * (plat_mem_read, copia por el kernel: desmapear a mitad no tumba el
 * host) y el cuerpo trabaja sobre la copia; los outs se devuelven con
 * plat_mem_write al salir (cleanup, tambien en retornos tempranos).
 * Copia ilegible o cuenta fuera de cota = error de la entrada, sin
 * tocar estado. Los punteros retenidos por diseno (arrays cliente,
 * indices, pixeles con buffer ligado = offset) se copian en su uso. */
typedef struct { void *guest; void *host; size_t n; int wb; void **slot; void *orig; } r132_snap_t;
static void r132_snap_done(r132_snap_t *s) {
    void *host = s->host;   /* r188 (02-7): s->host/guest/n releidos en guarda, writeback, RED y free, por copia guest */
    if (s->wb && s->guest && host && s->n && plat_mem_write((uint64_t)(uintptr_t)s->guest, host, s->n))
        RED1("guest out %p (%zu bytes) no longer writable: result not delivered", s->guest, s->n);
    if (s->slot) *s->slot = s->orig;
    free(host); s->host = NULL;
}
static int r132_snap_init(r132_snap_t *s, const void *g, size_t n, int wb, int copyin) {
    *s = (r132_snap_t){(void *)g, NULL, n, wb, NULL, NULL};
    if (!g) return 1;
    if (n > (256u << 20)) return 0;
    void *host = malloc(n ? n : 1);   /* no nulo con n=0 sigue no nulo en la copia; r188 (02-7): s->host releido en guarda, copia, memset y error */
    if (!host) return 0;
    s->host = host;
    if (copyin && n && plat_mem_read((uint64_t)(uintptr_t)g, host, n)) { free(host); s->host = NULL; return 0; }
    /* r133: con n=0 la copia de 1 byte quedaba sin inicializar en la
     * via copyin; un cuerpo que la mirara leia basura del heap. */
    if (!copyin || !n) memset(host, 0, n ? n : 1);
    return 1;
}
static int r132_snap_in(r132_snap_t *s, const void *g, size_t n) { return r132_snap_init(s, g, n, 0, 1); }
static int r132_snap_out(r132_snap_t *s, const void *g, size_t n) { return r132_snap_init(s, g, n, 1, 1); }
static int r132_snap_outz(r132_snap_t *s, const void *g, size_t n) { return r132_snap_init(s, g, n, 1, 0); }
/* Cuenta guest (con signo) a bytes: -1 si negativa o pasada de la cota. */
static int64_t r132_bytes(int64_t count, size_t elem, int64_t max) {
    if (count < 0 || count > max) return -1;
    __uint128_t n = (__uint128_t)(uint64_t)count * elem;
    return n > (256u << 20) ? -1 : (int64_t)n;
}
/* Cadena guest acotada: copia hasta el NUL o cap; sin NUL en la cota o
 * ilegible = fallo (nunca truncada en silencio para comparar). */
static int r132_snap_str(r132_snap_t *s, const char *g, size_t cap) {
    *s = (r132_snap_t){(void *)g, NULL, 0, 0, NULL, NULL};
    if (!g) return 1;
    char *host = malloc(cap);
    if (!host) return 0;
    size_t pos = 0;
    while (pos < cap) {
        size_t want = cap - pos > 64 ? 64 : cap - pos;
        if (plat_mem_read((uint64_t)(uintptr_t)g + pos, host + pos, want)) {
            /* el trozo puede cruzar a pagina desmapeada tras el NUL: byte a byte */
            size_t k = 0;
            while (k < want && !plat_mem_read((uint64_t)(uintptr_t)g + pos + k, host + pos + k, 1)) {
                if (!host[pos + k]) { s->host = host; s->n = pos + k + 1; return 1; }
                k++;
            }
            free(host); return 0;
        }
        for (size_t k = 0; k < want; k++) if (!host[pos + k]) { s->host = host; s->n = pos + k + 1; return 1; }
        pos += want;
    }
    free(host); return 0;
}
/* Atributos EGL: pares terminados en EGL_NONE (0x3038), cota de pares. */
static int r132_snap_attr(r132_snap_t *s, const EGLint *g, int maxpairs) {
    *s = (r132_snap_t){(void *)g, NULL, 0, 0, NULL, NULL};
    if (!g) return 1;
    EGLint *host = malloc((size_t)(maxpairs + 1) * 2 * sizeof *host);
    if (!host) return 0;
    for (int i = 0; i < maxpairs; i++) {
        if (plat_mem_read((uint64_t)(uintptr_t)(g + 2 * i), host + 2 * i, 2 * sizeof *host)) { free(host); return 0; }
        if (host[2 * i] == 0x3038) { s->host = host; s->n = (size_t)(2 * i + 1) * sizeof *host; return 1; }
    }
    host[2 * maxpairs] = 0x3038; host[2 * maxpairs + 1] = 0;
    s->host = host; s->n = (size_t)(2 * maxpairs + 2) * sizeof *host; return 1;
}
typedef struct { r132_snap_t *v; int n, cap; } r132_list_t;
static void r132_list_done(r132_list_t *l) {
    r132_snap_t *v = l->v;   /* r188 (02-6): residual gemelo de VK r185 (02-1), l->v/n releidos por nodo al cerrar y l->n/cap/v en guarda, realloc y alta en GL */
    for (int i = l->n - 1; i >= 0; i--) r132_snap_done(&v[i]);
    free(v); l->v = NULL; l->n = l->cap = 0;
}
static int r132_list_push(r132_list_t *l, r132_snap_t *s) {
    int n = l->n, cap0 = l->cap; r132_snap_t *v0 = l->v;   /* r188 (02-6) */
    if (n == cap0) {
        if (cap0 > INT_MAX / 2) { free(s->host); s->host = NULL; return 0; }   /* r189 (02-10): 2*cap0 desbordaba int, como los gemelos ya guardados */
        int cap = cap0 ? 2 * cap0 : 8;
        r132_snap_t *v = realloc(v0, (size_t)cap * sizeof *v);
        if (!v) { free(s->host); s->host = NULL; return 0; }
        l->v = v0 = v; l->cap = cap;
    }
    v0[n] = *s; l->n = n + 1; return 1;
}
/* Copia *slot (campo puntero dentro de una copia host) y lo sustituye
 * por la copia; al salir se restaura el valor guest antes de que la
 * copia padre se devuelva, para no escribir direcciones host al guest. */
static int r132_list_add(r132_list_t *l, void **slot, size_t n, int wb) {
    if (!slot || !*slot) return 1;
    /* r133: con n=0 el slot conservaba el puntero guest y un cuerpo
     * que solo mirara no-nulo (o leyera el primer elemento pese a la
     * cuenta 0) lo desreferenciaba en sitio. Sustituir por un dummy
     * host a cero, restaurado al salir, sin writeback. */
    if (!n) wb = 0;
    r132_snap_t s;
    if (!r132_snap_init(&s, *slot, n, wb, 1)) return 0;
    s.slot = slot; s.orig = *slot;
    if (!r132_list_push(l, &s)) return 0;
    *slot = s.host; return 1;
}
static int r132_list_add_str(r132_list_t *l, const char **slot, size_t cap) {
    if (!slot || !*slot) return 1;
    r132_snap_t s;
    if (!r132_snap_str(&s, *slot, cap)) return 0;
    s.slot = (void **)slot; s.orig = (void *)*slot;
    if (!r132_list_push(l, &s)) return 0;
    *slot = s.host; return 1;
}
static int range_ok(GLuint first, GLsizei n, GLuint max, GLenum e, const char *fn) {   /*r72: first+n envolvia (UINT_MAX+2->0) y mutaba a medias*/
    if (n < 0 || first > max || (GLuint)n > max - first) { gl_error_at(e, fn); return 0; } return 1; }
#define RANGE_OK(f,n,m,e) range_ok(f, n, m, e, __func__)
static int buf_tgt_ok(GLenum t) { return t == GL_ARRAY_BUFFER || t == GL_ELEMENT_ARRAY_BUFFER || t == GL_UNIFORM_BUFFER || t == GL_TEXTURE_BUFFER || t == GL_PIXEL_PACK_BUFFER || t == GL_PIXEL_UNPACK_BUFFER || t == 0x8f36 || t == 0x8f37; }   /*r73*/
static int buf_tgt_unimpl(GLenum t) { return t == 0x8c8e || t == 0x90d2 || t == 0x92c0 || t == 0x8f3f || t == 0x90ee || t == 0x9192; }   /*r73*/
static int tex_tgt_unimpl(GLenum t) { return t == 0xde0 || t == 0x8c18 || t == 0x84f5 || t == 0x9009 || t == 0x9100 || t == 0x9102; }   /*r73*/
static GLenum clear_err(GLenum b, GLint d, int k) {   /*r73*/
    int col = b == GL_COLOR, alt = k == 0 ? b == GL_DEPTH : k == 1 ? b == GL_STENCIL : k == 3 ? b == 0x84f9 : 0;
    if (k == 3) return alt ? (d ? GL_INVALID_VALUE : 0) : GL_INVALID_ENUM;
    if (col) return d < 0 || d >= NGL_COLORS ? GL_INVALID_VALUE : 0;
    return alt ? (d ? GL_INVALID_VALUE : 0) : GL_INVALID_ENUM; }
// A shader or program name, as a call that takes one checks it: 1 for an object of that kind; else GL_INVALID_VALUE (no such object) or GL_INVALID_OPERATION (the other kind)
static int sp_check(GLuint n, int prog, const char *fn) {
    if (!n || n >= g_nsps || !g_sps[n]) { gl_error_at(GL_INVALID_VALUE, fn); return 0; }
    if (!g_sps[n]->is_prog != !prog) { gl_error_at(GL_INVALID_OPERATION, fn); return 0; }
    return 1;
}
#define SP_CHECK(n, prog) sp_check(n, prog, __func__)

// ---------- Context state ----------
// units: as many as GL_MAX_COMBINED_TEXTURE_IMAGE_UNITS says (LÖVE binds a texture of each type to every one at start); fb / read_fb: the draw and read framebuffers;
// va: each attribute's current value (glVertexAttrib4f), what a vertex input reads when its array is disabled: LÖVE's VertexColor and ConstantColor
// A face's stencil state: GL keeps one for front faces and one for back faces (glStencilFuncSeparate, glStencilOpSeparate, glStencilMaskSeparate); glStencilFunc / Op / Mask set both
typedef struct { GLenum func, fail, zfail, pass; GLint ref; GLuint mask, wmask; } stface_t;
#define STFACE0 {0x207 /* ALWAYS */, GL_KEEP, GL_KEEP, GL_KEEP, 0, 0xffffffff, 0xffffffff}
#define NCLIP 8
typedef struct {
    buf_bind_t array_buf, uniform_buf, texture_buf, pack_buf, unpack_buf, copy_buf[2];   /* r65: COPY_READ/WRITE */
    rb_bind_t rb;
    GLuint fb, read_fb, prog, vao; int unit;
    struct { buf_bind_t buf; GLintptr off; GLsizeiptr size; } ubo[NUBO];   // glBindBufferRange / Base (size 0: the whole buffer)
    struct { tex_bind_t t2d, tcube, t3d, t2da, tbuf; so_bind_t samp; } units[NUNITS];   // samp: the sampler object bound to the unit (glBindSampler), 0 for the texture's own parameters
    float clear_c[4], blend_c[4]; double clear_d; int clear_s;
    uint8_t cmask[NGL_COLORS], default_read;
    GLenum default_draw, default_read_e;   /* r70 */
    uint8_t dmask, depth, cull, scissor, stencil, poffset, poffset_line, lines, srgb, depth_clamp, rast_discard;   /* r62; r63: blend pasa a por-attachment */   // lines: glPolygonMode GL_LINE
    uint8_t blend[NGL_COLORS];   /* r63: glEnablei(GL_BLEND, i) */
    uint8_t clip[NCLIP];   // shader-written clipping distances enabled in this context
    GLenum dfunc, cull_face, front, bsrc[NGL_COLORS], bdst[NGL_COLORS], bsa[NGL_COLORS], bda[NGL_COLORS], eqc[NGL_COLORS], eqa[NGL_COLORS];   /* r63: glBlendFunci/Equationi (core 4.0) no existían: eglGetProcAddress devolvía nulo */
    uint8_t sample_mask_on, a2c, a2one, sample_cov_on, sample_cov_invert; GLbitfield sample_mask; float min_sample_shading, sample_cov;   /* r61 */
    uint8_t restart, restart_fixed; GLuint restart_index;
    stface_t st[2];   // [0] front faces, [1] back faces
    GLint vp[4], sc[4]; float pfactor, punits, pclamp, psize, dnear, dfar;   /*r70*/
    float va[16][4]; int32_t va_i[16][4]; uint8_t va_kind[16];   /* r66: valor actual entero (kind 1/2 = i/ui) */
    int unpack_align, unpack_row, pack_align, unpack_swap;
    uint32_t palette[256]; int npalette, color_table, index_shift, index_offset;
    int swap_interval;
    uint64_t caps2; int px[20]; float lwidth; uint8_t pmode[2]; uint16_t hint[8];   /*r70*/
} gl_state;
#define GL_STATE_DEFAULT { .cmask = {0xf, 0xf, 0xf, 0xf, 0xf, 0xf, 0xf, 0xf}, .default_draw = GL_BACK, .default_read = 1, .default_read_e = GL_BACK, \
       .dmask = 1, .dfunc = 0x201, .cull_face = GL_BACK, .front = GL_CCW, .bsrc = {1,1,1,1,1,1,1,1}, .bdst = {0}, .bsa = {1,1,1,1,1,1,1,1}, .bda = {0}, .eqc = {GL_FUNC_ADD,GL_FUNC_ADD,GL_FUNC_ADD,GL_FUNC_ADD,GL_FUNC_ADD,GL_FUNC_ADD,GL_FUNC_ADD,GL_FUNC_ADD}, .eqa = {GL_FUNC_ADD,GL_FUNC_ADD,GL_FUNC_ADD,GL_FUNC_ADD,GL_FUNC_ADD,GL_FUNC_ADD,GL_FUNC_ADD,GL_FUNC_ADD}, \
       .st = {STFACE0, STFACE0}, .clear_d = 1, .unpack_align = 4, .pack_align = 4, \
       .swap_interval = 1, .psize = 1, .dfar = 1, .sample_mask = UINT32_MAX, .caps2 = 3, .lwidth = 1, .pmode = {2, 2}, .hint = {0x1100,0x1100,0x1100,0x1100,0x1100,0x1100,0x1100,0x1100}, \
       .va = {{0, 0, 0, 1}, {0, 0, 0, 1}, {0, 0, 0, 1}, {0, 0, 0, 1}, {0, 0, 0, 1}, {0, 0, 0, 1}, {0, 0, 0, 1}, {0, 0, 0, 1}, \
              {0, 0, 0, 1}, {0, 0, 0, 1}, {0, 0, 0, 1}, {0, 0, 0, 1}, {0, 0, 0, 1}, {0, 0, 0, 1}, {0, 0, 0, 1}, {0, 0, 0, 1}}}
static void state_release_objects(gl_state *s) {
    buf_bind_set(&s->array_buf, 0, NULL);
    buf_bind_set(&s->uniform_buf, 0, NULL);
    buf_bind_set(&s->texture_buf, 0, NULL);
    buf_bind_set(&s->pack_buf, 0, NULL);
    buf_bind_set(&s->unpack_buf, 0, NULL);
    buf_bind_set(&s->copy_buf[0], 0, NULL); buf_bind_set(&s->copy_buf[1], 0, NULL);   /* r65 */
    for (int i = 0; i < NUBO; i++) {
        buf_bind_set(&s->ubo[i].buf, 0, NULL);
        s->ubo[i].off = 0; s->ubo[i].size = 0;
    }
    rb_bind_set(&s->rb, 0, NULL);
    for (int u = 0; u < NUNITS; u++) {
        __auto_type unit = &s->units[u];   /* r183 (02-5): s->units[u] recalculado en los seis bindings por unidad */
        tex_bind_set(&unit->t2d, 0, NULL);
        tex_bind_set(&unit->tcube, 0, NULL);
        tex_bind_set(&unit->t3d, 0, NULL);
        tex_bind_set(&unit->t2da, 0, NULL);
        tex_bind_set(&unit->tbuf, 0, NULL);
        so_bind_set(&unit->samp, 0, NULL);
    }
}
static gl_state S = GL_STATE_DEFAULT;
static vao_t *cur_vao(void) { GLuint vao = S.vao; return vao && vao < g_nvaos && g_vaos[vao] ? g_vaos[vao] : &g_vao0; }   /* r178 (02-3): S.vao leido cuatro veces por llamada */
static tex_bind_t *unit_slot(int unit, GLenum target) {   // a unit's binding of a texture target (a cube face names the cube); NULL for a target this layer does not have
    if (target >= GL_TEXTURE_CUBE_MAP_POSITIVE_X && target <= GL_TEXTURE_CUBE_MAP_NEGATIVE_Z) target = GL_TEXTURE_CUBE_MAP;
    if (unit < 0 || unit >= NUNITS) return NULL;
    switch (target) {
        case GL_TEXTURE_2D: return &S.units[unit].t2d; case GL_TEXTURE_CUBE_MAP: return &S.units[unit].tcube;
        case GL_TEXTURE_3D: return &S.units[unit].t3d; case GL_TEXTURE_2D_ARRAY: return &S.units[unit].t2da;
        case GL_TEXTURE_BUFFER: return &S.units[unit].tbuf;
    }
    return NULL;
}
static tex_t *bound_tex(GLenum target) { tex_bind_t *s = unit_slot(S.unit, target);   /*r73*/
    if (!s && !tex_tgt_unimpl(target)) gl_error(GL_INVALID_ENUM); return s ? s->obj : NULL; }

// ---------- The window surface ----------
#define NWIN 3
enum { WIN_COLOR_BITS = 8, WIN_DEPTH_BITS = 24, WIN_STENCIL_BITS = 8 };
static struct { int made; uint32_t w, h; __strong id<MTLTexture> col[NWIN], srgb_rt[NWIN], ds; uint64_t serial[NWIN], ticket[NWIN]; int cur; } g_win;
static void win_make(uint32_t w, uint32_t h) {
    @autoreleasepool {
        pass_end();
        for (int i = 0; i < NWIN; i++) { uint64_t ticket = g_win.ticket[i]; if (ticket) mtl_present_wait(ticket); }   /* r187 (02-6): ticket/serial leidos en guarda y otra vez en la llamada, por imagen recreada */
        /* r243 (02-3): un reintento al mismo tamano (made=0 por
         * OOM en una imagen o en ds) soltaba y recreaba las tres
         * imagenes a pantalla completa en cada uso: churn de
         * memoria justo bajo la presion que lo causo, y la que
         * si cabia podia dejar de caber. Al mismo tamano se
         * conserva lo creado y solo se pide lo que falta; a otro
         * tamano, como antes. */
        int same = g_win.w == w && g_win.h == h && !g_win.made;
        if (!same) {
            for (int i = 0; i < NWIN; i++) { uint64_t serial = g_win.serial[i]; if (serial) mtl_ext_tex_release(serial); g_win.col[i] = nil; g_win.serial[i] = 0; }   // the surface it replaces (another size): let go once its presents complete
            g_win.ds = nil;
        }
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:w height:h mipmapped:NO];
        td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead; td.storageMode = MTLStorageModePrivate;
        for (int i = 0; i < NWIN; i++) {
            g_win.ticket[i] = 0;
            if (g_win.col[i]) continue;   /* r243 (02-3): ya creada a este tamano */
            g_win.srgb_rt[i] = nil;
            id<MTLTexture> col = [g_dev newTextureWithDescriptor:td];   /* r187 (02-6): g_win.col[i] asignado y releido para mtl_ext_tex */
            g_win.col[i] = col;
            /* r230 (02-2): col nil se registraba en el present y
             * made=1 daba la superficie por creada para siempre. */
            g_win.serial[i] = col ? mtl_ext_tex((__bridge void *)col) : 0;
        }
        if (!g_win.ds) {
            td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float_Stencil8 width:w height:h mipmapped:NO];
            td.usage = MTLTextureUsageRenderTarget; td.storageMode = MTLStorageModePrivate;
            g_win.ds = [g_dev newTextureWithDescriptor:td];
        }
        // Horizon's graphic buffers start zeroed, whereas private Metal textures leave lossless-compression
        // metadata uninitialized until first written (sampling before a draw decodes as magenta).
        id<MTLCommandBuffer> cb = cb_get();
        for (int i = 0; i < NWIN; i++) {
            if (!g_win.col[i]) continue;
            MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
            /* r183 (02-4): colorAttachments[0]/depthAttachment/stencilAttachment
             * pedidos por propiedad en cada imagen de la ventana recreada */
            MTLRenderPassColorAttachmentDescriptor *ca = rp.colorAttachments[0];
            ca.texture = g_win.col[i]; ca.loadAction = MTLLoadActionClear;
            ca.clearColor = MTLClearColorMake(0, 0, 0, 0); ca.storeAction = MTLStoreActionStore;
            if (i == 0 && g_win.ds) {
                MTLRenderPassDepthAttachmentDescriptor *da = rp.depthAttachment;
                da.texture = g_win.ds; da.loadAction = MTLLoadActionClear;
                da.clearDepth = 1.0; da.storeAction = MTLStoreActionStore;
                MTLRenderPassStencilAttachmentDescriptor *sa = rp.stencilAttachment;
                sa.texture = g_win.ds; sa.loadAction = MTLLoadActionClear;
                sa.clearStencil = 0; sa.storeAction = MTLStoreActionStore;
            }
            id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rp];
            [enc endEncoding];
        }
        g_win.w = w; g_win.h = h; g_win.cur = 0;
        g_win.made = g_win.ds && g_win.col[0] && g_win.col[1] && g_win.col[2];   /* r230 (02-2): sin imagenes no hay superficie; el siguiente uso reintenta */
    }
    if (g_win.made) GLOG("window surface %ux%u (RGBA8, depth 32F + stencil 8, %d images)", w, h, NWIN);
    else RED1("window surface %ux%u could not be made (out of memory); retrying on next use", w, h);   /* r230 (02-2) */
}
// The Switch's desktop GL window can encode sRGB when GL_FRAMEBUFFER_SRGB is enabled.
// Present and read back through the raw view so the stored display values are used directly.
static id<MTLTexture> win_color_attachment(void) {
    int i = g_win.cur;
    id<MTLTexture> col = g_win.col[i];   /* r169 (02-2): col[i] leido en la salida cruda, al crear la vista y en el fallo; srgb_rt[i] tres veces */
    if (!S.srgb) return col;
    id<MTLTexture> srgb = g_win.srgb_rt[i];   /* r169 (02-2) */
    if (!srgb) {
        srgb = [col newTextureViewWithPixelFormat:MTLPixelFormatRGBA8Unorm_sRGB];
        g_win.srgb_rt[i] = srgb;
        /* r156 (02-10): die si la vista sRGB no se puede crear;
         * degradar a la vista cruda (color sin convertir) y
         * reintentar en el siguiente pass. */
        if (!srgb) { RED1("cannot make the sRGB view of the window colour attachment"); return col; }   /* r169 (02-2) */
    }
    return srgb;
}

// ---------- Formats ----------
// fmt: index into g_fmt. A swizzle only where Metal's default differs from GL's: Metal reads a channel a format lacks as 0 (alpha 1), as GL does, so only the luminance /
// alpha formats and DXT1 without alpha have one (Metal refuses a swizzle on a render target, and GL cannot render into those). Conversions on upload: CV_COPY (the bytes as given), CV_RGB8 (RGB → RGBA), CV_CONVERT (per-pixel conversion), CV_565 / CV_4444 / CV_5551 (16-bit packed → RGBA8), CV_INDEX (8-bit colour
// indices through the glColorTable palette). bw / bh: block size of a compressed format, bytes: per texel or per block
enum { CV_COPY, CV_RGB8, CV_565, CV_4444, CV_5551, CV_INDEX, CV_SWAP_RB, CV_NONE, CV_CONVERT };
enum { K_COL, K_DEPTH, K_DS, K_BLOCK };
typedef struct { MTLPixelFormat pf; uint8_t bytes, bw, bh, kind; MTLTextureSwizzleChannels swz; const char *name; } fmt_t;
#define SWZ(r, g, b, a) {MTLTextureSwizzle##r, MTLTextureSwizzle##g, MTLTextureSwizzle##b, MTLTextureSwizzle##a}
#define SW0 SWZ(Red, Green, Blue, Alpha)
enum { F_RGBA8, F_BGRA8, F_SRGBA8, F_R8, F_RG8, F_L8, F_A8, F_LA8, F_RGBA16F, F_RGBA32F, F_R16F, F_RG16F, F_R32F, F_RG32F, F_RG11B10F, F_RGB10A2, F_RGBA16,
       F_D16, F_D32F, F_D32FS8, F_S8, F_BC1_RGB, F_BC1, F_BC2, F_BC3, F_BC1_SRGB, F_BC2_SRGB, F_BC3_SRGB, F_BC4, F_BC4S, F_BC5, F_BC5S, F_BC7, F_BC7_SRGB, F_BC6S, F_BC6U,
       F_ETC2_RGB8, F_ETC2_SRGB8, F_ETC2_RGB8A1, F_ETC2_SRGB8A1, F_EAC_RGBA8, F_EAC_SRGBA8, F_EAC_R11, F_EAC_R11S, F_EAC_RG11, F_EAC_RG11S,
       F_ASTC4, F_ASTC4_SRGB, F_R16UI, F_RG32UI, F_RGBA32UI, F_RG16, F_N };
static const fmt_t g_fmt[F_N] = {
    [F_RGBA8] = {MTLPixelFormatRGBA8Unorm, 4, 1, 1, K_COL, SW0, "RGBA8"}, [F_BGRA8] = {MTLPixelFormatBGRA8Unorm, 4, 1, 1, K_COL, SW0, "BGRA8"},
    [F_SRGBA8] = {MTLPixelFormatRGBA8Unorm_sRGB, 4, 1, 1, K_COL, SW0, "SRGB8_ALPHA8"},
    [F_R8] = {MTLPixelFormatR8Unorm, 1, 1, 1, K_COL, SW0, "R8"}, [F_RG8] = {MTLPixelFormatRG8Unorm, 2, 1, 1, K_COL, SW0, "RG8"},
    [F_RG16] = {MTLPixelFormatRG16Unorm, 4, 1, 1, K_COL, SW0, "RG16"},
    [F_L8] = {MTLPixelFormatR8Unorm, 1, 1, 1, K_COL, SWZ(Red, Red, Red, One), "LUMINANCE"}, [F_A8] = {MTLPixelFormatR8Unorm, 1, 1, 1, K_COL, SWZ(Zero, Zero, Zero, Red), "ALPHA"},
    [F_LA8] = {MTLPixelFormatRG8Unorm, 2, 1, 1, K_COL, SWZ(Red, Red, Red, Green), "LUMINANCE_ALPHA"},
    [F_RGBA16F] = {MTLPixelFormatRGBA16Float, 8, 1, 1, K_COL, SW0, "RGBA16F"}, [F_RGBA32F] = {MTLPixelFormatRGBA32Float, 16, 1, 1, K_COL, SW0, "RGBA32F"},
    [F_R16F] = {MTLPixelFormatR16Float, 2, 1, 1, K_COL, SW0, "R16F"}, [F_RG16F] = {MTLPixelFormatRG16Float, 4, 1, 1, K_COL, SW0, "RG16F"},
    [F_R32F] = {MTLPixelFormatR32Float, 4, 1, 1, K_COL, SW0, "R32F"}, [F_RG32F] = {MTLPixelFormatRG32Float, 8, 1, 1, K_COL, SW0, "RG32F"},
    [F_RG11B10F] = {MTLPixelFormatRG11B10Float, 4, 1, 1, K_COL, SW0, "R11F_G11F_B10F"},
    [F_RGB10A2] = {MTLPixelFormatRGB10A2Unorm, 4, 1, 1, K_COL, SW0, "RGB10_A2"}, [F_RGBA16] = {MTLPixelFormatRGBA16Unorm, 8, 1, 1, K_COL, SW0, "RGBA16"},
    [F_D16] = {MTLPixelFormatDepth16Unorm, 2, 1, 1, K_DEPTH, SW0, "DEPTH16"}, [F_D32F] = {MTLPixelFormatDepth32Float, 4, 1, 1, K_DEPTH, SW0, "DEPTH24/32"},
    [F_D32FS8] = {MTLPixelFormatDepth32Float_Stencil8, 8, 1, 1, K_DS, SW0, "DEPTH24_STENCIL8"}, [F_S8] = {MTLPixelFormatStencil8, 1, 1, 1, K_DS, SW0, "STENCIL8"},
    [F_BC1_RGB] = {MTLPixelFormatBC1_RGBA, 8, 4, 4, K_BLOCK, SWZ(Red, Green, Blue, One), "DXT1 RGB"}, [F_BC1] = {MTLPixelFormatBC1_RGBA, 8, 4, 4, K_BLOCK, SW0, "DXT1"},
    [F_BC2] = {MTLPixelFormatBC2_RGBA, 16, 4, 4, K_BLOCK, SW0, "DXT3"}, [F_BC3] = {MTLPixelFormatBC3_RGBA, 16, 4, 4, K_BLOCK, SW0, "DXT5"},
    [F_BC1_SRGB] = {MTLPixelFormatBC1_RGBA_sRGB, 8, 4, 4, K_BLOCK, SW0, "DXT1 sRGB"}, [F_BC2_SRGB] = {MTLPixelFormatBC2_RGBA_sRGB, 16, 4, 4, K_BLOCK, SW0, "DXT3 sRGB"},
    [F_BC3_SRGB] = {MTLPixelFormatBC3_RGBA_sRGB, 16, 4, 4, K_BLOCK, SW0, "DXT5 sRGB"},
    [F_BC4] = {MTLPixelFormatBC4_RUnorm, 8, 4, 4, K_BLOCK, SW0, "RGTC1"}, [F_BC4S] = {MTLPixelFormatBC4_RSnorm, 8, 4, 4, K_BLOCK, SW0, "RGTC1 signed"},
    [F_BC5] = {MTLPixelFormatBC5_RGUnorm, 16, 4, 4, K_BLOCK, SW0, "RGTC2"}, [F_BC5S] = {MTLPixelFormatBC5_RGSnorm, 16, 4, 4, K_BLOCK, SW0, "RGTC2 signed"},
    [F_BC7] = {MTLPixelFormatBC7_RGBAUnorm, 16, 4, 4, K_BLOCK, SW0, "BPTC"}, [F_BC7_SRGB] = {MTLPixelFormatBC7_RGBAUnorm_sRGB, 16, 4, 4, K_BLOCK, SW0, "BPTC sRGB"},
    [F_BC6S] = {MTLPixelFormatBC6H_RGBFloat, 16, 4, 4, K_BLOCK, SW0, "BPTC signed float"},
    [F_BC6U] = {MTLPixelFormatBC6H_RGBUfloat, 16, 4, 4, K_BLOCK, SW0, "BPTC unsigned float"},
    [F_ETC2_RGB8] = {MTLPixelFormatETC2_RGB8, 8, 4, 4, K_BLOCK, SW0, "ETC2 RGB8"}, [F_ETC2_SRGB8] = {MTLPixelFormatETC2_RGB8_sRGB, 8, 4, 4, K_BLOCK, SW0, "ETC2 sRGB8"},
    [F_ETC2_RGB8A1] = {MTLPixelFormatETC2_RGB8A1, 8, 4, 4, K_BLOCK, SW0, "ETC2 RGB8A1"}, [F_ETC2_SRGB8A1] = {MTLPixelFormatETC2_RGB8A1_sRGB, 8, 4, 4, K_BLOCK, SW0, "ETC2 sRGB8A1"},
    [F_EAC_RGBA8] = {MTLPixelFormatEAC_RGBA8, 16, 4, 4, K_BLOCK, SW0, "EAC RGBA8"}, [F_EAC_SRGBA8] = {MTLPixelFormatEAC_RGBA8_sRGB, 16, 4, 4, K_BLOCK, SW0, "EAC sRGBA8"},
    [F_EAC_R11] = {MTLPixelFormatEAC_R11Unorm, 8, 4, 4, K_BLOCK, SW0, "EAC R11"}, [F_EAC_R11S] = {MTLPixelFormatEAC_R11Snorm, 8, 4, 4, K_BLOCK, SW0, "EAC R11 signed"},
    [F_EAC_RG11] = {MTLPixelFormatEAC_RG11Unorm, 16, 4, 4, K_BLOCK, SW0, "EAC RG11"}, [F_EAC_RG11S] = {MTLPixelFormatEAC_RG11Snorm, 16, 4, 4, K_BLOCK, SW0, "EAC RG11 signed"},
    [F_ASTC4] = {MTLPixelFormatASTC_4x4_LDR, 16, 4, 4, K_BLOCK, SW0, "ASTC 4x4"}, [F_ASTC4_SRGB] = {MTLPixelFormatASTC_4x4_sRGB, 16, 4, 4, K_BLOCK, SW0, "ASTC 4x4 sRGB"},
    [F_RG32UI] = {MTLPixelFormatRG32Uint, 8, 1, 1, K_COL, SW0, "RG32UI"}, [F_RGBA32UI] = {MTLPixelFormatRGBA32Uint, 16, 1, 1, K_COL, SW0, "RGBA32UI"},
    [F_R16UI] = {MTLPixelFormatR16Uint, 2, 1, 1, K_COL, SW0, "R16UI"},
};
// internal format (+ format / type for unsized ones) → fmt and the conversion of the given data; -1 when not mapped
static int fmt_pick(GLint ifmt, GLenum format, GLenum type, int *cv) {
    *cv = CV_COPY;
    if (ifmt == GL_RG16) return F_RG16;
    if (format == GL_COLOR_INDEX) { *cv = type == GL_UNSIGNED_BYTE ? CV_INDEX : CV_NONE; return F_RGBA8; }
    if (type == GL_UNSIGNED_SHORT_5_6_5) { *cv = CV_565; return F_RGBA8; }
    if (type == GL_UNSIGNED_SHORT_4_4_4_4) { *cv = CV_4444; return F_RGBA8; }
    if (type == GL_UNSIGNED_SHORT_5_5_5_1) { *cv = CV_5551; return F_RGBA8; }
    int half = type == GL_HALF_FLOAT, fl = type == GL_FLOAT;
    int rg = format == GL_RED || format == GL_RG;
    switch (ifmt) {
        case GL_RGBA: case GL_RGBA8: case 4:
            if (rg && ifmt == GL_RGBA8) return F_RGBA8;
            if (fl) return F_RGBA32F;
            if (half) return F_RGBA16F;
            if (format == GL_BGRA) return F_BGRA8;
            if (format == GL_RGB) { *cv = CV_RGB8; return F_RGBA8; }
            return F_RGBA8;
        case GL_RGB: case GL_RGB8: case 3:
            if (rg && ifmt == GL_RGB8) return F_RGBA8;
            if (fl || half) { if (!rg) *cv = CV_NONE; return F_RGBA16F; }
            if (format == GL_RGBA || rg) return F_RGBA8;
            *cv = CV_RGB8; return F_RGBA8;
        case GL_BGRA: return F_BGRA8;
        case GL_RGBA4: case GL_RGB5_A1: case GL_RGB565: return F_RGBA8;   // glTexStorage2D's sized formats (no data: the uploads are converted by their type)
        case GL_SRGB8_ALPHA8: if (format == GL_BGRA && type == GL_UNSIGNED_BYTE) *cv = CV_SWAP_RB; return F_SRGBA8;
        case GL_RED: case GL_R8: return fl ? F_R32F : half ? F_R16F : F_R8;
        case GL_RG: case GL_RG8: return fl ? F_RG32F : half ? F_RG16F : F_RG8;
        case GL_LUMINANCE: case 1: return F_L8;
        case GL_ALPHA: return F_A8;
        case GL_LUMINANCE_ALPHA: case 2: return F_LA8;
        case GL_RGBA16F: if (fl && !rg) { *cv = CV_NONE; } return F_RGBA16F;
        case GL_RGB16F: if ((format && format != GL_RGBA) || (fl && !rg)) *cv = CV_NONE; return F_RGBA16F;
        case GL_RGBA32F: return F_RGBA32F;
        case GL_RGB32F: if (format && format != GL_RGBA) *cv = CV_NONE; return F_RGBA32F;
        case GL_R16F: return F_R16F;
        case GL_RG16F: return F_RG16F;
        case GL_R32F: return F_R32F;
        case GL_RG32F: return F_RG32F;
        case GL_R16UI: if (format != GL_RED_INTEGER || type != GL_UNSIGNED_SHORT) *cv = CV_NONE; return F_R16UI;
        case GL_RG32UI: if (format != GL_RG_INTEGER || type != GL_UNSIGNED_INT) *cv = CV_NONE; return F_RG32UI;
        case GL_RGBA32UI: if (format != GL_RGBA_INTEGER || type != GL_UNSIGNED_INT) *cv = CV_NONE; return F_RGBA32UI;
        case GL_R11F_G11F_B10F: if (type != GL_UNSIGNED_INT_10F_11F_11F_REV) *cv = CV_NONE; return F_RG11B10F;
        case GL_RGB10_A2: return F_RGB10A2;
        case GL_RGBA16: return F_RGBA16;
        case GL_DEPTH_COMPONENT16: return F_D16;
        case GL_DEPTH_COMPONENT: case GL_DEPTH_COMPONENT24: case GL_DEPTH_COMPONENT32: case GL_DEPTH_COMPONENT32F: if (type != GL_FLOAT) *cv = CV_NONE; return F_D32F;
        case GL_DEPTH_STENCIL: case GL_DEPTH24_STENCIL8: case GL_DEPTH32F_STENCIL8: *cv = CV_NONE; return F_D32FS8;
        case GL_STENCIL_INDEX8: *cv = CV_NONE; return F_S8;
        case GL_COMPRESSED_RGB_S3TC_DXT1: return F_BC1_RGB;
        case GL_COMPRESSED_RGBA_S3TC_DXT1: return F_BC1;
        case GL_COMPRESSED_RGBA_S3TC_DXT3: return F_BC2;
        case GL_COMPRESSED_RGBA_S3TC_DXT5: return F_BC3;
        case GL_COMPRESSED_SRGB_S3TC_DXT1: case GL_COMPRESSED_SRGB_ALPHA_S3TC_DXT1: return F_BC1_SRGB;
        case GL_COMPRESSED_SRGB_ALPHA_S3TC_DXT3: return F_BC2_SRGB;
        case GL_COMPRESSED_SRGB_ALPHA_S3TC_DXT5: return F_BC3_SRGB;
        case GL_COMPRESSED_RED_RGTC1: return F_BC4;
        case GL_COMPRESSED_SIGNED_RED_RGTC1: return F_BC4S;
        case GL_COMPRESSED_RG_RGTC2: return F_BC5;
        case GL_COMPRESSED_SIGNED_RG_RGTC2: return F_BC5S;
        case GL_COMPRESSED_RGBA_BPTC_UNORM: return F_BC7;
        case GL_COMPRESSED_SRGB_ALPHA_BPTC_UNORM: return F_BC7_SRGB;
        case GL_COMPRESSED_RGB_BPTC_SIGNED_FLOAT: return F_BC6S;
        case GL_COMPRESSED_RGB_BPTC_UNSIGNED_FLOAT: return F_BC6U;
        case GL_COMPRESSED_R11_EAC: return F_EAC_R11;
        case GL_COMPRESSED_SIGNED_R11_EAC: return F_EAC_R11S;
        case GL_COMPRESSED_RG11_EAC: return F_EAC_RG11;
        case GL_COMPRESSED_SIGNED_RG11_EAC: return F_EAC_RG11S;
        case GL_COMPRESSED_RGB8_ETC2: return F_ETC2_RGB8;
        case GL_COMPRESSED_SRGB8_ETC2: return F_ETC2_SRGB8;
        case GL_COMPRESSED_RGB8_PUNCHTHROUGH_ALPHA1_ETC2: return F_ETC2_RGB8A1;
        case GL_COMPRESSED_SRGB8_PUNCHTHROUGH_ALPHA1_ETC2: return F_ETC2_SRGB8A1;
        case GL_COMPRESSED_RGBA8_ETC2_EAC: return F_EAC_RGBA8;
        case GL_COMPRESSED_SRGB8_ALPHA8_ETC2_EAC: return F_EAC_SRGBA8;
        case GL_COMPRESSED_RGBA_ASTC_4x4: return F_ASTC4;
        case GL_COMPRESSED_SRGB8_ALPHA8_ASTC_4x4: return F_ASTC4_SRGB;
    }
    return -1;
}
static size_t fmt_pitch(int f, uint32_t w) { const fmt_t *m = &g_fmt[f]; return (size_t)((w + m->bw - 1) / m->bw) * m->bytes; }
static size_t fmt_rows(int f, uint32_t h) { const fmt_t *m = &g_fmt[f]; return (h + m->bh - 1) / m->bh; }

static GLenum convert_pixel(int f, GLenum format, GLenum type, const void *data, uint8_t *out, int guest);   /* r132 */

static const struct { GLenum type; uint8_t n, bytes, bits[4], rev; } packed_pixels[] = {
    {0x8032, 3, 1, {3, 3, 2}, 0}, {0x8362, 3, 1, {3, 3, 2}, 1},
    {GL_UNSIGNED_SHORT_5_6_5, 3, 2, {5, 6, 5}, 0}, {0x8364, 3, 2, {5, 6, 5}, 1},
    {GL_UNSIGNED_SHORT_4_4_4_4, 4, 2, {4, 4, 4, 4}, 0}, {0x8365, 4, 2, {4, 4, 4, 4}, 1},
    {GL_UNSIGNED_SHORT_5_5_5_1, 4, 2, {5, 5, 5, 1}, 0}, {0x8366, 4, 2, {5, 5, 5, 1}, 1},
    {0x8035, 4, 4, {8, 8, 8, 8}, 0}, {0x8367, 4, 4, {8, 8, 8, 8}, 1},
    {0x8036, 4, 4, {10, 10, 10, 2}, 0}, {GL_UNSIGNED_INT_2_10_10_10_REV, 4, 4, {10, 10, 10, 2}, 1},
};

static int packed_pixel_index(GLenum type) {
    for (unsigned i = 0; i < sizeof packed_pixels / sizeof *packed_pixels; i++)
        if (packed_pixels[i].type == type) return (int)i;
    return -1;
}

// Unpack row geometry for a client pointer or GL_PIXEL_UNPACK_BUFFER upload.
static size_t unpack_layout(uint32_t w, uint32_t h, GLenum format, GLenum type, int f, int cv, int *comps_out, int *tbytes_out, size_t *sp_out) {
    if (g_fmt[f].kind == K_BLOCK) {
        if (comps_out) *comps_out = 0;
        if (tbytes_out) *tbytes_out = 0;
        if (sp_out) *sp_out = 0;
        return fmt_pitch(f, w) * fmt_rows(f, h);
    }
    static const int comps_of[] = {[GL_RED - GL_RED] = 1, [GL_GREEN - GL_RED] = 1, [GL_BLUE - GL_RED] = 1, [GL_ALPHA - GL_RED] = 1, [GL_RGB - GL_RED] = 3, [GL_RGBA - GL_RED] = 4,
                                   [GL_LUMINANCE - GL_RED] = 1, [GL_LUMINANCE_ALPHA - GL_RED] = 2};
    int comps = format == GL_BGRA || format == GL_RGBA_INTEGER ? 4 : format == GL_RG || format == GL_RG_INTEGER ? 2 :
                format == GL_COLOR_INDEX || format == GL_DEPTH_COMPONENT || format == GL_RED_INTEGER ? 1 :
                format >= GL_RED && format <= GL_LUMINANCE_ALPHA ? comps_of[format - GL_RED] : 4;
    int tbytes = type == GL_FLOAT || type == GL_UNSIGNED_INT || type == GL_INT ? 4 : type == GL_HALF_FLOAT || type == GL_UNSIGNED_SHORT || type == GL_SHORT ? 2 : 1;
    if (cv == CV_565 || cv == CV_4444 || cv == CV_5551) { comps = 1; tbytes = 2; }
    else if (type == GL_UNSIGNED_INT_2_10_10_10_REV || type == GL_UNSIGNED_INT_10F_11F_11F_REV) { comps = 1; tbytes = 4; }
    else if (f == F_RG16) {
        int packed = packed_pixel_index(type);
        if (packed >= 0) { comps = 1; tbytes = packed_pixels[packed].bytes; }
        else if (type == 0x8c3e /* UNSIGNED_INT_5_9_9_9_REV */) { comps = 1; tbytes = 4; }
        else if (format == 0x80e0 /* GL_BGR */) comps = 3;
    }
    size_t row = (size_t)w * comps * tbytes;
    size_t sp = (size_t)(S.unpack_row ? S.unpack_row : w) * comps * tbytes;
    { int al = S.unpack_align; sp = (sp + (size_t)al - 1) & ~(size_t)(al - 1); }   /* r178 (02-5): align leido tres veces y division/multiplicacion; glPixelStorei solo acepta 1/2/4/8 */
    if (comps_out) *comps_out = comps;
    if (tbytes_out) *tbytes_out = tbytes;
    if (sp_out) *sp_out = sp;
    __uint128_t need = (__uint128_t)(uint32_t)S.px[0] * sp + (__uint128_t)(uint32_t)S.px[1] * comps * tbytes + (__uint128_t)sp * (h ? h - 1 : 0) + row;   /*r70*/
    return w && h ? need > SIZE_MAX ? SIZE_MAX : (size_t)need : 0;
}

// The given pixels (GL unpack rules: rows of unpack_row or w pixels, each row aligned to unpack_align) → the Metal texture's bytes, rows packed. NULL data → zeros
static void *pixels_convert(const void *src, uint32_t w, uint32_t h, GLenum format, GLenum type, int f, int cv, size_t *pitch_out) {
    size_t dp = fmt_pitch(f, w), rows = fmt_rows(f, h);
    /* r263 (03-2): el destino convertido no tenia cota: dims dentro
     * del maximo anunciado (16384x16384, o x2048 capas) con formato
     * ancho pedian GiB/TiB a zalloc y die() mataba el proceso, tambien
     * con pixels NULL (ceros) o expansion RED->RGBA32F con la fuente
     * dentro de su cota de 256 MiB. Misma cota que la fuente cliente
     * y los buffers; el llamante rechaza con GL_OUT_OF_MEMORY y una
     * textura mayor se define por storage y subidas por trozos. */
    if (rows && dp > (256u << 20) / rows) { RED1("texture upload converts to over 256 MiB (%ux%u %s)", w, h, g_fmt[f].name); gl_error(GL_OUT_OF_MEMORY); *pitch_out = dp; return NULL; }
    uint8_t *dst = calloc(1, dp * rows + 1); *pitch_out = dp;
    if (!dst) { RED1("out of memory converting a texture upload"); gl_error(GL_OUT_OF_MEMORY); return NULL; }
    if (!src) return dst;
    if (g_fmt[f].kind == K_BLOCK) { memcpy(dst, src, dp * rows); return dst; }   // compressed data has no unpack rows
    int comps, tbytes; size_t sp;
    unpack_layout(w, h, format, type, f, cv, &comps, &tbytes, &sp);
    if (cv == CV_COPY && (format == GL_RED || format == GL_RG) &&
        ((type >= GL_BYTE && type <= GL_FLOAT) || type == GL_HALF_FLOAT) &&
        (f == F_RGBA8 || f == F_SRGBA8 || f == F_RGBA16 || f == F_RGBA16F || f == F_RGBA32F))
        cv = CV_CONVERT;
    if (f == F_RG16 && (format != GL_RG || type != GL_UNSIGNED_SHORT)) cv = CV_CONVERT;
    const uint8_t *source = src + (size_t)S.px[0] * sp + (size_t)S.px[1] * comps * tbytes;   /* r70 */
    // GL_UNPACK_SWAP_BYTES: each 2- or 4-byte element of the source in the other byte order (DOOM 3's light images are RGB565 stored big-endian), swapped into a copy
    // of the rows as given, each row without its alignment padding
    uint8_t *swapped = NULL;
    if (S.unpack_swap && tbytes > 1 && h) {
        size_t row = (size_t)w * comps * tbytes;
        /* r158 (02-4): die() por OOM/desborde del swap guest; sin copia se suben ceros (dst ya es zalloc), registrado, no el proceso. */
        if (sp > (SIZE_MAX - row) / (h - 1 ? h - 1 : 1) || !(swapped = malloc(sp * (h - 1) + row))) { RED1("out of memory for the unpack swap; texture uploaded as zeros"); return dst; }
        for (uint32_t y = 0; y < h; y++) for (size_t i = 0; i < row; i += tbytes) for (int b = 0; b < tbytes; b++) swapped[y * sp + i + b] = source[y * sp + i + tbytes - 1 - b];
        source = swapped;
    }
    for (uint32_t y = 0; y < h; y++) {
        const uint8_t *s = source + y * sp;
        uint8_t *d = dst + y * dp;
        switch (cv) {
            case CV_COPY: memcpy(d, s, umin((uint32_t)dp, (uint32_t)((size_t)w * comps * tbytes))); break;
            case CV_SWAP_RB: for (uint32_t x = 0; x < w; x++) { d[4 * x] = s[4 * x + 2]; d[4 * x + 1] = s[4 * x + 1]; d[4 * x + 2] = s[4 * x]; d[4 * x + 3] = s[4 * x + 3]; } break;
            case CV_RGB8: for (uint32_t x = 0; x < w; x++) { d[4 * x] = s[3 * x]; d[4 * x + 1] = s[3 * x + 1]; d[4 * x + 2] = s[3 * x + 2]; d[4 * x + 3] = 255; } break;
            case CV_CONVERT:
                if (type == GL_UNSIGNED_BYTE && (f == F_RGBA8 || f == F_SRGBA8)) {
                    for (uint32_t x = 0; x < w; x++) {
                        d[4 * x] = s[comps * x];
                        if (comps == 2) d[4 * x + 1] = s[comps * x + 1];
                        d[4 * x + 3] = 255;
                    }
                } else {
                    for (uint32_t x = 0; x < w; x++)
                        convert_pixel(f, format, type, s + (size_t)x * comps * tbytes, d + (size_t)x * g_fmt[f].bytes, 0);
                }
                break;
            case CV_565: for (uint32_t x = 0; x < w; x++) { uint16_t v; memcpy(&v, s + 2 * x, 2); d[4 * x] = (v >> 11) * 255 / 31; d[4 * x + 1] = (v >> 5 & 63) * 255 / 63; d[4 * x + 2] = (v & 31) * 255 / 31; d[4 * x + 3] = 255; } break;
            case CV_4444: for (uint32_t x = 0; x < w; x++) { uint16_t v; memcpy(&v, s + 2 * x, 2); d[4 * x] = (v >> 12) * 17; d[4 * x + 1] = (v >> 8 & 15) * 17; d[4 * x + 2] = (v >> 4 & 15) * 17; d[4 * x + 3] = (v & 15) * 17; } break;
            case CV_5551: for (uint32_t x = 0; x < w; x++) { uint16_t v; memcpy(&v, s + 2 * x, 2); d[4 * x] = (v >> 11) * 255 / 31; d[4 * x + 1] = (v >> 6 & 31) * 255 / 31; d[4 * x + 2] = (v >> 1 & 31) * 255 / 31; d[4 * x + 3] = v & 1 ? 255 : 0; } break;
            case CV_INDEX: {
                /* r178 (02-4): shift/offset/npalette/palette releidos
                 * y el shift reacotado por pixel indexado. */
                int sh = S.index_shift < 0 ? 0 : S.index_shift > 24 ? 24 : S.index_shift;   /* shift guest fuera de [0,31]: UB */
                int ioff = S.index_offset, npal = S.npalette; const uint32_t *pal = S.palette;
                for (uint32_t x = 0; x < w; x++) {
                    /* r259 (03-1): con sh=24 y un byte >=128 el
                     * desplazamiento en int ya desbordaba con signo
                     * (y un ioff extremo desbordaba la suma), aunque
                     * el indice final solo se recorta a la paleta.
                     * En 64 bits el recorte es el mismo sin UB. */
                    int64_t i = ((int64_t)s[x] << sh) + ioff; uint32_t c = npal ? pal[i < 0 ? 0 : i >= npal ? npal - 1 : (int)i] : 0xff000000u | s[x] * 0x10101u;
                    memcpy(d + 4 * x, &c, 4);
                }
                break; }
        }
    }
    free(swapped);
    return dst;
}

// ---------- Textures ----------
static MTLSamplerAddressMode wrap_of(GLint w) {
    /* r194 (02-3): 0x8743 (GL_MIRROR_CLAMP_TO_EDGE, core) se
     * rechazaba y 0x8742 (EXT mirror-clamp) se aceptaba pero se
     * servia como Repeat en silencio; Metal tiene el modo. */
    switch (w) { case GL_CLAMP_TO_EDGE: case GL_CLAMP: return MTLSamplerAddressModeClampToEdge; case GL_MIRRORED_REPEAT: return MTLSamplerAddressModeMirrorRepeat;
                 case 0x8742: case 0x8743: return MTLSamplerAddressModeMirrorClampToEdge;
                 case GL_CLAMP_TO_BORDER: return MTLSamplerAddressModeClampToBorderColor; default: return MTLSamplerAddressModeRepeat; }
}
static void tex_init_params(tex_t *t, GLenum target) {
    t->target = target; t->sp = SAMP_P0; t->maxlv = 1000; t->smp_dirty = 1; t->fmt = -1;
    for (int c = 0; c < 4; c++) t->swz[c] = GL_RED + c;
}
static int tex_faces(const tex_t *t) { return t->target == GL_TEXTURE_CUBE_MAP ? 6 : 1; }
// The swizzle a texture is made with: its format's own (only where Metal's reading differs from GL's), then GL_TEXTURE_SWIZZLE_R..A over it
static MTLTextureSwizzleChannels tex_swz(const tex_t *t) {
    MTLTextureSwizzleChannels f = g_fmt[t->fmt].swz, o;
    const MTLTextureSwizzle src[4] = {f.red, f.green, f.blue, f.alpha};
    MTLTextureSwizzle out[4];
    for (int c = 0; c < 4; c++) { GLint p = t->swz[c]; out[c] = p >= GL_RED && p <= GL_ALPHA ? src[p - GL_RED] : p == GL_ONE ? MTLTextureSwizzleOne : MTLTextureSwizzleZero; }
    o.red = out[0]; o.green = out[1]; o.blue = out[2]; o.alpha = out[3];
    return o;
}
/* r240 (03-10): el borde a medida se aproximaba mirando solo R y A
 * con umbral 0.5: (0.6,0,0,0.6) salia blanco opaco, el mas lejano
 * de los tres colores de Metal (distancias 0.85/0.72/1.52). El mas
 * cercano euclideo en los cuatro canales, como nvn_border.h, en
 * double sin desbordar (termino |c|^2 - 2 B.c). Sin twin: GL no
 * tiene la correccion en shader de NVN, queda el RED de r195. */
static int fin_fl(float x);   /* r240 (03-10): definida abajo, junto a fin_f */
static float gl_border_nearest(const float B[4]) {
    static const float cols[3][4] = {{0, 0, 0, 0}, {0, 0, 0, 1}, {1, 1, 1, 1}};
    for (int c = 0; c < 4; c++) if (!fin_fl(B[c])) return 0;   /* NaN/inf: transparente, como nvn_border sin twin */
    int bn = 0; double mejor = 0;
    for (int c = 0; c < 3; c++) { double d = 0;
        for (int ch = 0; ch < 4; ch++) d += (double)cols[c][ch] * cols[c][ch] - 2.0 * B[ch] * cols[c][ch];
        if (!c || d < mejor) { mejor = d; bn = c; } }
    return (float)bn;
}
// The Metal sampler for parameters p sampling texture t: sampler states are shared, one per distinct set (the texture's level count and target are part of it)
static id<MTLSamplerState> samp_state(const samp_p *p, const tex_t *t) {
    typedef struct { GLint minf, magf, ws, wt, wr, cmp; float lo, hi, aniso, b, bias; } skey;
    static struct { skey k; __strong id<MTLSamplerState> s; uint64_t use; } cache[256]; static int n; static uint64_t tick;   /* r256 (03-3): sello de uso para evictar el menos usado, no round-robin */
    static int last = -1;   /* r153 (02-2): ultimo acierto, como pso_get r152 (02-4) */
    int t_levels = t->levels;   /* r184 (02-6): t->levels releido en mips y en top, por sampler pedido */
    int mips = t_levels > 1;
    float top = mips ? (float)umin((uint32_t)t->maxlv, (uint32_t)t_levels - 1) : 0;
    skey k = {p->minf, p->magf, p->ws, p->wt, t->target == GL_TEXTURE_CUBE_MAP ? GL_CLAMP_TO_EDGE : p->wr, p->cmode ? p->cfunc : 0,
              mips ? fmaxf(0, fminf(top, p->minlod)) : 0, mips ? fmaxf(0, fminf(top, p->maxlod)) : 0,
              /* r203 (03-5): aniso crudo en la clave: NaN con payloads
               * distintos (y valores que redondean igual) ocupaban la
               * cache y expulsaban conjuntos utiles, con el mismo
               * descriptor. La clave lleva el valor ya aplicado. */
              (float)lroundf(fmaxf(1, fminf(16, p->aniso))),
              gl_border_nearest(p->border),   /* r240 (03-10) */ fmaxf(-15, fminf(15, p->lodbias))};   // GL clamps the bias to GL_MAX_TEXTURE_LOD_BIAS
    /* r196 (02-10): MIN_LOD mayor que MAX_LOD llegaba crudo a
     * lodMinClamp/lodMaxClamp de Metal (VK ya acota hi>=lo);
     * el rango invertido se sirve en el nivel minimo. */
    if (k.hi < k.lo) { RED1("GL_TEXTURE_MIN_LOD %g past GL_TEXTURE_MAX_LOD %g: sampled at the minimum level", (double)p->minlod, (double)p->maxlod); k.hi = k.lo; }
    if (last >= 0 && last < n && !memcmp(&cache[last].k, &k, sizeof k)) { cache[last].use = ++tick; return cache[last].s; }   /* r256 (03-3) */
    for (int i = 0; i < n; i++) if (!memcmp(&cache[i].k, &k, sizeof k)) { last = i; cache[i].use = ++tick; return cache[i].s; }   /* r256 (03-3) */
    MTLSamplerDescriptor *d = [MTLSamplerDescriptor new];
    d.supportArgumentBuffers = YES;
    d.magFilter = k.magf == GL_NEAREST ? MTLSamplerMinMagFilterNearest : MTLSamplerMinMagFilterLinear;
    GLint minf = k.minf;   /* r172 (02-2): k.minf comparado cinco veces entre minFilter y mipFilter */
    d.minFilter = minf == GL_NEAREST || minf == GL_NEAREST_MIPMAP_NEAREST || minf == GL_NEAREST_MIPMAP_LINEAR ? MTLSamplerMinMagFilterNearest : MTLSamplerMinMagFilterLinear;
    // a texture of one level samples level 0 whatever its minifying filter (GL would call it incomplete with a mipmap filter and sample black)
    d.mipFilter = !mips || minf == GL_NEAREST || minf == GL_LINEAR ? MTLSamplerMipFilterNotMipmapped :
                  minf == GL_NEAREST_MIPMAP_NEAREST || minf == GL_LINEAR_MIPMAP_NEAREST ? MTLSamplerMipFilterNearest : MTLSamplerMipFilterLinear;
    d.lodMinClamp = k.lo; d.lodMaxClamp = k.hi;   // GL_TEXTURE_MIN_LOD / MAX_LOD within the levels the texture has
    d.sAddressMode = wrap_of(k.ws); d.tAddressMode = wrap_of(k.wt); d.rAddressMode = wrap_of(k.wr);
    /* r195 (02-1): un borde GL a medida (p. ej. rojo opaco)
     * se aproximaba a uno de los tres de Metal en silencio,
     * mirando solo R y A: (1,0,0,1) salia blanco opaco. Metal
     * no tiene mas; que quede dicho una vez (cache miss). */
    { const float *bc = p->border;
      int std_border = (bc[0] == 0 && bc[1] == 0 && bc[2] == 0 && (bc[3] == 0 || bc[3] == 1)) || (bc[0] == 1 && bc[1] == 1 && bc[2] == 1 && bc[3] == 1);
      if (!std_border) RED1("GL_TEXTURE_BORDER_COLOR (%g, %g, %g, %g): Metal has only transparent/opaque black and opaque white, approximated", (double)bc[0], (double)bc[1], (double)bc[2], (double)bc[3]); }
    d.borderColor = k.b == 2.f ? MTLSamplerBorderColorOpaqueWhite : k.b == 1.f ? MTLSamplerBorderColorOpaqueBlack : MTLSamplerBorderColorTransparentBlack;
    d.maxAnisotropy = (NSUInteger)k.aniso;   /* r194 (02-10); r203 (03-5): ya redondeado/acotado en la clave */
    d.lodBias = k.bias;   // added to the level of detail a sample computes, as GL adds the texture's (Metal 4: macOS and iOS 26, the host's minimum)
    if (k.cmp) d.compareFunction = (MTLCompareFunction)(k.cmp - GL_NEVER);
    id<MTLSamplerState> s = [g_dev newSamplerStateWithDescriptor:d];
    /* r230 (02-3): el nil se cacheaba como conjunto valido y el
     * sampler moria en silencio para el proceso; sin cachear, el
     * siguiente draw reintenta (tex_sampler ve t->smp nil). */
    if (!s) { RED1("cannot make a sampler state; retrying on next draw"); return nil; }
    /* r152 (02-1): llena la cache, el conjunto 257 en adelante no
     * se guardaba y se recreaba en cada draw que lo usara (con
     * sampler object, tex_sampler llama aqui por draw), como el
     * clear_quad de r151 (02-3). Rotacion round-robin: con mas
     * conjuntos vivos que huecos, al volver uno expulsado se
     * recrea una vez, no en cada uso. */
    /* r256 (03-3): la rotacion round-robin expulsaba el conjunto
     * caliente si un barrido de conjuntos frios pasaba por su
     * ranura (y al volver se recreaba, y el siguiente barrido lo
     * volvia a expulsar). Fuera el menos usado recientemente:
     * el barrido frio se expulsa a si mismo. */
    if (n < 256) { cache[n].k = k; cache[n].s = s; cache[n].use = ++tick; last = n; n++; }
    else { RED1("more than 256 distinct sampler parameter sets"); int v = 0; for (int i = 1; i < 256; i++) if (cache[i].use < cache[v].use) v = i;
           cache[v].k = k; cache[v].s = s; cache[v].use = ++tick; last = v; }
    return s;
}
// The Metal sampler a draw uses for texture t on a unit: the bound sampler object's parameters when there is one, else the texture's own (kept on the texture until they change)
static id<MTLSamplerState> tex_sampler(tex_t *t, so_t *so) {
    if (so) return samp_state(&so->sp, t);
    if (t->smp_dirty || !t->smp) { t->smp = samp_state(&t->sp, t); t->smp_dirty = 0; }
    return t->smp;
}
static void lv_free(level_t *l) { free(l->data); memset(l, 0, sizeof *l); }
static void tex_drop(tex_t *t) { for (int f = 0; f < 6; f++) for (int l = 0; l < MAXLV; l++) lv_free(&t->pend[f][l]); t->tex = t->linear_rt = nil; t->made = 0; t->defined = 0; t->levels = 0; t->gen++; }
static void texture_buffer_attach(tex_t *t, buf_t *b) {
    if (b != t->buffer) {
        if (b) b->refs++;
        buf_release(t->buffer);
        t->buffer = b;
    }
    t->tex = nil;
}
static void tex_free(tex_t *t) { texture_buffer_attach(t, NULL); tex_drop(t); t->smp = nil; free(t); }
static void tex_release(tex_t *t) { if (t && --t->refs == 0) tex_free(t); }
static void rb_free(rb_t *r) { r->tex = r->linear_rt = nil; free(r); }
static void rb_release(rb_t *r) { if (r && --r->refs == 0) rb_free(r); }
static void att_set(att_t *slot, att_t a) {
    int a_kind = a.kind, slot_kind = slot->kind;   /* r184 (02-10): kind de entrante y saliente releido en cada rama, por attachment soltado */
    if (a_kind == 1 && a.tex) a.tex->refs++;
    else if (a_kind == 2 && a.rb) a.rb->refs++;
    if (slot_kind == 1) tex_release(slot->tex);
    else if (slot_kind == 2) rb_release(slot->rb);
    *slot = a;
}
static void fb_release_attachments(fb_t *f) {
    if (!f) return;
    att_t none = {0};
    for (int i = 0; i < NGL_COLORS; i++) att_set(&f->col[i], none);
    att_set(&f->depth, none);
    att_set(&f->stencil, none);
}
/* r60: GL_MAX_SAMPLES se anunciaba 8 fijo y el renderbuffer multisample
 * nacía con 1 muestra; ahora el máximo es el del device (cap 8, como VK)
 * y el renderbuffer nace multisample de verdad. */
static int gl_max_samples(void) {
    /* r183 (02-6): dev_init (pthread_once) y hasta tres
     * supportsTextureSampleCount por consulta, y rb_storage lo pedia
     * dos veces seguidas; el device no cambia en el proceso. */
    static int cached;
    if (cached) return cached;
    dev_init();
    int result = 1;   /* publicar al final: un 1 intermedio lo leeria otro hilo como el maximo real */
    for (int s = 8; s > 1; s /= 2) if ([g_dev supportsTextureSampleCount:(NSUInteger)s]) { result = s; break; }
    cached = result;
    return result;
}
static NSUInteger texture_buffer_limit(void) {
    NSUInteger limit = g_dev.maxBufferLength / 16;
    return limit < (1u << 28) ? limit : (1u << 28);
}
static id<MTLTexture> texture_buffer_view(id<MTLBuffer> b, MTLPixelFormat pf, size_t width, size_t elem, size_t off) {
    NSUInteger alignment = [g_dev minimumTextureBufferAlignmentForPixelFormat:pf];
    if (!alignment) alignment = 16;   /* r156 (02-5): division por cero si el device diera 0 */
    size_t pitch = (width * elem + alignment - 1) / alignment * alignment;
    NSUInteger blen = b.length;   /* r169 (02-3): b.length pedido dos veces en la cota y otra en el RED */
    if (off % alignment || off > blen || pitch > blen - off) { RED1("buffer texture: offset %zu + %zu bytes of aligned storage, has %zu", off, pitch, (size_t)blen); return nil; }
    MTLTextureDescriptor *d = [MTLTextureDescriptor textureBufferDescriptorWithPixelFormat:pf width:width resourceOptions:b.resourceOptions usage:MTLTextureUsageShaderRead];
    return [b newTextureWithDescriptor:d offset:off bytesPerRow:pitch];
}
static id<MTLTexture> texture_buffer(tex_t *t) {
    buf_t *b = t ? t->buffer : NULL;
    if (b && b->mb) {
        const fmt_t *f = &g_fmt[t->fmt];
        uint64_t t_off = t->buf_off, t_size = t->buf_size;   /* r184 (02-7): buf_off/buf_size y f->bytes releidos en rango, ancho y vista */
        uint64_t avail = t_off < b->size ? b->size - t_off : 0;   /* r64: el rango de glTexBufferRange */
        if (t_size && t_size < avail) avail = t_size;
        size_t f_bytes = (size_t)f->bytes;
        size_t width = (size_t)(avail / f_bytes), limit = texture_buffer_limit();
        if (width > limit) width = limit;
        if (width) {
            // A storage replacement or a size change needs a new view. Already encoded draws keep the old one.
            id<MTLTexture> tex = t->tex; id<MTLBuffer> mb = b->mb;   /* r169 (02-4): t->tex leido en cada comprobacion y al devolver; b->mb dos veces */
            if (!tex || tex.buffer != mb || tex.width != width || tex.bufferOffset != t_off) {   /* r184 (02-7) */
                tex = texture_buffer_view(mb, f->pf, width, f_bytes, (size_t)t_off);
                t->tex = tex;
            }
            if (tex) { b->use = g_serial; return tex; }
        }
    }
    if (!g_tbuf0) {
        NSUInteger align = [g_dev minimumTextureBufferAlignmentForPixelFormat:MTLPixelFormatRGBA32Float];
        if (!align) align = 16;   /* r156 (02-5) */
        id<MTLBuffer> black = [g_dev newBufferWithLength:(16 + align - 1) / align * align options:MTLResourceStorageModeShared];
        /* r156 (02-5): black nil (OOM) -> memset(NULL,0,0) y
         * ((float *)NULL)[3]=1 tumbaba el host; sin placeholder
         * el llamante cae a g_tex0. */
        if (black) {
            void *black_contents = black.contents;   /* r184 (02-7): contents pedido dos veces al crear el placeholder */
            memset(black_contents, 0, black.length);
            ((float *)black_contents)[3] = 1;
            g_tbuf0 = texture_buffer_view(black, MTLPixelFormatRGBA32Float, 1, 16, 0);
        }
    }
    return g_tbuf0;
}
static void tex_write(tex_t *t, int face, int lv, uint32_t x, uint32_t y, uint32_t z, uint32_t w, uint32_t h, const void *data, size_t pitch);
// Make the Metal texture from the levels given so far: as many levels as are given in a row from level 0 (and fit the size), or as glTexStorage said. rt: made for a framebuffer attachment
static int tex_make(tex_t *t, int rt) {
    if (t->made) return t->tex != nil;
    /* r182 (02-4): t->w/h/d/target y faces==6/m->kind releidos en
     * guarda, niveles, descriptor, subidas y logs; locales una vez. */
    uint32_t tw = t->w, th = t->h, td_ = t->d; GLenum target = t->target;
    if (t->fmt < 0 || !tw || !th) return 0;
    int faces = tex_faces(t), lv = 0, vol = target == GL_TEXTURE_3D, arr = target == GL_TEXTURE_2D_ARRAY, cube = faces == 6;
    if ((arr || vol) && !td_) return 0;
    uint32_t full = 1; for (uint32_t m = umax(umax(tw, th), vol ? td_ : 1); m > 1; m >>= 1) full++;
    if (t->slevels) lv = (int)umin(umin((uint32_t)t->slevels, full), MAXLV);
    else {
        while (lv < MAXLV && lv < (int)full && (t->defined >> lv & 1)) {
            level_t *p = &t->pend[0][lv];
            uint32_t lw = umax(1, tw >> lv), lh = umax(1, (cube ? tw : th) >> lv);
            uint32_t ld = arr ? td_ : vol ? umax(1, td_ >> lv) : 1;
            if (p->w != lw || p->h != lh || (p->d && p->d != ld)) break;
            lv++;
        }
        if (!lv) lv = 1;
    }
    const fmt_t *m = &g_fmt[t->fmt]; int mkind = m->kind;   /* r182 (02-4) */
    @autoreleasepool {
        MTLTextureDescriptor *td = [MTLTextureDescriptor new];
        td.textureType = cube ? MTLTextureTypeCube : vol ? MTLTextureType3D : arr ? MTLTextureType2DArray : MTLTextureType2D;
        td.pixelFormat = m->pf; td.width = tw; td.height = cube ? tw : th;
        if (vol) td.depth = umax(1, td_); else if (arr) td.arrayLength = umax(1, td_);
        td.mipmapLevelCount = lv;
        MTLTextureSwizzleChannels sw = tex_swz(t);
        int swz = sw.red != MTLTextureSwizzleRed || sw.green != MTLTextureSwizzleGreen || sw.blue != MTLTextureSwizzleBlue || sw.alpha != MTLTextureSwizzleAlpha;
        int data = 0; for (int f = 0; f < faces; f++) for (int l = 0; l < lv; l++) data |= t->pend[f][l].data != NULL;
        td.usage = MTLTextureUsageShaderRead | (mkind != K_BLOCK && !swz ? MTLTextureUsageRenderTarget : 0);
        // a render target (first made as an attachment, with no data given): private, so Metal can compress it, and its uploads are blits (tex_write). Textures the CPU fills stay
        // shared: the movie planes, made with no data and filled by glTexSubImage2D every frame, are written in place once the GPU is done with them
        td.storageMode = mkind == K_DEPTH || mkind == K_DS || (rt && !data) ? MTLStorageModePrivate : MTLStorageModeShared;
        if (swz) td.swizzle = sw;
        if (swz && rt) RED1("texture %ux%u %s with a swizzle is a framebuffer attachment (Metal renders into no swizzled texture)", tw, th, m->name);
        t->linear_rt = nil; t->tex = [g_dev newTextureWithDescriptor:td];
        if (!t->tex) { GLOG("[RED] texture %ux%u %s (%d levels) could not be made", tw, th, m->name, lv); t->made = 1; return 0; }
        // The levels given so far go in through tex_write: a CPU write into a shared texture, a blit into a private one. Depth textures are always private, and a
        // glTexImage2D(GL_DEPTH_COMPONENT, ..., pixels) level was once freed here unwritten (only shared textures were filled). No command buffer has the new texture yet
        t->use = 0;
        for (int f = 0; f < faces; f++) for (int l = 0; l < lv; l++) {
            level_t *p = &t->pend[f][l];
            if (p->data) {
                size_t layer = p->pitch * fmt_rows(t->fmt, p->h);
                uint32_t slices = arr ? td_ : vol ? umax(1, td_ >> l) : 1;
                if (p->d && p->d < slices) slices = p->d;
                for (uint32_t k = 0; k < slices; k++)
                    tex_write(t, arr ? (int)k : f, l, 0, 0, vol ? k : 0, p->w, p->h, (uint8_t *)p->data + k * layer, p->pitch);
            }
        }
    }
    for (int f = 0; f < 6; f++) for (int l = 0; l < MAXLV; l++) lv_free(&t->pend[f][l]);
    t->levels = lv; t->made = 1; t->smp_dirty = 1;
    OLOG("texture %ux%u %s, %d levels%s", tw, th, m->name, lv, cube ? ", cube" : "");
    return 1;
}
void *dm_gl_retain_texture_2d(uint32_t name) {
    gl_enter();
    tex_t *t = tex_of(name);
    id<MTLTexture> texture = t && t->target == GL_TEXTURE_2D && tex_make(t, 0) ? t->tex : nil;
    gl_leave();
    return (__bridge_retained void *)texture;
}
// Write one level's (or a part's) bytes into a made texture, in command order: a CPU write when no command buffer that may still read it is pending,
// else a blit from transient memory (in this frame's command buffer, after ending its render pass, when this frame used it; in a command buffer of its own otherwise).
// face: the cube face or array layer; z: the slice of a 3D texture
static void tex_write(tex_t *t, int face, int lv, uint32_t x, uint32_t y, uint32_t z, uint32_t w, uint32_t h, const void *data, size_t pitch) {
    g_n_up++;
    size_t rows = fmt_rows(t->fmt, h);
    /* r182 (02-7): pitch * rows calculado tres veces y t->tex pedido
     * en guarda, replaceRegion y destino del blit, por subida. */
    size_t bytes = pitch * rows; id<MTLTexture> tex = t->tex;
    if (t->use <= atomic_load(&g_done) && tex.storageMode == MTLStorageModeShared) {
        [tex replaceRegion:MTLRegionMake3D(x, y, z, w, h, 1) mipmapLevel:lv slice:face withBytes:data bytesPerRow:pitch bytesPerImage:t->target == GL_TEXTURE_3D ? bytes : 0];
        return;
    }
    size_t off; id<MTLBuffer> st = arena_alloc(bytes, &off);
    memcpy((uint8_t *)st.contents + off, data, bytes);
    id<MTLCommandBuffer> cb;
    if (t->use >= g_serial) { pass_end(); cb = cb_get(); }
    else { cb = [g_q commandBuffer]; cb.label = @"gl upload"; }
    id<MTLBlitCommandEncoder> b = [cb blitCommandEncoder];
    /* r244 (02-1): cb/encoder nil (sin device/OOM) codificaba
     * sobre nil y la subida se daba por hecha en silencio. */
    if (!cb || !b) { RED1("texture upload dropped: no Metal command buffer or blit encoder"); return; }
    [b copyFromBuffer:st sourceOffset:off sourceBytesPerRow:pitch sourceBytesPerImage:bytes sourceSize:MTLSizeMake(w, h, 1) toTexture:tex   /* r182 (02-7) */
       destinationSlice:face destinationLevel:lv destinationOrigin:MTLOriginMake(x, y, z)];
    [b endEncoding]; g_n_blit++;
    if (cb != g_cb) { dm_gfx_enter(); cb_commit_one(cb); dm_gfx_leave(); }   // no GPU work goes out while the app is in the background (dm_gfx_suspend)
}
static int tex_image_cube_face(GLenum target) { return target >= GL_TEXTURE_CUBE_MAP_POSITIVE_X && target <= GL_TEXTURE_CUBE_MAP_NEGATIVE_Z; }
static tex_t *tex_image_bound(GLenum target) {
    return target == GL_TEXTURE_2D || target == GL_TEXTURE_2D_ARRAY || target == GL_TEXTURE_3D || tex_image_cube_face(target) ? bound_tex(target) : NULL;
}
// glTexImage2D / glTexImage3D / glCompressedTexImage2D / glCompressedTexImage3D: the level's bytes, converted
static void tex_image(tex_t *t, GLenum target, GLint level, GLint ifmt, int f, uint32_t w, uint32_t h, uint32_t depth, void *conv, size_t pitch) {
    int face = tex_image_cube_face(target) ? (int)(target - GL_TEXTURE_CUBE_MAP_POSITIVE_X) : 0;
    if (!t || level < 0 || level >= MAXLV) { RED1("glTexImage target %#x level %d with no texture bound", target, level); free(conv); return; }
    int target_is_3d = target == GL_TEXTURE_3D;   /* r185 (02-8): target == GL_TEXTURE_3D en d0, al fijar t->d y por slice al escribir */
    uint32_t w0 = level ? w << level : w, h0 = level ? h << level : h, d0 = target_is_3d && level ? depth << level : depth;
    if (level == 0 && (t->fmt != f || t->w != w || t->h != h || t->d != depth) && (t->made || t->defined)) tex_drop(t);   // level 0 respecified: a new texture
    if (!t->made && !t->defined) { t->fmt = f; t->w = level ? umax(w0, 1) : w; t->h = level ? umax(h0, 1) : h; t->d = target_is_3d && level ? umax(d0, 1) : depth; }
    if (t->fmt != f) { RED1("texture level %d in format %s, its level 0 in %s", level, g_fmt[f].name, g_fmt[t->fmt].name); free(conv); return; }
    if (!level) t->ifmt = ifmt;
    if (t->made && level < t->levels && t->tex) {
        if (conv) for (uint32_t k = 0; k < depth; k++)
            tex_write(t, target == GL_TEXTURE_2D_ARRAY ? (int)k : face, level, 0, 0, target_is_3d ? k : 0, w, h, (uint8_t *)conv + k * pitch * fmt_rows(f, h), pitch);
        free(conv); return;
    }
    if (t->made) { RED1("texture level %d given after the texture was made with %d levels: ignored", level, t->levels); free(conv); return; }
    level_t *l = &t->pend[face][level]; lv_free(l);
    *l = (level_t){conv, pitch, pitch * fmt_rows(f, h) * depth, w, h, depth};
    int faces = t->target == GL_TEXTURE_CUBE_MAP ? 6 : 1, all = 1;
    for (int k = 0; k < faces; k++) all &= faces == 1 || t->pend[k][level].data != NULL || (level == 0 && !conv);
    if (all) t->defined |= 1 << level;
}

// ---------- Render passes ----------
// The pass being encoded: framebuffer name, its attachments' generation (a changed attachment ends the pass), clears waiting for the pass to begin
static struct { GLuint fb; uint64_t gen; int open, visibility; uint32_t w, h, samples; MTLPixelFormat cpf[NGL_COLORS], dpf, spf; } P;   /* r60: samples del pass */
static struct { int bits; uint8_t colors; double c[NGL_COLORS][4]; double d;   /* r64: double guarda exacto un clear uiv/iv de 32 bits; float lo redondeaba */ int s; GLuint fb; } g_pend_clear;
static struct { void *pso; void *dss; int cull, wind, fill, clip, vp[4], sc[4], sref[2];   /* r62: clip */ float pf, pu, pcl, dn, df, blend_c[4]; } E;   /* r190 (02-9): pcl en la dedup */   // encoder state set so far (NULL / -1 = unset)

// One visibility result per render pass. Queries sharing the pass retain the same sample count and combine their passes after completion.
typedef struct {
    GLenum target; int deleted; uint64_t serial, result; GLuint name;   /* r65: CURRENT_QUERY */
    __strong NSMutableArray<id<MTLBuffer>> *passes;
    __strong id<MTLCommandBuffer> timestamp;
} gl_query_t;
NAMES(gl_query_t, g_queries, g_nqueries, g_capqueries)
static gl_query_t *g_active_query[3];
static id<MTLBuffer> query_buffer(void) {
    if (!g_active_query[0] && !g_active_query[1] && !g_active_query[2]) return nil;
    id<MTLBuffer> b = [g_dev newBufferWithLength:sizeof(uint64_t) options:MTLResourceStorageModeShared];
    /* r156 (02-6): die por OOM de 8 bytes cuando pass_begin ya
     * tolera nil (P.visibility=0, sin contar este pass). */
    if (!b) { RED1("cannot allocate a visibility result; this pass does not count"); return nil; }
    *(uint64_t *)b.contents = 0;
    for (int i = 0; i < 3; i++) { gl_query_t *q = g_active_query[i]; if (q) {   /* r185 (02-9): g_active_query[i] en guarda, passes y serial por query activa */
        [q->passes addObject:b];
        q->serial = g_serial;
    } }
    return b;
}

static void query_count(int enabled) {
    if (P.visibility) [g_enc setVisibilityResultMode:enabled ? MTLVisibilityResultModeCounting : MTLVisibilityResultModeDisabled offset:0];
}

static id<MTLTexture> att_tex(const att_t *a, uint64_t *gen) {
    int a_kind = a->kind;   /* r185 (02-9): a->kind en las dos ramas por attachment (residual de r184 02-10 en att_set) */
    if (a_kind == 1) { tex_t *t = a->tex; if (!t) return nil; if (!t->made) tex_make(t, 1); *gen += t->gen; t->use = g_serial; return t->tex; }
    if (a_kind == 2) { rb_t *r = a->rb; if (!r) return nil; *gen += r->gen; return r->tex; }
    return nil;
}
// Sampling keeps the texture's sRGB format. Framebuffer writes and destination blending use
// that format only while GL_FRAMEBUFFER_SRGB is enabled; otherwise the same bytes are linear.
static id<MTLTexture> color_attachment(const att_t *a, id<MTLTexture> image) {
    if (S.srgb || image.pixelFormat != MTLPixelFormatRGBA8Unorm_sRGB) return image;
    int a_kind = a->kind;   /* r185 (02-9) */
    tex_t *t = a_kind == 1 ? a->tex : NULL;
    rb_t *r = a_kind == 2 ? a->rb : NULL;
    id<MTLTexture> view = t ? t->linear_rt : r ? r->linear_rt : nil;
    if (!view) {
        view = [image newTextureViewWithPixelFormat:MTLPixelFormatRGBA8Unorm];
        /* r156 (02-10): idem, degradar a la imagen sRGB. */
        if (!view) { RED1("cannot make the linear view of an sRGB colour attachment"); return image; }
        if (t) t->linear_rt = view; else if (r) r->linear_rt = view;
    }
    return view;
}
static uint64_t fb_gen(GLuint fb) {
    fb_t *f = fb_of(fb); if (!f) return 0;
    uint64_t g = f->gen;
    for (int i = 0; i < NGL_COLORS; i++) if (f->draw[i]) att_tex(&f->col[f->draw[i] - 1], &g);
    att_tex(&f->depth, &g); att_tex(&f->stencil, &g);
    return g;
}
/* r44: nivel/cara guardados al attach se usaban luego en shifts y descriptores Metal sin revalidar
 * contra la textura real (que puede definirse después del attach, o con menos niveles/capas). */
static int att_tex_ok(id<MTLTexture> t, int level, int face) {
    if (!t || level < 0 || (NSUInteger)level >= t.mipmapLevelCount || face < 0) return 0;
    NSUInteger slices = t.textureType == MTLTextureType3D ? umax(1, (uint32_t)t.depth >> level) : t.arrayLength;
    return (NSUInteger)face < slices;
}
// The size of a framebuffer (its first attachment's level), 0 when it has none
static void fb_size(GLuint fb, uint32_t *w, uint32_t *h) {
    *w = *h = 0;
    if (!fb) { *w = g_win.w; *h = g_win.h; return; }
    fb_t *f = fb_of(fb); if (!f) return;
    const att_t *a = f->depth.kind ? &f->depth : &f->stencil;
    for (int i = 0; i < NGL_COLORS; i++) if (f->col[i].kind) { a = &f->col[i]; break; }
    uint64_t g = 0;
    int level = a->level;   /* r170 (02-4): a->level leido al validar y en los dos shifts */
    id<MTLTexture> t = att_tex(a, &g); if (att_tex_ok(t, level, a->face)) { *w = umax(1, (uint32_t)t.width >> level); *h = umax(1, (uint32_t)t.height >> level); }
}
static void pass_end(void) {
    if (g_enc) { [g_enc endEncoding]; g_enc = nil; }
    P.open = P.visibility = 0;
}
static void enc_reset(void) { memset(&E, 0, sizeof E); E.cull = E.wind = E.fill = E.clip = E.sref[0] = E.sref[1] = -1;   /* r62 */ E.vp[2] = E.sc[2] = -1; E.pf = E.pu = E.pcl = E.dn = E.df = E.blend_c[0] = NAN;   /* r190 (02-9) */ }
// A partial clear can bind one draw buffer at output 0 for the clear shader.
// Ordinary draws use the framebuffer's full draw table (only == -1).
static void pass_begin(int only) {
    @autoreleasepool {
        id<MTLCommandBuffer> cb = cb_get();
        MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
        id<MTLTexture> d = nil, s = nil; int dl = 0, sl = 0, df = 0, sf = 0;   /* r45: cara/capa guardada */
        MTLPixelFormat dpf0 = MTLPixelFormatInvalid, spf0 = MTLPixelFormatInvalid;   /* r166 (02-10) */
        uint64_t gen = 0;
        GLuint sfb = S.fb;   /* r183 (02-7): S.fb releido en fb_of, la rama de ventana, el clear pendiente, el bucle de color, el RED y P.fb, por pass */
        fb_t *f = fb_of(sfb);
        if (!sfb) {
            if (!g_win.made) { int w, h; dm_vi_layer_size(&w, &h); win_make(w > 0 ? w : 1280, h > 0 ? h : 720); }
            d = s = g_win.ds; dpf0 = spf0 = d ? d.pixelFormat : MTLPixelFormatInvalid;   /* r166 (02-10) */
        } else {
            if (f) {
                d = att_tex(&f->depth, &gen); s = att_tex(&f->stencil, &gen);
                dl = f->depth.level; sl = f->stencil.level; df = f->depth.face; sf = f->stencil.face;
                gen += f->gen;
            }
            dpf0 = d ? d.pixelFormat : MTLPixelFormatInvalid;   /* r166 (02-10): pixelFormat pedido por chequeo y al cruzar depth/stencil */
            spf0 = s ? s.pixelFormat : MTLPixelFormatInvalid;
            if (d && dpf0 != MTLPixelFormatDepth32Float && dpf0 != MTLPixelFormatDepth16Unorm && dpf0 != MTLPixelFormatDepth32Float_Stencil8) d = nil;
            if (s && spf0 != MTLPixelFormatDepth32Float_Stencil8 && spf0 != MTLPixelFormatStencil8) s = nil;
            if (d && !att_tex_ok(d, dl, f->depth.face)) d = nil;   /* r44 */
            if (s && !att_tex_ok(s, sl, f->stencil.face)) s = nil;
            // a depth / stencil texture attached as GL's depth attachment alone (or stencil alone) is both of Metal's: its pixel format has both, and the pipelines say so
            if (d && !s && dpf0 == MTLPixelFormatDepth32Float_Stencil8) { s = d; sl = dl; sf = df; spf0 = dpf0; }
            else if (s && !d && spf0 == MTLPixelFormatDepth32Float_Stencil8) { d = s; dl = sl; df = sf; dpf0 = spf0; }
        }
        int pc = g_pend_clear.fb == sfb ? g_pend_clear.bits : 0;   /* r183 (02-7) */
        id<MTLTexture> first = nil; int first_lv = 0; NSUInteger first_sc = 0;   /* r166 (02-10): first.sampleCount por attachment y para P.samples */
        memset(P.cpf, 0, sizeof P.cpf);
        for (int i = 0; i < NGL_COLORS; i++) {
            if (only >= 0 && only != i) continue;
            const att_t *att = f && f->draw[i] ? &f->col[f->draw[i] - 1] : NULL;
            id<MTLTexture> c = att ? color_attachment(att, att_tex(att, &gen)) : !sfb && !i && S.default_draw ? win_color_attachment() : nil;   /* r183 (02-7) */
            if (!c) continue;
            int loc = only < 0 ? i : 0, cl = att ? att->level : 0, cs = att ? att->face : 0;
            if (att && !att_tex_ok(c, cl, cs)) continue;   /* r44: nivel/cara fuera de la textura real */
            /* r60: attachments con distinto sampleCount en un pass abortan
             * en la validación Metal (fb_check ya lo llama incompleto; el
             * guest que dibuja sin comprobar no debe tumbar el host). */
            NSUInteger csc = c.sampleCount;   /* r166 (02-10) */
            if (first && csc != first_sc) { RED1("framebuffer colour attachment %d has %lu samples, the first has %lu", i, (unsigned long)csc, (unsigned long)first_sc); continue; }
            MTLRenderPassColorAttachmentDescriptor *a = rp.colorAttachments[loc]; a.texture = c; a.level = cl; a.storeAction = MTLStoreActionStore;
            if (c.textureType == MTLTextureType3D) a.depthPlane = cs; else a.slice = cs;
            if ((pc & GL_COLOR_BUFFER_BIT) && (g_pend_clear.colors & (1u << i))) {
                const double *v = g_pend_clear.c[i]; a.loadAction = MTLLoadActionClear; a.clearColor = MTLClearColorMake(v[0], v[1], v[2], v[3]);
            }
            else a.loadAction = MTLLoadActionLoad;
            P.cpf[loc] = c.pixelFormat;
            if (!first) { first = c; first_lv = cl; first_sc = csc; }   /* r166 (02-10) */
        }
        /* r60: el sampleCount del pass manda en el PSO; depth/stencil que
         * no casan se caen con RED en vez de abortar al crear el encoder. */
        NSUInteger dsc = d ? d.sampleCount : 0, ssc = s ? s.sampleCount : 0;   /* r166 (02-10): sampleCount de depth/stencil tres veces */
        P.samples = (uint32_t)(first ? first_sc : d ? dsc : s ? ssc : 1);
        if (d && dsc != P.samples) { RED1("framebuffer depth has %lu samples, colour has %u", (unsigned long)dsc, P.samples); d = nil; }
        if (s && ssc != P.samples) { RED1("framebuffer stencil has %lu samples, colour has %u", (unsigned long)ssc, P.samples); s = nil; }
        if (d) {
            /* r45: la cara/capa guardada se validaba (r44) pero nunca se
             * aplicaba: un depth de capa 3 se renderizaba en la 0. */
            MTLRenderPassDepthAttachmentDescriptor *da = rp.depthAttachment;   /* r166 (02-10): descriptor pedido por propiedad */
            da.texture = d; da.level = dl; da.storeAction = MTLStoreActionStore;
            if (d.textureType == MTLTextureType3D) da.depthPlane = df; else da.slice = df;
            if (pc & GL_DEPTH_BUFFER_BIT) { da.loadAction = MTLLoadActionClear; da.clearDepth = g_pend_clear.d; }
            else da.loadAction = MTLLoadActionLoad;
        }
        if (s) {
            MTLRenderPassStencilAttachmentDescriptor *sa = rp.stencilAttachment;   /* r166 (02-10) */
            sa.texture = s; sa.level = sl; sa.storeAction = MTLStoreActionStore;
            if (s.textureType == MTLTextureType3D) sa.depthPlane = sf; else sa.slice = sf;   /* r45 */
            if (pc & GL_STENCIL_BUFFER_BIT) { sa.loadAction = MTLLoadActionClear; sa.clearStencil = g_pend_clear.s; }
            else sa.loadAction = MTLLoadActionLoad;
        }
        if (g_pend_clear.fb == sfb) { g_pend_clear.bits = 0; g_pend_clear.colors = 0; }   /* r183 (02-7) */
        if (!first && !d && !s) { RED1("framebuffer %u has no usable attachment", sfb); return; }
        id<MTLTexture> any = first ? first : d ? d : s; int lv = first ? first_lv : d ? dl : sl;
        P.w = umax(1, (uint32_t)any.width >> lv); P.h = umax(1, (uint32_t)any.height >> lv);
        if (!first) { rp.renderTargetWidth = P.w; rp.renderTargetHeight = P.h; }
        P.dpf = d ? dpf0 : MTLPixelFormatInvalid; P.spf = s ? spf0 : MTLPixelFormatInvalid;   /* r166 (02-10) */
        id<MTLBuffer> visibility = query_buffer();
        if (visibility) rp.visibilityResultBuffer = visibility;
        g_enc = [cb renderCommandEncoderWithDescriptor:rp];
        P.fb = sfb; P.gen = gen; P.open = 1; g_n_pass++;   /* r183 (02-7) */
        P.visibility = visibility != nil;
        query_count(1);
        enc_reset();
    }
}
// The encoder for the bound framebuffer (a new pass when the binding or an attachment changed)
static int pass_ensure(void) {
    if (P.open && P.fb == S.fb && (!S.fb || fb_gen(S.fb) == P.gen)) return 1;
    pass_end(); pass_begin(-1);
    return P.open;
}
// Clears no draw followed: a pass that only clears
static void clears_flush(void) {
    if (g_pend_clear.bits) { GLuint keep = S.fb; S.fb = g_pend_clear.fb; pass_end(); pass_begin(-1); pass_end(); S.fb = keep; }
}
// Detach a deleted texture (kind=1) or renderbuffer (kind=2) from a currently bound framebuffer,
// flushing any pending clear on that framebuffer and closing an open pass first.
static void fb_detach_obj(GLuint fb, int kind, const void *obj) {
    fb_t *f = fb_of(fb);
    if (!f || !obj) return;
    /* r182 (02-5): los attachments se barrian dos veces con la misma
     * comparacion kind+puntero (una para saber si habia hit y otra,
     * tras el flush/pass_end, para desenganchar); una pasada recoge
     * la mascara (colores en los bits bajos, depth/stencil encima) y
     * se desengancha solo lo marcado. El flush/pass_end no reengancha
     * attachments (eso solo lo hace el guest), asi que la mascara
     * sigue describiendo los mismos slots tras el flush. */
    unsigned hit = 0;
    for (int i = 0; i < NGL_COLORS; i++)
        if (f->col[i].kind == kind && (kind == 1 ? (const void *)f->col[i].tex : (const void *)f->col[i].rb) == obj) hit |= 1u << i;
    if (f->depth.kind == kind && (kind == 1 ? (const void *)f->depth.tex : (const void *)f->depth.rb) == obj) hit |= 1u << NGL_COLORS;
    if (f->stencil.kind == kind && (kind == 1 ? (const void *)f->stencil.tex : (const void *)f->stencil.rb) == obj) hit |= 2u << NGL_COLORS;
    if (!hit) return;
    if (g_pend_clear.bits && g_pend_clear.fb == fb) clears_flush();
    if (P.open && P.fb == fb) pass_end();
    att_t none = {0};
    for (int i = 0; i < NGL_COLORS; i++) if (hit >> i & 1) att_set(&f->col[i], none);
    if (hit & (1u << NGL_COLORS)) att_set(&f->depth, none);
    if (hit & (2u << NGL_COLORS)) att_set(&f->stencil, none);
    f->gen++;
}

// ---------- Pipelines ----------
static MTLVertexFormat vfmt_of(const vattr_t *a) {
    int asz = a->size;   /* r180 (02-3): a->size leido tres veces al acotar por atributo */
    int n = asz < 1 ? 1 : asz > 4 ? 4 : asz, no = a->norm;   /* r180 (02-3) */
    static const MTLVertexFormat fl[] = {MTLVertexFormatFloat, MTLVertexFormatFloat2, MTLVertexFormatFloat3, MTLVertexFormatFloat4},
        hf[] = {MTLVertexFormatHalf, MTLVertexFormatHalf2, MTLVertexFormatHalf3, MTLVertexFormatHalf4},
        ub[] = {MTLVertexFormatUChar, MTLVertexFormatUChar2, MTLVertexFormatUChar3, MTLVertexFormatUChar4},
        ubn[] = {MTLVertexFormatUCharNormalized, MTLVertexFormatUChar2Normalized, MTLVertexFormatUChar3Normalized, MTLVertexFormatUChar4Normalized},
        sb[] = {MTLVertexFormatChar, MTLVertexFormatChar2, MTLVertexFormatChar3, MTLVertexFormatChar4},
        sbn[] = {MTLVertexFormatCharNormalized, MTLVertexFormatChar2Normalized, MTLVertexFormatChar3Normalized, MTLVertexFormatChar4Normalized},
        us[] = {MTLVertexFormatUShort, MTLVertexFormatUShort2, MTLVertexFormatUShort3, MTLVertexFormatUShort4},
        usn[] = {MTLVertexFormatUShortNormalized, MTLVertexFormatUShort2Normalized, MTLVertexFormatUShort3Normalized, MTLVertexFormatUShort4Normalized},
        ss[] = {MTLVertexFormatShort, MTLVertexFormatShort2, MTLVertexFormatShort3, MTLVertexFormatShort4},
        ssn[] = {MTLVertexFormatShortNormalized, MTLVertexFormatShort2Normalized, MTLVertexFormatShort3Normalized, MTLVertexFormatShort4Normalized},
        ui[] = {MTLVertexFormatUInt, MTLVertexFormatUInt2, MTLVertexFormatUInt3, MTLVertexFormatUInt4},
        si[] = {MTLVertexFormatInt, MTLVertexFormatInt2, MTLVertexFormatInt3, MTLVertexFormatInt4};
    switch (a->type) {
        case GL_FLOAT: return fl[n - 1];
        case GL_HALF_FLOAT: return hf[n - 1];
        case GL_UNSIGNED_BYTE: return no ? ubn[n - 1] : ub[n - 1];
        case GL_BYTE: return no ? sbn[n - 1] : sb[n - 1];
        case GL_UNSIGNED_SHORT: return no ? usn[n - 1] : us[n - 1];
        case GL_SHORT: return no ? ssn[n - 1] : ss[n - 1];
        case GL_UNSIGNED_INT: if (no) RED1("normalized 32-bit integer attribute: Metal has no such vertex format (read unnormalized)"); return ui[n - 1];   /* r62 */
        case GL_INT: if (no) RED1("normalized 32-bit integer attribute: Metal has no such vertex format (read unnormalized)"); return si[n - 1];   /* r62 */
        case GL_INT_2_10_10_10_REV: return asz == 4 && no ? MTLVertexFormatInt1010102Normalized : MTLVertexFormatInvalid;   /* r187 (02-7): a->size releido en los casos 2_10_10_10 pese al asz de r180 (02-3) */
        case GL_UNSIGNED_INT_2_10_10_10_REV: return asz == 4 && no ? MTLVertexFormatUInt1010102Normalized : MTLVertexFormatInvalid;
    }
    return MTLVertexFormatInvalid;
}
// Bytes per component (packed 2_10_10_10_REV is 4 components in 4 bytes, so 1 byte/component yields 4 bytes when multiplied by size 4)
static int vtype_bytes(GLenum t) { return t == GL_FLOAT || t == GL_INT || t == GL_UNSIGNED_INT ? 4 : t == GL_HALF_FLOAT || t == GL_SHORT || t == GL_UNSIGNED_SHORT ? 2 : 1; }
// What a draw's pipeline takes of an attribute (vertex slot s): its format, and its binding's stride and divisor. Stride 0 is a constant fetch (pso_get),
// which has no divisor, so one pipeline serves either
static void vkey_set(pkey_t *k, int s, const vattr_t *a, const vbind_t *b) {
    k->vf[s] = (uint32_t)vfmt_of(a); k->stride[s] = (uint16_t)b->stride; k->div[s] = b->stride ? b->div : 0;
}
static MTLBlendFactor bf_of(GLenum f) {
    switch (f) {
        case 0: return MTLBlendFactorZero; case 1: return MTLBlendFactorOne;
        case GL_SRC_COLOR: return MTLBlendFactorSourceColor; case GL_ONE_MINUS_SRC_COLOR: return MTLBlendFactorOneMinusSourceColor;
        case GL_SRC_ALPHA: return MTLBlendFactorSourceAlpha; case GL_ONE_MINUS_SRC_ALPHA: return MTLBlendFactorOneMinusSourceAlpha;
        case GL_DST_ALPHA: return MTLBlendFactorDestinationAlpha; case GL_ONE_MINUS_DST_ALPHA: return MTLBlendFactorOneMinusDestinationAlpha;
        case GL_DST_COLOR: return MTLBlendFactorDestinationColor; case GL_ONE_MINUS_DST_COLOR: return MTLBlendFactorOneMinusDestinationColor;
        case GL_SRC_ALPHA_SATURATE: return MTLBlendFactorSourceAlphaSaturated;
        case 0x8001: return MTLBlendFactorBlendColor; case 0x8002: return MTLBlendFactorOneMinusBlendColor; case 0x8003: return MTLBlendFactorBlendAlpha; case 0x8004: return MTLBlendFactorOneMinusBlendAlpha;
        /* r61: dual-source (core desde 3.3, versión anunciada 4.5) caía a GL_ONE en silencio vía bcode/bdecode */
        case 0x88f9: return MTLBlendFactorSource1Color; case 0x88fa: return MTLBlendFactorOneMinusSource1Color;
        case 0x88fb: return MTLBlendFactorSource1Alpha; case 0x88fc: return MTLBlendFactorOneMinusSource1Alpha;
    }
    RED1("blend factor %#x not mapped", f); return MTLBlendFactorOne;
}
static MTLBlendOperation beq_of(GLenum e) {
    switch (e) { case GL_FUNC_SUBTRACT: return MTLBlendOperationSubtract; case GL_FUNC_REVERSE_SUBTRACT: return MTLBlendOperationReverseSubtract;
                 case GL_MIN: return MTLBlendOperationMin; case GL_MAX: return MTLBlendOperationMax; default: return MTLBlendOperationAdd; }
}
static uint8_t bcode(GLenum f) { return f < 2 ? (uint8_t)f : f >= GL_SRC_COLOR && f <= GL_SRC_ALPHA_SATURATE ? (uint8_t)(f - GL_SRC_COLOR + 2) : f >= 0x8001 && f <= 0x8004 ? (uint8_t)(f - 0x8001 + 11) : f >= 0x88f9 && f <= 0x88fc ? (uint8_t)(f - 0x88f9 + 15) : 19; }   /* r61: 15-18 dual-source */
static GLenum bdecode(uint8_t c) { return c < 2 ? c : c < 11 ? GL_SRC_COLOR + c - 2 : c < 15 ? 0x8001 + c - 11 : c < 19 ? 0x88f9 + c - 15 : 1; }   /* r61 */
static MTLColorWriteMask mtl_color_mask(unsigned m) {
    return (m & 1 ? MTLColorWriteMaskRed : 0) | (m & 2 ? MTLColorWriteMaskGreen : 0) |
           (m & 4 ? MTLColorWriteMaskBlue : 0) | (m & 8 ? MTLColorWriteMaskAlpha : 0);
}
static int color_is_uint(MTLPixelFormat pf) { return pf == MTLPixelFormatR16Uint || pf == MTLPixelFormatRG32Uint || pf == MTLPixelFormatRGBA32Uint; }

/* r256 (03-1): la cota de r205 era por programa (256) y los
 * programas vivos llegan a NAME_LIVE_MAX (65536): la cuota
 * agregada no existia y un guest con muchos programas retenia
 * un PSO por clave en cada uno para siempre. Cuota global de
 * entradas (8192: 32 programas a su cota de r205); al llegar,
 * se expulsa la entrada mas vieja que no sea el ultimo acierto
 * del programa que inserta si tiene mas de una, o de otro
 * programa (cursor rotatorio sobre la tabla, amortizado).
 * E.pso se olvida si era la expulsada, como en r205, y el
 * array pc se encoge si queda muy por debajo de su capacidad
 * (65536 programas x cappc 256 retenian el array aunque las
 * entradas se expulsaran). */
enum { PC_TOTAL_MAX = 8192 };
static int g_pc_total;
static int pc_evict_from(prog_t *q) {   // 1 si expulso una entrada de q
    if (!q || q->npc <= 0) return 0;
    int fuera = q->npc > 1 && q->pc_last == 0 ? 1 : 0;
    if (q->pc[fuera].pso) {
        if (E.pso == q->pc[fuera].pso) E.pso = NULL;
        CFRelease(q->pc[fuera].pso);
    }
    memmove(&q->pc[fuera], &q->pc[fuera + 1], (size_t)(q->npc - fuera - 1) * sizeof *q->pc);
    q->npc--; g_pc_total--;
    if (q->pc_last > fuera) q->pc_last--;
    if (q->pc_last >= q->npc) q->pc_last = q->npc ? q->npc - 1 : 0;
    if (q->cappc > 16 && q->npc < q->cappc / 4) {
        int ncap = q->cappc / 2; pent_t *shrunk = realloc(q->pc, (size_t)ncap * sizeof *shrunk);
        if (shrunk) { q->pc = shrunk; q->cappc = ncap; }
    }
    return 1;
}
static id<MTLRenderPipelineState> pso_get(prog_t *p, const pkey_t *k) {
    /* r152 (02-4): escaneo lineal con memcmp de la clave entera
     * por draw; un programa con muchas claves (stride/div/mask/
     * formatos del guest) y la repetida al final escaneaba todas
     * en cada draw. Ultimo acierto primero. */
    pent_t *pc = p->pc; int npc = p->npc, pc_last = p->pc_last;   /* r186 (02-8): p->pc/npc/pc_last releidos en el acierto y por clave escaneada */
    if (pc_last < npc && !memcmp(&pc[pc_last].k, k, sizeof *k))
        return (__bridge id<MTLRenderPipelineState>)pc[pc_last].pso;
    for (int i = 0; i < npc; i++) if (!memcmp(&pc[i].k, k, sizeof *k)) {
        p->pc_last = i;
        return (__bridge id<MTLRenderPipelineState>)pc[i].pso;
    }
    id<MTLRenderPipelineState> pso = nil;
    @autoreleasepool {
        MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
        pd.vertexFunction = p->fn[0];
        pd.fragmentFunction = !k->dpf && p->no_depth ? p->no_depth : p->fn[1];
        MTLVertexDescriptor *vd = [MTLVertexDescriptor vertexDescriptor];
        const shinfo *vs = p->si[0];
        for (int i = 0; i < vs->na; i++) {
            int s = vs->a[i].slot;
            /* r182 (02-6): vd.attributes[s]/vd.layouts[30 - s] pedidos
             * hasta tres veces por atributo, recalculando 30 - s, y
             * k->vf/stride/div releidos en condicion y asignacion. */
            int buf = 30 - s; __auto_type attr = vd.attributes[s]; __auto_type layout = vd.layouts[buf];
            uint32_t vf = k->vf[s], div = k->div[s]; uint16_t stride = k->stride[s];
            if (vf) {
                attr.format = (MTLVertexFormat)vf; attr.offset = 0; attr.bufferIndex = buf;
                if (!stride) {   // a binding of stride 0: every vertex and instance reads its first element, as a disabled array's value is read
                    layout.stride = 16; layout.stepFunction = MTLVertexStepFunctionConstant; layout.stepRate = 0;
                } else {
                    layout.stride = stride;
                    if (div) { layout.stepFunction = MTLVertexStepFunctionPerInstance; layout.stepRate = div; }
                    else layout.stepFunction = MTLVertexStepFunctionPerVertex;
                }
            } else {   // a disabled array: the attribute's current value (glVertexAttrib4f; (0, 0, 0, 1) by default)
                attr.format = MTLVertexFormatFloat4; attr.offset = 0; attr.bufferIndex = buf;
                layout.stride = 16; layout.stepFunction = MTLVertexStepFunctionConstant; layout.stepRate = 0;
            }
        }
        pd.vertexDescriptor = vd;
        for (int i = 0; i < NGL_COLORS; i++) { MTLPixelFormat cpf = (MTLPixelFormat)k->cpf[i]; if (cpf) {   /* r170 (02-5): k->cpf[i] en la condicion y al asignar, y ca.pixelFormat releido para color_is_uint, por PSO */
            MTLRenderPipelineColorAttachmentDescriptor *ca = pd.colorAttachments[i];
            ca.pixelFormat = cpf;
            ca.writeMask = p->fn[1] ? mtl_color_mask(k->mask[i]) : MTLColorWriteMaskNone;
            if (k->blend[i] && !color_is_uint(cpf)) {   /* r63: por attachment */
                ca.blendingEnabled = YES;
                ca.sourceRGBBlendFactor = bf_of(bdecode(k->bsrc[i])); ca.destinationRGBBlendFactor = bf_of(bdecode(k->bdst[i]));
                ca.sourceAlphaBlendFactor = bf_of(bdecode(k->bsa[i])); ca.destinationAlphaBlendFactor = bf_of(bdecode(k->bda[i]));
                ca.rgbBlendOperation = (MTLBlendOperation)k->eqc[i]; ca.alphaBlendOperation = (MTLBlendOperation)k->eqa[i];
            }
        } }   /* r170 (02-5) */
        pd.depthAttachmentPixelFormat = (MTLPixelFormat)k->dpf; pd.stencilAttachmentPixelFormat = (MTLPixelFormat)k->spf;
        NSUInteger samples = k->samples ? k->samples : 1;   /* r186 (02-8): k->samples dos veces y pd.rasterSampleCount releido en a2c/a2one */
        pd.rasterSampleCount = samples;   /* r60: sin esto un pass MSAA casaba un PSO de 1 muestra */
        pd.alphaToCoverageEnabled = k->a2c && samples > 1;   /* r61: gemelo VK/NVN; sin MSAA no es válido en Metal (r58) */
        pd.alphaToOneEnabled = k->a2one && samples > 1;   /* r63: SAMPLE_ALPHA_TO_ONE se aceptaba sin servir («Metal no tiene» era falso: alphaToOneEnabled) */
        NSError *err = nil;
        pso = [g_dev newRenderPipelineStateWithDescriptor:pd error:&err];
        if (!pso) { static _Atomic int n; if (atomic_load(&n) < 20 && atomic_fetch_add(&n, 1) < 20)   /* r162 (02-3): contador plano sin cota por fallo (envolvia y resucitaba el log; idem captura) */ GLOG("[RED] cannot build the pipeline (vs %s, fs %s): %s", p->si[0]->key, p->si[1]->key, err.localizedDescription.UTF8String ?: "no error given");   /* r201 (03-2) */ }
        else g_n_pso++;
    }
    /* r159 (02-1): die() por OOM al cachear el PSO y cappc*2 sin
     * cota int. Sin sitio en la cache no se devuelve el PSO suelto:
     * el llamante guarda el puntero crudo en E.pso y la cache es
     * quien lo retiene; ese draw se salta (g_sk_pso) y el siguiente
     * reintenta, sin tumbar el host. */
    /* r205 (02-3): la caché PSO por programa no tenía cota (las de
     * samplers/DSS/clear sí rotan acotadas): un guest que varía
     * claves sin borrar el programa retenía un PSO por clave para
     * siempre. Rotación acotada: fuera la entrada más vieja que no
     * sea el último acierto; si era la que E.pso recuerda, se
     * olvida, o un PSO nuevo en la misma dirección casaría con la
     * comparación cruda del draw y no se fijaría en el encoder. El
     * encoder/command buffer retiene lo ya codificado.
     * r256 (03-1): y la cuota agregada PC_TOTAL_MAX entre todos
     * los programas (pc_evict_from, arriba). */
    while (p->npc >= 256 || g_pc_total >= PC_TOTAL_MAX) {
        /* r260 (03-5): con la cuota global llena se evictaba del
         * programa que inserta mientras tuviera mas de una: el
         * programa caliente en uso quedaba drenado a 1-2 entradas
         * y recompilaba sus PSO en cada draw, mientras programas
         * frios retenian las suyas. La cota por programa (256)
         * sigue evictando del propio; la global busca victima en
         * otro programa primero (cursor rotatorio). */
        if (p->npc >= 256) { pc_evict_from(p); continue; }
        static uint32_t cursor; int done = 0;
        for (uint32_t t = 0; t < g_nsps && !done; t++) {
            uint32_t idx = (cursor + t) % (g_nsps ? g_nsps : 1);
            prog_t *q = prog_of(idx);
            if (q && q != p && q->npc > 0) { done = pc_evict_from(q); cursor = idx + 1; }
        }
        if (!done && !pc_evict_from(p)) break;   // sin victima: no girar (la cuota manda en el siguiente alta)
    }
    int npc = p->npc, cappc = p->cappc; __auto_type pc = p->pc;   /* r188 (02-8): p->npc/cappc/pc releidos en guarda, crecimiento y alta, por PSO cacheado */
    if (npc == cappc) {
        if (cappc > INT_MAX / 2) { RED1("out of memory for the pipeline cache: draw dropped"); return nil; }
        int ncap = cappc ? cappc * 2 : 4; void *grown = realloc(pc, (size_t)ncap * sizeof *pc);
        if (!grown) { RED1("out of memory for the pipeline cache: draw dropped"); return nil; }
        p->pc = pc = grown; p->cappc = ncap;
    }
    pc[npc].k = *k; pc[npc].pso = pso ? (__bridge_retained void *)pso : NULL; p->pc_last = npc; p->npc = npc + 1; g_pc_total++;   /* r152 (02-4); r256 (03-1) */
    return pso;
}
static id<MTLDepthStencilState> dss_get(void) {
    typedef struct { GLenum sf, s1, s2, s3; GLuint rm, wm; } dface;
    typedef struct { uint8_t dt, dm, st; GLenum df; dface f[2]; } dkey;
    static struct { dkey k; __strong id<MTLDepthStencilState> s; uint64_t use; } cache[128]; static int n; static uint64_t tick;   /* r256 (03-3): idem sampler */
    static int last = -1;   /* r153 (02-2): idem DSS */
    dkey k; memset(&k, 0, sizeof k);   // padding too: the cache compares whole keys
    /* r179 (02-1): S.depth leido tres veces y P.dpf dos al montar
     * la clave DSS, por draw; locales, misma clave. */
    int depth_on = S.depth; MTLPixelFormat dpf = P.dpf;
    k.dt = depth_on && dpf; k.dm = S.dmask && depth_on && dpf; k.st = S.stencil && P.spf; k.df = depth_on ? S.dfunc : 0;
    if (k.st) for (int i = 0; i < 2; i++) { const stface_t *f = &S.st[i]; k.f[i] = (dface){f->func, f->fail, f->zfail, f->pass, f->mask & 0xff, f->wmask & 0xff}; }
    if (last >= 0 && last < n && !memcmp(&cache[last].k, &k, sizeof k)) { cache[last].use = ++tick; return cache[last].s; }   /* r256 (03-3) */
    for (int i = 0; i < n; i++) if (!memcmp(&cache[i].k, &k, sizeof k)) { last = i; cache[i].use = ++tick; return cache[i].s; }   /* r256 (03-3) */
    MTLDepthStencilDescriptor *d = [MTLDepthStencilDescriptor new];
    if (k.dt) { d.depthCompareFunction = (MTLCompareFunction)(k.df - GL_NEVER); d.depthWriteEnabled = k.dm; }
    if (k.st) for (int fc = 0; fc < 2; fc++) {   // GL's front faces are Metal's (enc_state reverses the winding with the y flip)
        const dface *f = &k.f[fc];
        MTLStencilDescriptor *s = [MTLStencilDescriptor new];
        static const struct { GLenum gl; MTLStencilOperation m; } ops[] = {{GL_KEEP, MTLStencilOperationKeep}, {0, MTLStencilOperationZero}, {GL_REPLACE, MTLStencilOperationReplace},
            {GL_INCR, MTLStencilOperationIncrementClamp}, {GL_DECR, MTLStencilOperationDecrementClamp}, {GL_INVERT, MTLStencilOperationInvert},
            {GL_INCR_WRAP, MTLStencilOperationIncrementWrap}, {GL_DECR_WRAP, MTLStencilOperationDecrementWrap}};
        MTLStencilOperation o[3] = {MTLStencilOperationKeep, MTLStencilOperationKeep, MTLStencilOperationKeep}; GLenum g[3] = {f->s1, f->s2, f->s3};
        for (int j = 0; j < 3; j++) for (size_t i = 0; i < sizeof ops / sizeof *ops; i++) if (ops[i].gl == g[j]) o[j] = ops[i].m;
        s.stencilCompareFunction = (MTLCompareFunction)(f->sf - GL_NEVER); s.stencilFailureOperation = o[0]; s.depthFailureOperation = o[1]; s.depthStencilPassOperation = o[2];
        s.readMask = f->rm; s.writeMask = f->wm;
        if (fc) d.backFaceStencil = s; else d.frontFaceStencil = s;
    }
    id<MTLDepthStencilState> st = [g_dev newDepthStencilStateWithDescriptor:d];
    /* r230 (02-4): idem sampler: el nil cacheado apagaba
     * depth/stencil en silencio para esa clave todo el proceso. */
    if (!st) { RED1("cannot make a depth / stencil state; retrying on next draw"); return nil; }
    /* r152 (02-1): idem el sampler: el estado 129 en adelante se
     * recreaba por draw. Rotacion round-robin. */
    /* r256 (03-3): idem sampler, fuera el menos usado. */
    if (n < 128) { cache[n].k = k; cache[n].s = st; cache[n].use = ++tick; last = n; n++; }
    else { RED1("more than 128 depth / stencil states"); int v = 0; for (int i = 1; i < 128; i++) if (cache[i].use < cache[v].use) v = i;
           cache[v].k = k; cache[v].s = st; cache[v].use = ++tick; last = v; }
    return st;
}

// ---------- Fixed function ----------
// OpenGL 1.x draws with no program current. UnMetal (Unepic Games' engine, SDK 14.3) does nothing else: its loader asks eglGetProcAddress for 26 GL names, and its code calls
// glVertexPointer / glColorPointer / glTexCoordPointer on client arrays, glMatrixMode / glLoadIdentity / glRotatef, glTexEnvi / glTexEnvf and glDrawArrays, and never
// glCreateShader (dm/tools/loader_census.py). The arrays are attributes of the vertex array at NVIDIA's aliased numbers (0 the vertex, 2 the normal, 3 the colour, 8 + n texture
// unit n's coordinates), as its compatibility driver keeps them, so a draw reads them as it reads any attribute (client memory copied per draw, a buffer bound as it is), and a
// disabled one reads its current value (glColor*: white at start; texture coordinates (0, 0, 0, 1)). The program is the layer's own (dm/gfx/msl/gl_ff.metal), its two uniform
// blocks written before each draw from the matrix stacks, the texture environment and the alpha test. Implemented: texture unit 0, no lighting, no fog, no texture coordinate
// generation; a game that turns one of those on gets a red line
enum { GL_MODELVIEW = 0x1700, GL_PROJECTION, GL_TEXTURE, GL_VERTEX_ARRAY = 0x8074, GL_NORMAL_ARRAY, GL_COLOR_ARRAY, GL_INDEX_ARRAY, GL_TEXTURE_COORD_ARRAY,
       GL_ALPHA_TEST = 0xbc0, GL_LIGHTING = 0xb50, GL_FOG = 0xb60, GL_TEXTURE_ENV = 0x2300, GL_TEXTURE_ENV_MODE = 0x2200, GL_TEXTURE_ENV_COLOR = 0x2201,
       GL_MODULATE = 0x2100, GL_DECAL = 0x2101, GL_ADD = 0x104, GL_DOUBLE = 0x140a };
enum { FF_DEPTH = 32, FF_UNITS = 8 };   // stack depth (GL's minimum for modelview), texture units with an environment and coordinates
typedef struct { float m[FF_DEPTH][16]; int top; } ff_stack;
static struct {
    ff_stack modelview, projection, texture[FF_UNITS], color_m; GLenum mode;   /*r70; r211 (02-1): color_m, color ya es el float[4] de abajo (miembro duplicado) */
    float color[4];                               // the current colour (glColor*)
    int client_unit;                              // glClientActiveTexture
    uint32_t tex2d, tex1d;                        // GL_TEXTURE_2D/1D, a bit per texture unit
    GLenum env[FF_UNITS]; float envc[FF_UNITS][4];
    uint8_t atest; GLenum afunc; float aref;      // GL_ALPHA_TEST, glAlphaFunc
    float sec[3], norm[3], rast[4], rast_c[4], rast_tc[4], ppar[6], fogc, idx, clear_idx, accum[4];   /* r68; r199 (02-3): color/texcoord del raster */
    uint32_t idx_mask; uint8_t edge, sec_on, fog_on, edge_on, idx_on; int porigin, list_base;
    const void *sec_ptr, *fog_ptr, *edge_ptr, *idx_ptr;
    float light[8][24],lm[7],mat[2][20],fog[10],tgen[8][4][9],zoom[2];double clip[8][4];/*r69*/
    int cm[2],envx[8][16],stip[2],logic,rmode,names[64],nname,sel_n,fb_n,fb_type;uint32_t pstip[32],caps,*sel;float *fb;uint8_t shade;
} F;
static int ff_cap_bit(GLenum c){/*r69:caps ff guardadas,RED al encender*/
if(c>=0x4000&&c<=0x4007)return 3+(int)(c-0x4000);
if(c>=0xc60&&c<=0xc63)return 11+(int)(c-0xc60);
switch(c){case GL_LIGHTING:return 0;case GL_FOG:return 1;case 0xb57:return 2;case 0xb24:return 15;case 0xb42:return 16;
case 0xbf2:return 17;case 0xbf1:return 18;case 0xba1:return 19;case 0x803a:return 20;case 0x8620:return 21;case 0x8804:return 22;}
return -1;}
static void m_ident(float *m) { memset(m, 0, 64); m[0] = m[5] = m[10] = m[15] = 1; }
static void ff_init(__typeof__(F) *f) {
    memset(f, 0, sizeof *f);
    f->mode = GL_MODELVIEW; f->afunc = GL_NEVER + 7; f->norm[2] = 1; f->rast[3] = 1; f->rast_c[0] = f->rast_c[1] = f->rast_c[2] = f->rast_c[3] = 1; f->rast_tc[3] = 1; f->edge = 1; f->idx_mask = ~0u; f->porigin = 0x8ca1;
    f->ppar[1] = 511; f->ppar[2] = 1; f->ppar[3] = 1;   /* r68 */
    for (int k = 0; k < 4; k++) f->color[k] = 1;
    m_ident(f->modelview.m[0]); m_ident(f->projection.m[0]); m_ident(f->color_m.m[0]);
    for (int u = 0; u < FF_UNITS; u++) { m_ident(f->texture[u].m[0]); f->env[u] = GL_MODULATE; }
    f->fog[0]=0x800;f->fog[1]=1;f->fog[3]=1;f->fog[9]=0x8452;f->zoom[0]=f->zoom[1]=1;f->logic=0x1503;f->rmode=0x1c00;f->shade=1;f->stip[0]=1;f->stip[1]=0xffff;f->cm[0]=GL_FRONT_AND_BACK;f->cm[1]=0x1602;/*r69*/
    for(int k=0;k<32;k++)f->pstip[k]=~0u;
    f->lm[0]=f->lm[1]=f->lm[2]=.2f;f->lm[3]=1;f->lm[6]=0x81f9;
    for(int i=0;i<8;i++){float*L=f->light[i];L[3]=L[7]=L[11]=1;L[14]=1;if(!i)L[4]=L[5]=L[6]=L[8]=L[9]=L[10]=1;L[18]=-1;L[20]=180;L[21]=1;}
    for(int i=0;i<2;i++){float*M=f->mat[i];M[0]=M[1]=M[2]=.2f;M[3]=1;M[4]=M[5]=M[6]=.8f;M[7]=M[11]=M[15]=1;M[18]=M[19]=1;}
    for(int u=0;u<FF_UNITS;u++){int*E=f->envx[u];E[0]=E[1]=GL_MODULATE;E[2]=E[5]=GL_TEXTURE;E[3]=E[6]=0x8578;E[4]=E[7]=0x8576;E[8]=E[9]=E[10]=GL_SRC_COLOR;E[11]=E[12]=E[13]=GL_SRC_ALPHA;E[14]=E[15]=1;
    for(int c=0;c<4;c++){float*T=f->tgen[u][c];T[0]=0x2400;if(c<2)T[1+c]=T[5+c]=1;}}
}
/* r199 (02-3): glRasterPos/glWindowPos fijan el color y las
 * coordenadas de textura del raster con los actuales; los
 * getters CURRENT_RASTER_COLOR/TEXTURE_COORDS no existian. */
static void rast_capture(void) { memcpy(F.rast_c, F.color, sizeof F.rast_c); memcpy(F.rast_tc, S.va[8], sizeof F.rast_tc); }
static ff_stack *ff_matrix(void) {
    if (F.mode == GL_MODELVIEW) return &F.modelview;
    if (F.mode == GL_PROJECTION) return &F.projection;
    if (F.mode == 0x1800) return &F.color_m;   /*r70*/
    if (S.unit < FF_UNITS) return &F.texture[S.unit];
    RED1("fixed-function texture matrix on unsupported unit %d", S.unit);
    return NULL;
}
static void m_mul(float *o, const float *a, const float *b) {   // o = a × b (column-major; o may be a or b)
    float r[16];
    for (int c = 0; c < 4; c++) for (int k = 0; k < 4; k++) r[c * 4 + k] = a[k] * b[c * 4] + a[4 + k] * b[c * 4 + 1] + a[8 + k] * b[c * 4 + 2] + a[12 + k] * b[c * 4 + 3];
    memcpy(o, r, sizeof r);
}
static void m_apply(const float *b) { ff_stack *s = ff_matrix(); if (s) m_mul(s->m[s->top], s->m[s->top], b); }
// The layer's program: two uniform blocks (gl_ff.metal ff_vu / ff_fu) and one sampler, texture unit 0's GL_TEXTURE_2D
typedef struct { float mvp[16], tm[16], point_size, pad[3]; } ff_vu;
typedef struct { int32_t tex, env, has_c, has_a, atest, afunc; float aref, pad; float envc[4]; } ff_fu;
static prog_t g_ffp; static shinfo g_ffsi[2];
static shattr g_ffa[3] = {{"gl_Vertex", 0, T_VEC4}, {"gl_Color", 3, T_VEC4}, {"gl_MultiTexCoord0", 8, T_VEC4}};
static int g_ctx_fixed, g_ctx_profile = 1;
typedef struct {
    int major, minor;
    const char *version, *glsl;
} gl_es_version;
static const gl_es_version g_es_versions[] = {
    {1, 0, "OpenGL ES-CM 1.0", NULL},
    {1, 1, "OpenGL ES-CM 1.1", NULL},
    {2, 0, "OpenGL ES 2.0", "OpenGL ES GLSL ES 1.00"},
    {3, 0, "OpenGL ES 3.0", "OpenGL ES GLSL ES 3.00"},
    {3, 1, "OpenGL ES 3.1", "OpenGL ES GLSL ES 3.10"},
    {3, 2, "OpenGL ES 3.2", "OpenGL ES GLSL ES 3.20"},
};
static const gl_es_version *g_ctx_es;
static const float g_ff_va0[4] = {0, 0, 0, 1};
static const float *ff_current(int attr) { return attr == 3 ? F.color : attr >= 8 && attr < 16 ? S.va[attr] : g_ff_va0; }   /* r67: MultiTexCoord */   // what a disabled array reads
static int ff_texture_complete(const tex_t *t, GLint minf) {
    /* r174 (02-1): w/h/defined/slevels/maxlv/made/levels releidos
     * en cada cota y rama, por draw fixed-function. */
    if (!t) return 0;
    uint32_t tw = t->w, th = t->h; unsigned defined = t->defined; int slevels = t->slevels;
    if (t->fmt < 0 || !tw || !th || (!(defined & 1) && !slevels)) return 0;
    if (minf == GL_LINEAR || minf == GL_NEAREST) return 1;
    unsigned needed = 1, maxneeded = (unsigned)t->maxlv + 1;
    for (uint32_t size = umax(tw, th); size > 1 && needed < maxneeded && needed < MAXLV; size >>= 1) needed++;
    unsigned mask = (1u << needed) - 1;
    return t->made ? t->levels >= (int)needed : slevels ? slevels >= (int)needed : (defined & mask) == mask;
}
static void ff_bind(void) {
    id<MTLRenderCommandEncoder> e = g_enc;
    ff_vu v = {.point_size = S.psize};
    m_mul(v.mvp, F.projection.m[F.projection.top], F.modelview.m[F.modelview.top]);
    memcpy(v.tm, F.texture[0].m[F.texture[0].top], sizeof v.tm);
    ff_fu f = {0};
    id<MTLTexture> texture = g_tex0;
    id<MTLSamplerState> sampler = g_samp0;
    __auto_type unit0 = &S.units[0];   /* r174 (02-2): S.units[0] recalculado y t->fmt/ifmt releidos por draw fixed */
    tex_t *t = unit0->t2d.obj;
    so_t *so = unit0->samp.obj;
    if ((F.tex2d & 1) && t && ff_texture_complete(t, so ? so->sp.minf : t->sp.minf) && t->tex) {
        GLenum mode = F.env[0];
        int tfmt = t->fmt; GLint tifmt = t->ifmt;   /* r174 (02-2) */
        f.tex = 1; f.env = mode == GL_REPLACE ? 1 : mode == GL_DECAL ? 2 : mode == GL_BLEND ? 3 : mode == GL_ADD ? 4 : 0;
        f.has_c = tfmt != F_A8;
        f.has_a = tfmt != F_L8 && tfmt != F_BC1_RGB && tifmt != GL_RGB && tifmt != GL_RGB8 && tifmt != GL_RGB565 && tifmt != 3;
        memcpy(f.envc, F.envc[0], sizeof f.envc);
        texture = t->tex; sampler = tex_sampler(t, so); t->use = g_serial;
    }
    if (F.tex2d & ~1u) RED1("GL_TEXTURE_2D enabled on texture unit %d: the fixed pipeline textures from unit 0 only", __builtin_ctz(F.tex2d & ~1u));
    if (F.atest) { f.atest = 1; f.afunc = (int32_t)(F.afunc - GL_NEVER); f.aref = F.aref; }
    [e setVertexBytes:&v length:sizeof v atIndex:0];
    [e setFragmentBytes:&f length:sizeof f atIndex:0];
    [e setFragmentTexture:texture atIndex:0];
    [e setFragmentSamplerState:sampler atIndex:0];
}
static prog_t *ff_prog(void) {
    if (!g_ffp.linked) {
        static int failed; if (failed) return NULL;
        NSError *err = nil;
        id<MTLLibrary> lib = host_msl_lib(g_dev, nil, "gl_ff", &err);
        /* r228 (02-1): sin libreria no es fallo permanente (la
         * negativa de host_msl caduca); se reintenta en el siguiente
         * draw sin programa, con el log una vez. Con libreria y sin
         * funciones si es permanente, como antes. */
        if (!lib) { static int said; if (!said) { said = 1; GLOG("[RED] the fixed pipeline's shaders (gl_ff) do not load yet: %s", err.localizedDescription.UTF8String ?: "no error given"); } return NULL; }
        id<MTLFunction> vs = [lib newFunctionWithName:@"ff_vs"], fs = [lib newFunctionWithName:@"ff_fs"];
        if (!vs || !fs) { failed = 1; GLOG("[RED] the fixed pipeline's shaders (gl_ff) do not load: %s", err.localizedDescription.UTF8String ?: "no error given");   /* r201 (03-2) */ return NULL; }
        for (int st = 0; st < 2; st++) { strlcpy(g_ffsi[st].key, "fixed-function", sizeof g_ffsi[st].key); g_ffsi[st].frag = st; g_ffsi[st].ub_slot = 0; }
        g_ffsi[0].na = 3; g_ffsi[0].a = g_ffa;
        g_ffp.si[0] = &g_ffsi[0]; g_ffp.si[1] = &g_ffsi[1]; g_ffp.fn[0] = vs; g_ffp.fn[1] = fs;
        for (int i = 0; i < 16; i++) g_ffp.amap[i] = (int8_t)i;
        g_ffp.serial = 0xffffffffu;   // programs count up from 1 (glLinkProgram)
        g_ffp.linked = 1;
        GLOG("fixed pipeline: the first draw with no program current");
    }
    tex_t *t = S.units[0].t2d.obj;
    so_t *so = S.units[0].samp.obj;
    if ((F.tex2d & 1) && t && ff_texture_complete(t, so ? so->sp.minf : t->sp.minf) && !t->made) tex_make(t, 0);
    return &g_ffp;
}

// ---------- Drawing ----------
static void enc_state(void) {
    id<MTLRenderCommandEncoder> e = g_enc;
    // GL viewport (lower-left origin) → flipped Metal viewport (see the file header); the scissor rectangle is the same rows
    /* r173 (02-2): P.w/P.h releidos y recasteados en viewport,
     * scissor y cada cota, por draw; una lectura. */
    uint32_t pw = P.w, ph = P.h;
    int vp[4] = {S.vp[0], S.vp[1], S.vp[2], S.vp[3]};
    if (!vp[2] && !vp[3]) { vp[2] = pw; vp[3] = ph; }
    // The depth range maps clip-space z (0..w from --fixup-clipspace) onto [S.dnear, S.dfar], matching GL's [-w, w] -> [n, f].
    __auto_type dnear = S.dnear, dfar = S.dfar;   /* r175 (02-2): S.dnear/S.dfar leidos en la comparacion, al guardar y en el viewport, por draw */
    if (memcmp(vp, E.vp, sizeof vp) || E.dn != dnear || E.df != dfar) {
        memcpy(E.vp, vp, sizeof vp); E.dn = dnear; E.df = dfar;
        [e setViewport:(MTLViewport){vp[0], (double)vp[1] + vp[3], vp[2], -(double)vp[3], dnear, dfar}];   /* r46: y+h desbordaba int */
    }
    int sc[4] = {0, 0, (int)pw, (int)ph};
    if (S.scissor) {
        int scx = S.sc[0], scy = S.sc[1];   /* r173 (02-2): S.sc[0..3] releidos en cada cota */
        int x0 = scx < 0 ? 0 : scx, y0 = scy < 0 ? 0 : scy; int64_t x1 = (int64_t)scx + S.sc[2], y1 = (int64_t)scy + S.sc[3];   /* r46: x+w desbordaba int */
        if (x1 > (int)pw) x1 = pw; if (y1 > (int)ph) y1 = ph;
        sc[0] = x0 < (int)pw ? x0 : (int)pw; sc[1] = y0 < (int)ph ? y0 : (int)ph; sc[2] = x1 > sc[0] ? x1 - sc[0] : 0; sc[3] = y1 > sc[1] ? y1 - sc[1] : 0;
    }
    if (memcmp(sc, E.sc, sizeof sc)) { memcpy(E.sc, sc, sizeof sc); [e setScissorRect:(MTLScissorRect){sc[0], sc[1], sc[2], sc[3]}]; }
    GLenum cull_face = S.cull_face;   /* r174 (02-3): cull_face/lines/depth_clamp/st[].ref releidos por draw */
    int cull = !S.cull ? MTLCullModeNone : cull_face == GL_FRONT ? MTLCullModeFront : cull_face == GL_BACK ? MTLCullModeBack : MTLCullModeNone;
    if (cull != E.cull) { E.cull = cull; [e setCullMode:(MTLCullMode)cull]; }
    int wind = S.front == GL_CW ? MTLWindingCounterClockwise : MTLWindingClockwise;   // GL's winding, reversed by the y flip
    if (E.wind != wind) { E.wind = wind; [e setFrontFacingWinding:(MTLWinding)wind]; }
    int lines = S.lines;   /* r174 (02-3) */
    if (E.fill != lines) { E.fill = lines; [e setTriangleFillMode:lines ? MTLTriangleFillModeLines : MTLTriangleFillModeFill]; }
    /* r62: DEPTH_CLAMP era no-op («Metal clamps already»): el encoder nace en Clip y la geometría fuera de [near,far]
     * se recortaba; gemelos VK (p->clip) y NVN (OP_DEPTH_CLAMP) ya ponían MTLDepthClipModeClamp. */
    int depth_clamp = S.depth_clamp;   /* r174 (02-3) */
    if (E.clip != depth_clamp) { E.clip = depth_clamp; [e setDepthClipMode:depth_clamp ? MTLDepthClipModeClamp : MTLDepthClipModeClip]; }
    int off = S.pmode[0] == 0 ? (int)(S.caps2 >> 5 & 1) : lines ? S.poffset_line : S.poffset;   /* r174 (02-3) */   /*r70*/   // GL offsets a polygon by the offset enable of the mode it is drawn in
    float pf = off ? S.pfactor : 0, pu = off ? S.punits : 0;
    /* r190 (02-9): cambiar solo el clamp (glPolygonOffsetClamp
     * con el mismo factor/unidades) no reaplicaba el bias: la
     * dedup no miraba S.pclamp. */
    /* r192 (02-3): clamp negativo llegaba crudo a setDepthBias
     * (Metal exige >= 0 y 0 es sin clamp; el gemelo VK se
     * corrigio en r191). Al encoder va el positivo o 0; el
     * valor consultable por glGetFloatv no cambia. */
    float pcl = S.pclamp > 0 ? S.pclamp : 0;
    if (pf != E.pf || pu != E.pu || pcl != E.pcl) { E.pf = pf; E.pu = pu; E.pcl = pcl; [e setDepthBias:pu slopeScale:pf clamp:pcl];   /* r70 */ }
    if (S.stencil) { int sref0 = (int)(S.st[0].ref & 0xff), sref1 = (int)(S.st[1].ref & 0xff);   /* r174 (02-3) */
        if (sref0 != E.sref[0] || sref1 != E.sref[1]) {
            E.sref[0] = sref0; E.sref[1] = sref1; [e setStencilFrontReferenceValue:sref0 backReferenceValue:sref1];
        } }
    /* r177 (02-1): bcode(f) >= 11 equivale a f >= 2 fuera de
     * [GL_SRC_COLOR, GL_SRC_ALPHA_SATURATE] (0/1 y 0x300..0x308
     * dan 0..10; el resto, incluidos los invalidos, da >= 11);
     * cuatro bcode por attachment y draw sobran. */
    int blend_const = 0; for (int i = 0; i < NGL_COLORS; i++) if (S.blend[i] && ((S.bsrc[i] >= 2 && (S.bsrc[i] < GL_SRC_COLOR || S.bsrc[i] > GL_SRC_ALPHA_SATURATE)) || (S.bdst[i] >= 2 && (S.bdst[i] < GL_SRC_COLOR || S.bdst[i] > GL_SRC_ALPHA_SATURATE)) || (S.bsa[i] >= 2 && (S.bsa[i] < GL_SRC_COLOR || S.bsa[i] > GL_SRC_ALPHA_SATURATE)) || (S.bda[i] >= 2 && (S.bda[i] < GL_SRC_COLOR || S.bda[i] > GL_SRC_ALPHA_SATURATE)))) { blend_const = 1; break; }   /* r63; r173 (02-10) */
    if (blend_const) {
        const float *c = S.blend_c;
        if (c[0] != E.blend_c[0] || c[1] != E.blend_c[1] || c[2] != E.blend_c[2] || c[3] != E.blend_c[3]) {
            memcpy(E.blend_c, c, sizeof E.blend_c);
            [e setBlendColorRed:c[0] green:c[1] blue:c[2] alpha:c[3]];
        }
    }
    id<MTLDepthStencilState> ds = dss_get();
    if ((__bridge void *)ds != E.dss) { E.dss = (__bridge void *)ds; [e setDepthStencilState:ds]; }
}
// A named uniform block's buffer and offset: the range at its binding point. A range shorter than the block (DOOM 3 binds only a skinned model's joints out of its 6,528-byte
// matrices_ubo), or a buffer that ends before the block does, is copied with zeros after it, so the shader reads no memory outside the buffer
static id<MTLBuffer> blk_buffer(const pblk_t *b, size_t *mo) {
    /* r173 (02-3): S.ubo[binding] recalculado cuatro veces, x->mb/
     * x->size/b->size/mb.contents releidos, por bloque y draw. */
    int binding = b->binding; __auto_type ub = &S.ubo[binding];
    buf_t *x = ub->buf.obj;
    id<MTLBuffer> xmb = x ? x->mb : nil; size_t xsize = x ? x->size : 0, bsize = b->size;
    size_t off = (size_t)ub->off, len = 0;
    if (x && xmb && off < xsize) { size_t usize = (size_t)ub->size; len = usize ? (usize < xsize - off ? usize : xsize - off) : xsize - off; }
    if (x) x->use = g_serial;
    if (x && xmb && len >= bsize) { *mo = off; return xmb; }
    if (!x || !xmb) RED1("uniform block %s: no buffer at binding point %d (zeros)", b->name, binding);
    id<MTLBuffer> mb = arena_alloc(bsize, mo); uint8_t *dst = (uint8_t *)mb.contents + *mo; memset(dst, 0, bsize);
    if (len) memcpy(dst, (const uint8_t *)xmb.contents + off, len);
    return mb;
}
static inline void cb_keep_sampler(__unsafe_unretained id<MTLSamplerState> sm) {
    for (int i = 0; i < g_cb_smp_n; i++) if (g_cb_smp_fast[i] == sm) return;
    if (g_cb_smp_n < 64) g_cb_smp_fast[g_cb_smp_n++] = sm;   /* r154 (02-10): parcial, mas de 64 distintos por command buffer sigue yendo al set */
    if (!g_cb_samplers) g_cb_samplers = [NSMutableSet new];
    [g_cb_samplers addObject:sm];
}
static inline void res_batch_push(id<MTLRenderCommandEncoder> e, __unsafe_unretained id<MTLResource> buf[64], int *n, __unsafe_unretained id<MTLResource> r, int st) {
    for (int i = 0; i < *n; i++) if (buf[i] == r) return;
    if (*n == 64) { [e useResources:buf count:64 usage:MTLResourceUsageRead stages:st ? MTLRenderStageFragment : MTLRenderStageVertex]; *n = 0; }
    buf[(*n)++] = r;
}
static void bind_uniforms_textures(prog_t *p) {
    id<MTLRenderCommandEncoder> e = g_enc;
    id<MTLArgumentEncoder> ae_of[2] = {p->ae[0], p->ae[1]};   /* r175 (02-3): p->ae[st] releido por bloque, por sampler y por etapa, en cada draw */
    __unsafe_unretained id<MTLResource> rbuf[2][64];
    int rn[2] = {0, 0};
    for (int st = 0; st < 2; st++) {
        const shinfo *si = p->si[st];
        id<MTLArgumentEncoder> ae = ae_of[st];   /* r175 (02-3) */
        if (!ae) continue;
        size_t elen = ae.encodedLength;   /* r173 (02-4): encodedLength pedido dos veces por etapa y draw */
        size_t off; id<MTLBuffer> ab = arena_alloc(elen, &off);
        memset((uint8_t *)ab.contents + off, 0, elen);
        [ae setArgumentBuffer:ab offset:off];
        int arg_slot = si->arg_slot, ub_slot = si->ub_slot, ub_size = si->ub_size;   /* r174 (02-4): si->arg_slot/ub_slot/ub_size y p->ub_*[st] releidos por etapa y draw */
        if (st) [e setFragmentBuffer:ab offset:off atIndex:arg_slot]; else [e setVertexBuffer:ab offset:off atIndex:arg_slot];
        if (ub_slot >= 0 && ub_size > 0) {
            if (p->ub_serial[st] != g_serial || p->ub_written_gen[st] != p->ub_gen[st]) {
                p->ub_buf[st] = arena_alloc(ub_size, &p->ub_off[st]);
                memcpy((uint8_t *)p->ub_buf[st].contents + p->ub_off[st], p->ub[st], ub_size);
                p->ub_serial[st] = g_serial; p->ub_written_gen[st] = p->ub_gen[st];
            }
            id<MTLBuffer> ub_buf = p->ub_buf[st];   /* r174 (02-4) */
            [ae setBuffer:ub_buf offset:p->ub_off[st] atIndex:ub_slot];
            res_batch_push(e, rbuf[st], &rn[st], ub_buf, st);
        }
    }
    int pnblk = p->nblk, pnu = p->nu;   /* r177 (02-3): cotas releidas por bloque/uniform y draw; no cambian al enlazar */
    for (int i = 0; i < pnblk; i++) {
        const pblk_t *b = &p->blk[i]; size_t mo; id<MTLBuffer> mb = blk_buffer(b, &mo);
        for (int st = 0; st < 2; st++) { int bslot = b->slot[st]; if (bslot >= 0) {   /* r174 (02-4): b->slot[st] dos veces por bloque/etapa */
            [ae_of[st] setBuffer:mb offset:mo atIndex:bslot];   /* r175 (02-3) */
            res_batch_push(e, rbuf[st], &rn[st], mb, st);
        } }
    }
    for (int i = 0; i < pnu; i++) {   /* r177 (02-3) */
        puni_t *u = &p->u[i];
        /* r173 (02-4): u->type/u->count releidos y target/placeholder
         * rehechos por elemento del array de samplers, por draw. */
        int utype = u->type, ucount = u->count;
        if (!is_samp(utype)) continue;
        GLenum target = utype == T_SAMPCUBE ? GL_TEXTURE_CUBE_MAP : utype == T_SAMP3D ? GL_TEXTURE_3D :
                        utype == T_SAMP2DARR ? GL_TEXTURE_2D_ARRAY : utype == T_SAMPBUF ? GL_TEXTURE_BUFFER : GL_TEXTURE_2D;
        id<MTLTexture> tx0 = utype == T_SAMPCUBE ? g_cube0 : utype == T_SAMP3D ? g_tex3d0 :
                             utype == T_SAMP2DARR ? g_arr0 : utype == T_USAMP2D ? g_uint0 : g_tex0;
        int usamp_count[2] = {u->samp_count[0], u->samp_count[1]};   /* r177 (02-3): samp_count/slot por etapa releidos por elemento del array */
        int uslot[2] = {u->slot[0], u->slot[1]};
        for (int k = 0; k < (ucount ? ucount : 1); k++) {
            int unit = ucount ? u->array_units[k] : u->unit;
            if (unit < 0 || unit >= NUNITS) unit = 0;
            tex_bind_t *slot = unit_slot(unit, target);
            tex_t *t = slot ? slot->obj : NULL;
            id<MTLTexture> tx = nil; id<MTLSamplerState> sm = g_samp0;
            if (target == GL_TEXTURE_BUFFER) tx = texture_buffer(t);
            else if (t && (t->made || tex_make(t, 0)) && t->tex) { tx = t->tex; sm = tex_sampler(t, S.units[unit].samp.obj); t->use = g_serial; }
            if (!tx) tx = tx0;   /* r173 (02-4) */
            static int dl = -1; if (dl < 0) { const char *e = getenv("DM_GL_DRAWLOG"); if (e && strnlen(e, 257) > 256) e = "";   /* r198 (03-4): recorte de cabeza y strtol escaneaban un env enorme (digitos/espacios) por un <n>[:<s>] corto */ if (e) { while (*e == ' ' || *e == '\t' || *e == '\r' || *e == '\n') e++; } char *fin = NULL; long v = e && *e ? strtol(e, &fin, 10) : 0; dl = fin && fin != e && v > 0 && v <= 1000000 && (!*fin || *fin == ':' || *fin == ' ' || *fin == '\t' || *fin == '\r' || *fin == '\n'); }   /* r152 (03-9): sin recorte, " 10\r\n" apagaba el aviso */   /* r138 (03-6): =0/false encendia el aviso por presencia; el numero manda, como en el log de draws */
            if (dl && tx == g_tex0 && t == NULL) {   // a sampler with no texture: the layer draws the 1x1 black placeholder
                static uint32_t seen_p[64]; static int seen_u[64], nseen;
                int dup = 0; for (int k = 0; k < nseen; k++) if (seen_p[k] == p->serial && seen_u[k] == unit) dup = 1;
                if (!dup && nseen < 64) { seen_p[nseen] = p->serial; seen_u[nseen++] = unit;
                    GLOG("program %u sampler %s (unit %d) has no texture: drawing the 1x1 black placeholder", p->serial, u->name, unit); } }
            for (int st = 0; st < 2; st++) {
                if (k >= usamp_count[st]) continue;   /* r177 (02-3) */
                id<MTLArgumentEncoder> ae = ae_of[st]; int usampler = u->sampler[st];   /* r175 (02-3) */   /* r173 (02-4): p->ae[st]/u->sampler[st] dos veces por etapa */
                [ae setTexture:tx atIndex:uslot[st] + k];   /* r177 (02-3) */
                if (usampler >= 0 && sm) {
                    [ae setSamplerState:sm atIndex:usampler + k];
                    cb_keep_sampler(sm);
                }
                res_batch_push(e, rbuf[st], &rn[st], tx, st);
            }
        }
    }
    for (int st = 0; st < 2; st++)
        if (rn[st]) [e useResources:rbuf[st] count:(NSUInteger)rn[st] usage:MTLResourceUsageRead stages:st ? MTLRenderStageFragment : MTLRenderStageVertex];
}
static int g_dl_mode, g_dl_n, g_dl_inst, g_dl_elems; static GLuint g_dl_base_inst;   /* r64: glDraw*BaseInstance (core 4.2) ni existía */   // the draw call being set up, for the DM_GL_DRAWLOG line
// The vertex range copied from client memory: draw_arrays' first..first+count, or the range of an indexed draw's indices plus its base vertex.
// draw_span scans the indices only when a vertex array needs that copy.
static int64_t g_dl_first, g_dl_vend; static const uint8_t *g_dl_idx; static int g_dl_isz, g_dl_spanned;
static uint32_t idx_read(const uint8_t *src, int isz, int i) {
    return isz == 4 ? ((const uint32_t *)src)[i] : isz == 2 ? ((const uint16_t *)src)[i] : src[i];
}
static void draw_span(void) {
    if (g_dl_spanned || !g_dl_idx) return;
    g_dl_spanned = 1;
    uint64_t lo = UINT64_MAX, hi = 0;
    /* r174 (02-5): idx_read ramificaba por isz en cada indice del
     * barrido cliente por draw; un bucle por ancho, mismos lo/hi. */
    int n = g_dl_n;
    if (g_dl_isz == 4) { const uint32_t *ix = (const uint32_t *)g_dl_idx;
        for (int i = 0; i < n; i++) { uint64_t x = ix[i]; if (x < lo) lo = x; if (x > hi) hi = x; } }
    else if (g_dl_isz == 2) { const uint16_t *ix = (const uint16_t *)g_dl_idx;
        for (int i = 0; i < n; i++) { uint64_t x = ix[i]; if (x < lo) lo = x; if (x > hi) hi = x; } }
    else for (int i = 0; i < n; i++) { uint64_t x = g_dl_idx[i]; if (x < lo) lo = x; if (x > hi) hi = x; }
    if (lo == UINT64_MAX) lo = hi = 0;
    g_dl_first += (int64_t)lo; g_dl_vend = g_dl_first - (int64_t)lo + (int64_t)hi + 1;   // g_dl_first held the base vertex
}
// Everything a draw needs; 0 = skip it
static id<MTLTexture> fb_color(GLuint fb, int draw, int *level, int *slice);
static int draw_setup(void) {
    /* r61: GL_FRONT_AND_BACK descarta todo polígono (también en modo línea); mapeaba a MTLCullModeNone y dibujaba todo.
     * Gemelos VK (cull_both en pre_draw) y NVN ya saltaban el draw. Puntos/líneas no tienen caras: no se descartan. */
    /* r62: GL_RASTERIZER_DISCARD (core 3.0) caía en el RED de cap y rasterizaba igual; sin transform feedback ni
     * escrituras de shader en esta capa, saltar el draw es exacto (gemelos VK rasterizationEnabled=NO, NVN OP_RAST_DISCARD). */
    if (S.rast_discard) return 0;
    if (S.cull && S.cull_face == GL_FRONT_AND_BACK &&
        (g_dl_mode == GL_TRIANGLES || g_dl_mode == GL_TRIANGLE_STRIP || g_dl_mode == GL_TRIANGLE_FAN || g_dl_mode == GL_QUADS ||
         g_dl_mode == 8 || g_dl_mode == 9)) return 0;   /* r191 (02-4): QUAD_STRIP/POLYGON (prim_of los sirve como triangulos) se dibujaban enteros con cull FRONT_AND_BACK */
    prog_t *p = S.prog ? prog_of(S.prog) : g_ctx_fixed ? ff_prog() : NULL;   // no program current: OpenGL 1.x's fixed pipeline (Fixed function), where the context has it
    if (!p || !p->linked) { g_sk_prog++; RED1("draw with no usable program (%u)", S.prog); return 0; }
    if (!pass_ensure()) { g_sk_pass++; return 0; }
    pkey_t k; memset(&k, 0, sizeof k);
    vao_t *v = cur_vao(); const shinfo *vs = p->si[0];
    int na = vs->na;   /* r173 (02-5): vs->na releido en los dos bucles de atributos por draw */
    id<MTLBuffer> cbuf[16] = {nil}; size_t coff[16] = {0};
    for (int i = 0; i < na; i++) {
        int s = vs->a[i].slot, am = p->amap[s]; vattr_t *a = &v->a[am]; const vbind_t *vb = vb_of(v, am);   /* r168 (02-9): p->amap[s] en el atributo, el binding y cada RED de la vuelta */
        if (!a->on) continue;
        vkey_set(&k, s, a, vb);
        GLsizei vstride = vb->stride;   /* r169 (02-5): vb->stride leido cinco veces por atributo y draw */
        if (p == &g_ffp && vb->client && vstride > 0 && vstride <= UINT16_MAX - 3)
            k.stride[s] = (uint16_t)((vstride + 3) & ~3);
        if (!k.vf[s] || vstride > 2048 || (k.stride[s] & 3)) { RED1("vertex attribute %d: type %#x size %d stride %d not mapped", am, a->type, a->size, vstride); return 0; }   /* r58: stride >2048 (y el truncado a uint16 de vkey_set, p. ej. 65540->4) llegaba al layout Metal; VK anuncia 2048 */
        buf_t *b = vb->buf.obj;
        /* r45: offset guardado en el VAO sin revalidar contra el buffer
         * actual (encogido con glBufferData tras el AttribPointer, o
         * BindVertexBuffer con offset enorme/negativo): setVertexBuffer
         * recibía un offset fuera del MTLBuffer (excepción Metal). */
        NSUInteger mblen = b && b->mb ? b->mb.length : 0;   /* r168 (02-9): b->mb.length tres veces en la cota y el RED */
        if (b && b->mb && (vb->off >= mblen || a->rel >= mblen - vb->off)) { g_sk_attr++; RED1("vertex attribute %d offset %llu+%u outside its buffer %llu", am, (unsigned long long)vb->off, a->rel, (unsigned long long)mblen); return 0; }
        if (b && b->mb) continue;   // a vertex buffer: bound as it is
        if (vb->buf.name) { g_sk_attr++; RED1("vertex attribute %d reads a buffer with no data (%u)", am, vb->buf.name); return 0; }
        if (!vb->client) { g_sk_attr++; RED1("vertex attribute %d reads a binding with no buffer", am); return 0; }   // GL leaves such a read undefined
        // Client memory: GL lets the game keep the vertices in its own array, Metal needs a buffer, so copy the span this draw touches into a
        // transient block (GameMaker's runner draws every sprite and the screen composite through such arrays). The block keeps vertex i at i * stride from
        // its start, as the array does, so the draw's own first vertex, indices and base vertex read the same vertices; only lo..hi is copied. A per-instance
        // attribute (divisor d) is read by instance: elements 0 .. ceil(instances / d)
        {   draw_span();
            int64_t lo = vb->div ? 0 : g_dl_first, hi = vb->div ? (int64_t)g_dl_base_inst + (g_dl_inst + (int64_t)vb->div - 1) / vb->div + 1 : g_dl_vend;   /* r64: el atributo por instancia lee desde baseInstance */ if (hi - lo < 1) hi = lo + 1;
            size_t stride = k.stride[s], esz = (size_t)a->size * (size_t)vtype_bytes(a->type);
            size_t len = lo < 0 ? 0 : (size_t)lo * stride + (size_t)(hi - lo - 1) * stride + esz;
            if (!esz || lo < 0 || len > (128u << 20)) { g_sk_attr++; RED1("vertex attribute %d: client array vertices %lld..%lld (%zu bytes) out of range", am,   /* r169 (02-5): p->amap[s] que quedaba en este RED */ (long long)lo, (long long)hi, len); return 0; }
            size_t off; id<MTLBuffer> mb = arena_alloc(len, &off);
            uint8_t *dst = (uint8_t *)mb.contents + off;
            uint64_t src = vb->off + a->rel;   /* r132: array cliente guest, copia por el kernel */
            int rd = 0;
            if (stride == (size_t)vb->stride) rd = plat_mem_read(src + (uint64_t)lo * stride, dst + (size_t)lo * stride, len - (size_t)lo * stride);
            else for (size_t i = (size_t)lo; i < (size_t)hi && !rd; i++) rd = plat_mem_read(src + (uint64_t)i * (size_t)vb->stride, dst + i * stride, esz);
            if (rd) { g_sk_attr++; RED1("vertex attribute %d: client array unreadable", am); return 0; }   /* r173 (02-5): p->amap[s] que quedaba en este RED (am ya es ese indice) */
            cbuf[s] = mb; coff[s] = off;   // bound below
        }
    }
    for (int i = 0; i < NGL_COLORS; i++) { __auto_type cpf_i = P.cpf[i]; if (cpf_i) {   /* r63: blend por attachment; r175 (02-1): P.cpf[i]/S.blend[i] leidos dos veces por attachment y draw */
        int blend_i = S.blend[i];
        k.cpf[i] = (uint32_t)cpf_i; k.mask[i] = S.cmask[i]; k.blend[i] = blend_i;
        if (blend_i) { k.bsrc[i] = bcode(S.bsrc[i]); k.bdst[i] = bcode(S.bdst[i]); k.bsa[i] = bcode(S.bsa[i]); k.bda[i] = bcode(S.bda[i]); k.eqc[i] = beq_of(S.eqc[i]); k.eqa[i] = beq_of(S.eqa[i]); }
    } }
    k.dpf = (uint32_t)P.dpf; k.spf = (uint32_t)P.spf; k.samples = (uint8_t)P.samples; k.a2c = S.a2c; k.a2one = S.a2one;   /* r60/r61/r63 */
    id<MTLRenderPipelineState> pso = pso_get(p, &k);
    if (!pso) { g_sk_pso++; return 0; }
    id<MTLRenderCommandEncoder> e = g_enc;
    if ((__bridge void *)pso != E.pso) { E.pso = (__bridge void *)pso; [e setRenderPipelineState:pso]; }
    enc_state();
    if (vs->clip) {
        uint32_t mask = 0;
        for (int i = 0; i < NCLIP; i++) mask |= (uint32_t)S.clip[i] << i;
        [e setVertexBytes:&mask length:sizeof mask atIndex:1];   // mask_clip_distances in gl_shaders.py
    }
    for (int i = 0; i < na; i++) {   /* r173 (02-5) */
        int s = vs->a[i].slot, gi = p->amap[s]; vattr_t *a = &v->a[gi];
        int aon = a->on;   /* r173 (02-5): a->on leido dos veces por atributo */
        if (aon && cbuf[s]) [e setVertexBuffer:cbuf[s] offset:coff[s] atIndex:30 - s];
        else if (aon) { const vbind_t *vb = vb_of(v, gi); buf_t *b = vb->buf.obj; b->use = g_serial; [e setVertexBuffer:b->mb offset:vb->off + a->rel atIndex:30 - s]; }
        else [e setVertexBytes:p == &g_ffp ? ff_current(gi) : S.va[gi] length:16 atIndex:30 - s];
    }
    if (p == &g_ffp) ff_bind(); else bind_uniforms_textures(p);
    g_n_draw++;
    // DM_GL_DRAWLOG=<n>[:<seconds>]: the first n draws after <seconds> of run time (default 0) with their target, viewport, scissor box and program
    // (a port's first question is where its draws go: a picture that stays black while the game keeps drawing is usually a target or a viewport, not a shader)
    { static long lim = -1, start_at; static double t0; static long n;
      /* r138 (03-6): atol aceptaba "10junk", un negativo de inicio
       * y un enorme es UB. Exacto <n>[:<s>], 0..1000000 / 0..86400;
       * invalido en rojo y apagado, sin ecoar el valor. */
      if (lim < 0) { const char *e = getenv("DM_GL_DRAWLOG"); lim = 0; start_at = 0;
          if (e && strnlen(e, 257) > 256) e = "largo";   /* r198 (03-4): idem; cae al [RED] de invalido como la basura */
          /* r152 (03-9): vista recortada; " 10\r\n" salia invalido */
          if (e) { while (*e == ' ' || *e == '\t' || *e == '\r' || *e == '\n') e++; }
          size_t en = e ? strlen(e) : 0;
          while (en && (e[en - 1] == ' ' || e[en - 1] == '\t' || e[en - 1] == '\r' || e[en - 1] == '\n')) en--;
          if (en) { char *fin = NULL, *fin2 = NULL; long v = strtol(e, &fin, 10), w = 0;
              int ok = fin != e && v >= 0 && v <= 1000000 && (fin == e + en || *fin == ':');
              if (ok && *fin == ':') { w = strtol(fin + 1, &fin2, 10); ok = fin2 != fin + 1 && fin2 == e + en && w >= 0 && w <= 86400; }
              if (ok) { lim = v; start_at = w; }
              else GLOG("[RED] DM_GL_DRAWLOG: want <n>[:<seconds>]; off"); }
          t0 = now_ns() / 1e9; }
      if (n < lim && now_ns() / 1e9 - t0 >= (double)start_at) { int lv = 0, sl = 0; id<MTLTexture> t = fb_color(S.fb, 0, &lv, &sl); n++;
          const shinfo *vsi = p->si[0];
          fb_t *fbt = fb_of(S.fb);
          GLOG("draw %ld: framebuffer %u (colour tex %u) target %ux%u viewport %d,%d %dx%d scissor %d,%d %dx%d program %u blend %d mode %#x %s %d x%d",
               (long)n, S.fb, fbt && fbt->draw[0] ? fbt->col[fbt->draw[0] - 1].name : 0, t ? (unsigned)t.width : 0, t ? (unsigned)t.height : 0,
               S.vp[0], S.vp[1], S.vp[2], S.vp[3], S.sc[0], S.sc[1], S.sc[2], S.sc[3],
               S.prog, S.blend[0], (unsigned)g_dl_mode, g_dl_elems ? "indexed" : "array", g_dl_n, g_dl_inst);
          { static uint32_t dumped[32]; static int ndumped; int seen = 0; for (int k = 0; k < ndumped; k++) if (dumped[k] == p->serial) seen = 1;
            if (!seen && ndumped < 32) { dumped[ndumped++] = p->serial;
                GLOG("program %u blocks: vertex slot %d size %u, fragment slot %d size %u; %d uniforms:", p->serial, p->si[0]->ub_slot, p->si[0]->ub_size, p->si[1]->ub_slot, p->si[1]->ub_size, p->nu);
                for (int k = 0; k < p->nu; k++) GLOG("   uniform %s type %u count %u unit %d (offset vertex %d fragment %d)", p->u[k].name, p->u[k].type, p->u[k].count, p->u[k].unit, p->u[k].off[0], p->u[k].off[1]); } }
          // The textures the samplers point at: a full-screen composite of a 1280x720 surface must show that size in unit 0
          { char line[512] = ""; size_t o = 0;
            for (int i = 0; i < 16 && o + 1 < sizeof line; i++) { GLuint tn = S.units[i].t2d.name; tex_t *t = S.units[i].t2d.obj; if (!t || !t->tex) continue;
              int w = snprintf(line + o, sizeof line - o, "%s%d: tex %u %ux%u fmt %lu", o ? ", " : "", i, tn, (unsigned)t->tex.width, (unsigned)t->tex.height, (unsigned long)t->tex.pixelFormat);   // r50: snprintf devuelve la longitud sin truncar; sumar w tal cual pasaba o del buffer y la siguiente escritura envolvía sizeof-o
              if (w > 0) o += (size_t)w < sizeof line - o ? (size_t)w : sizeof line - o - 1; }
            GLOG("   samplers %s", line); }
          // The first three vertices of every active attribute: where a black frame's quads actually are and which part of a texture they read
          { vao_t *va = cur_vao();
            for (int i = 0; i < vsi->na && i < 8; i++) { int s = vsi->a[i].slot, gi = p->amap[s]; vattr_t *a = &va->a[gi]; const vbind_t *vb = vb_of(va, gi);
              if (!a->on || a->size < 1 || a->size > 4) continue;
              buf_t *b = vb->buf.obj; uint64_t at = vb->off + a->rel;
              const uint8_t *base = b && b->mb ? (const uint8_t *)b->mb.contents + at : NULL;   /* r132: cliente guest no se lee en sitio ni en el log */
              if (!base && !vb->client) { GLOG("   attribute %d: no data", gi); continue; }
              size_t st = (size_t)vb->stride;
              char v[3][64]; for (int k = 0; k < 3; k++) { float fv[4] = {0}; const float *f = fv;
                if (base) memcpy(fv, base + k * st, (size_t)a->size * 4);
                else if (plat_mem_read(at + (uint64_t)k * st, fv, (size_t)a->size * 4)) { /* ilegible: ceros en el log */ }
                size_t o = (size_t)snprintf(v[k], sizeof v[k], "(");
                for (int c = 0; c < a->size && c < 4 && o + 1 < sizeof v[k]; c++) { int w = snprintf(v[k] + o, sizeof v[k] - o, "%s%.4f", c ? " " : "", f[c]);   // r50: un float guest enorme en %.4f pasa de 64 y envolvía el tamaño siguiente
                  if (w > 0) o += (size_t)w < sizeof v[k] - o ? (size_t)w : sizeof v[k] - o - 1; }
                if (o + 1 < sizeof v[k]) snprintf(v[k] + o, sizeof v[k] - o, ")"); }
              GLOG("   attribute %d: size %d type %#x stride %zu %s, first 3 vertices %s %s %s", gi, a->size, a->type, st, vb->buf.name ? "buffer" : "client memory", v[0], v[1], v[2]); } } } }

    return 1;
}
static MTLPrimitiveType prim_of(GLenum m, int *conv) {
    *conv = 0;
    switch (m) {
        case GL_POINTS: return MTLPrimitiveTypePoint; case GL_LINES: return MTLPrimitiveTypeLine; case GL_LINE_STRIP: return MTLPrimitiveTypeLineStrip;
        case GL_TRIANGLES: return MTLPrimitiveTypeTriangle; case GL_TRIANGLE_STRIP: return MTLPrimitiveTypeTriangleStrip;
        case GL_LINE_LOOP: *conv = 1; return MTLPrimitiveTypeLineStrip;
        case GL_TRIANGLE_FAN: *conv = 2; return MTLPrimitiveTypeTriangle;
        case GL_QUADS: *conv = 3; return MTLPrimitiveTypeTriangle;
        case 8: *conv = 4; return MTLPrimitiveTypeTriangle;   /*r71 QUAD_STRIP*/
        case 9: *conv = 2; return MTLPrimitiveTypeTriangle;   /*r71 POLYGON=fan*/
    }
    RED1("primitive mode %#x not implemented", m); *conv = -1; return MTLPrimitiveTypeTriangle;
}
// Indices of a mode Metal does not have (line loop, triangle fan, quads) as a list, from the given indices (or 0 … n−1); returns the new count
static uint32_t idx_convert(int conv, const uint32_t *in, uint32_t n, uint32_t base, uint32_t *out) {
    uint32_t m = 0;
#define IX(i) (in ? in[i] : base + (i))
    if (conv == 1) { for (uint32_t i = 0; i < n; i++) out[m++] = IX(i); if (n) out[m++] = IX(0); }
    else if (conv == 2) for (uint32_t i = 2; i < n; i++) { out[m++] = IX(0); out[m++] = IX(i - 1); out[m++] = IX(i); }
    else if (conv == 3) for (uint32_t i = 0; i + 3 < n; i += 4) { out[m++] = IX(i); out[m++] = IX(i + 1); out[m++] = IX(i + 2); out[m++] = IX(i); out[m++] = IX(i + 2); out[m++] = IX(i + 3); }
    else if (conv == 4) for (uint32_t i = 0; i + 3 < n; i += 2) { out[m++] = IX(i); out[m++] = IX(i + 1); out[m++] = IX(i + 2); out[m++] = IX(i + 2); out[m++] = IX(i + 1); out[m++] = IX(i + 3); }   /*r71*/
#undef IX
    return m;
}
static void draw_arrays(GLenum mode, GLint first, GLsizei count, GLsizei inst, GLuint base_inst) {
    if (first < 0 || count < 0 || inst < 0) { gl_error(GL_INVALID_VALUE); return; }   /*r71*/
    if (!count || !inst) return;
    g_dl_mode = mode; g_dl_n = count; g_dl_inst = inst; g_dl_base_inst = base_inst; g_dl_elems = 0; g_dl_first = first; g_dl_vend = (int64_t)first + count; g_dl_idx = NULL;
    @autoreleasepool {
        int conv; MTLPrimitiveType pt = prim_of(mode, &conv);
        if (conv < 0) { if (mode > 14) gl_error(GL_INVALID_ENUM); return; }   /*r71: 10-14 adjacency/patches validos no impl.*/
        if (!draw_setup()) return;
        if (!conv) { [g_enc drawPrimitives:pt vertexStart:first vertexCount:count instanceCount:inst baseInstance:base_inst]; return; }
        if (count > (128u << 20) / 24) { RED1("glDrawArrays converted mode with %d vertices: skipped", count); return; }   /* r47: count guest dimensionaba la arena (hasta 48 GiB) sin cota; el span cliente sí capaba a 128 MiB */
        size_t off; id<MTLBuffer> b = arena_alloc((size_t)count * 6 * 4 + 16, &off);
        uint32_t n = idx_convert(conv, NULL, count, first, (uint32_t *)((uint8_t *)b.contents + off));
        if (n) [g_enc drawIndexedPrimitives:pt indexCount:n indexType:MTLIndexTypeUInt32 indexBuffer:b indexBufferOffset:off instanceCount:inst baseVertex:0 baseInstance:base_inst];
    }
}
// base: added to every index (glDrawElementsBaseVertex: LÖVE draws its batched quads with one shared index buffer so)
static void draw_elements_span(GLenum mode, GLsizei count, int isz, const uint8_t *src, buf_t *eb, uintptr_t io, GLint base, GLsizei inst) {
    @autoreleasepool {
        int conv; MTLPrimitiveType pt = prim_of(mode, &conv);
        if (conv < 0) { if (mode > 14) gl_error(GL_INVALID_ENUM); return; }   /*r71*/
        g_dl_mode = mode; g_dl_n = count; g_dl_inst = inst; g_dl_elems = 1;   /* g_dl_base_inst lo pone draw_elements */ g_dl_first = base; g_dl_idx = src; g_dl_isz = isz; g_dl_spanned = 0;   // draw_span reads them
        if (!draw_setup()) return;
        if (!conv && isz > 1 && eb && io % 4 == 0) {   // the game's own index buffer
            eb->use = g_serial;
            [g_enc drawIndexedPrimitives:pt indexCount:count indexType:isz == 4 ? MTLIndexTypeUInt32 : MTLIndexTypeUInt16 indexBuffer:eb->mb indexBufferOffset:io
                           instanceCount:inst baseVertex:base baseInstance:g_dl_base_inst];
            return;
        }
        // client indices, 8-bit indices, an unaligned offset or a converted mode: 32-bit indices in transient memory
        if (count > (128u << 20) / (conv ? 24 : 4)) { RED1("glDrawElements with %d indices through transient memory: skipped", count); return; }   /* r47: como draw_arrays; la vía directa del index buffer no pasa por aquí */
        size_t off; id<MTLBuffer> b = arena_alloc((size_t)count * 4 * (conv ? 6 : 1) + 16, &off);
        uint32_t *tmp = conv ? malloc((size_t)count * 4) : (uint32_t *)((uint8_t *)b.contents + off);
        /* r157 (02-9): malloc sin comprobar (hasta ~22 MiB con el
         * tope de count): OOM escribia tmp[i] en NULL. */
        if (!tmp) { RED1("glDrawElements: out of memory converting %d indices", count); return; }
        for (GLsizei i = 0; i < count; i++) tmp[i] = idx_read(src, isz, i);
        uint32_t n = count;
        if (conv) { n = idx_convert(conv, tmp, count, 0, (uint32_t *)((uint8_t *)b.contents + off)); free(tmp); }
        if (n) [g_enc drawIndexedPrimitives:pt indexCount:n indexType:MTLIndexTypeUInt32 indexBuffer:b indexBufferOffset:off instanceCount:inst baseVertex:base baseInstance:g_dl_base_inst];
    }
}
static void draw_elements(GLenum mode, GLsizei count, GLenum type, const void *indices, GLint base, GLsizei inst, GLuint base_inst) {
    if (count < 0 || inst < 0) { gl_error(GL_INVALID_VALUE); return; }   /*r71*/
    if (type != GL_UNSIGNED_BYTE && type != GL_UNSIGNED_SHORT && type != GL_UNSIGNED_INT) { gl_error(GL_INVALID_ENUM); return; }   /*r71: antes se leia como ubyte*/
    if (!count || !inst) return;
    g_dl_base_inst = base_inst;
    buf_t *eb = cur_vao()->ebo.obj;
    uintptr_t io = (uintptr_t)indices;
    int isz = type == GL_UNSIGNED_INT ? 4 : type == GL_UNSIGNED_SHORT ? 2 : 1;
    if (eb && (!eb->mb || io > eb->size || (size_t)count > (eb->size - io) / isz)) { RED1("glDrawElements: indices outside their buffer"); return; }
    r132_snap_t r132_idx __attribute__((cleanup(r132_snap_done))) = {0};   /* r132: indices cliente guest copiados; con EBO es offset */
    if (!eb && ((size_t)count > (128u << 20) / (size_t)isz || !r132_snap_in(&r132_idx, indices, (size_t)count * (size_t)isz))) { RED1("glDrawElements: client indices unreadable or too many"); return; }
    const uint8_t *src = eb ? (const uint8_t *)eb->mb.contents + io : (const uint8_t *)r132_idx.host;
    if (!src) { RED1("glDrawElements: indices outside their buffer"); return; }
    if (!S.restart && !S.restart_fixed) {
        draw_elements_span(mode, count, isz, src, eb, io, base, inst);
        return;
    }
    /* r62: el restart fijo se saltaba el troceado fiándolo al nativo de Metal, que solo reinicia strips y solo con
     * el índice del tipo del buffer: en listas (triángulos/líneas/puntos/fan/quads) y con índices de 8 bits
     * convertidos a 32, el marcador 0xff/0xffff se leía como vértice y desplazaba el agrupado. Trocear siempre. */
    GLuint ridx = S.restart_fixed ? (isz == 4 ? 0xffffffffu : isz == 2 ? 0xffffu : 0xffu) : S.restart_index;
    // The restart index is compared before baseVertex. Every span starts a new primitive, including for converted modes.
    /* r175 (02-4): idx_read ramificaba por isz en cada indice del
     * barrido de restart, por draw; un bucle por ancho, mismos
     * tramos en el mismo orden (como draw_span en r174 (02-5)). */
    GLsizei first = 0;
#define RESTART_SCAN(T) for (GLsizei i = 0; i < count; i++) { \
        if ((GLuint)((const T *)src)[i] != ridx) continue; \
        if (i > first) draw_elements_span(mode, i - first, isz, src + (size_t)first * isz, eb, io + (size_t)first * isz, base, inst); \
        first = i + 1; }
    if (isz == 4) { RESTART_SCAN(uint32_t) }
    else if (isz == 2) { RESTART_SCAN(uint16_t) }
    else { RESTART_SCAN(uint8_t) }
#undef RESTART_SCAN
    if (first < count) draw_elements_span(mode, count - first, isz, src + (size_t)first * isz, eb, io + (size_t)first * isz, base, inst);
}
GLB(glDrawArrays, void, GLenum mode, GLint first, GLsizei count) { draw_arrays(mode, first, count, 1, 0); }
GLB(glDrawArraysInstanced, void, GLenum mode, GLint first, GLsizei count, GLsizei inst) { draw_arrays(mode, first, count, inst, 0); }
GLB(glDrawElements, void, GLenum mode, GLsizei count, GLenum type, const void *indices) { draw_elements(mode, count, type, indices, 0, 1, 0); }
// The range is the caller's bound on the indices. Client arrays already use the actual index span in draw_elements.
GLB(glDrawRangeElements, void, GLenum mode, GLuint start, GLuint end, GLsizei count, GLenum type, const void *indices) {
    if (end < start || count < 0) { gl_error(GL_INVALID_VALUE); return; }
    draw_elements(mode, count, type, indices, 0, 1, 0);
}
GLB(glDrawRangeElementsBaseVertex, void, GLenum mode, GLuint start, GLuint end, GLsizei count, GLenum type, const void *indices, GLint base) {
    if (end < start || count < 0) { gl_error(GL_INVALID_VALUE); return; }
    draw_elements(mode, count, type, indices, base, 1, 0);
}
GLB(glDrawElementsBaseVertex, void, GLenum mode, GLsizei count, GLenum type, const void *indices, GLint base) { draw_elements(mode, count, type, indices, base, 1, 0); }
GLB(glDrawElementsInstanced, void, GLenum mode, GLsizei count, GLenum type, const void *indices, GLsizei inst) { draw_elements(mode, count, type, indices, 0, inst, 0); }
GLB(glDrawElementsInstancedBaseVertex, void, GLenum mode, GLsizei count, GLenum type, const void *indices, GLsizei inst, GLint base) { draw_elements(mode, count, type, indices, base, inst, 0); }
/* r64: BaseInstance (core 4.2) y MultiDraw (core 1.4/3.1) no existían: eglGetProcAddress devolvía nulo a un guest que no
 * comprueba porque es core (los alias EXT sí apuntaban a estos nombres). Gemelos VK (firstInstance) y NVN (base_instance)
 * ya servían; Metal toma baseInstance tal cual. */
GLB(glDrawArraysInstancedBaseInstance, void, GLenum mode, GLint first, GLsizei count, GLsizei inst, GLuint base_inst) { draw_arrays(mode, first, count, inst, base_inst); }
GLB(glDrawElementsInstancedBaseInstance, void, GLenum mode, GLsizei count, GLenum type, const void *indices, GLsizei inst, GLuint base_inst) { draw_elements(mode, count, type, indices, 0, inst, base_inst); }
GLB(glDrawElementsInstancedBaseVertexBaseInstance, void, GLenum mode, GLsizei count, GLenum type, const void *indices, GLsizei inst, GLint base, GLuint base_inst) { draw_elements(mode, count, type, indices, base, inst, base_inst); }
GLB(glMultiDrawArrays, void, GLenum mode, const GLint *first, const GLsizei *count, GLsizei n) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_snap_t r132_s1 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(r132_bytes(n,sizeof *first,1<<20)); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, first, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 { int64_t r132_n1 = (int64_t)(r132_bytes(n,sizeof *count,1<<20)); if (r132_n1 < 0 || !r132_snap_in(&r132_s1, count, (size_t)r132_n1)) { gl_error(GL_INVALID_VALUE); return; } }
 first = (__typeof__(first))r132_s0.host;
 count = (__typeof__(count))r132_s1.host;

    if (n < 0 || (n && (!first || !count))) { gl_error(GL_INVALID_VALUE); return; }
    for (GLsizei i = 0; i < n; i++) draw_arrays(mode, first[i], count[i], 1, 0);
}
GLB(glMultiDrawElements, void, GLenum mode, const GLsizei *count, GLenum type, const void *const *indices, GLsizei n) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_snap_t r132_s1 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(r132_bytes(n,sizeof *count,1<<20)); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, count, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 { int64_t r132_n1 = (int64_t)(r132_bytes(n,sizeof *indices,1<<20)); if (r132_n1 < 0 || !r132_snap_in(&r132_s1, indices, (size_t)r132_n1)) { gl_error(GL_INVALID_VALUE); return; } }
 count = (__typeof__(count))r132_s0.host;
 indices = (__typeof__(indices))r132_s1.host;

    if (n < 0 || (n && (!count || !indices))) { gl_error(GL_INVALID_VALUE); return; }
    for (GLsizei i = 0; i < n; i++) draw_elements(mode, count[i], type, indices[i], 0, 1, 0);
}
GLB(glMultiDrawElementsBaseVertex, void, GLenum mode, const GLsizei *count, GLenum type, const void *const *indices, GLsizei n, const GLint *base) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_snap_t r132_s1 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_snap_t r132_s2 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(r132_bytes(n,sizeof *count,1<<20)); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, count, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 { int64_t r132_n1 = (int64_t)(r132_bytes(n,sizeof *indices,1<<20)); if (r132_n1 < 0 || !r132_snap_in(&r132_s1, indices, (size_t)r132_n1)) { gl_error(GL_INVALID_VALUE); return; } }
 { int64_t r132_n2 = (int64_t)(r132_bytes(n,sizeof *base,1<<20)); if (r132_n2 < 0 || !r132_snap_in(&r132_s2, base, (size_t)r132_n2)) { gl_error(GL_INVALID_VALUE); return; } }
 count = (__typeof__(count))r132_s0.host;
 indices = (__typeof__(indices))r132_s1.host;
 base = (__typeof__(base))r132_s2.host;

    if (n < 0 || (n && (!count || !indices || !base))) { gl_error(GL_INVALID_VALUE); return; }
    for (GLsizei i = 0; i < n; i++) draw_elements(mode, count[i], type, indices[i], base[i], 1, 0);
}

// ---------- Clears ----------
static uint8_t draw_colors(void) {
    if (!S.fb) return S.default_draw != 0;
    fb_t *f = fb_of(S.fb);
    uint8_t active = 0;
    if (f) for (int i = 0; i < NGL_COLORS; i++) { uint8_t di = f->draw[i]; if (di && f->col[di - 1].kind) active |= 1u << i; }   /* r176 (02-3): f->draw[i] dos veces por attachment en cada clear */
    return active;
}
static void clear_quad(int bits, const double *color, unsigned cmask) {
    @autoreleasepool {
        static __strong id<MTLRenderPipelineState> cache[16]; static uint64_t ck[16]; static int nc;
        static uint64_t cuse[16], fuse[16], ctick;   /* r260 (03-3): sellos LRU, ver abajo */
        /* r151 (02-3): con la cache llena, la clave 17 en adelante
         * recompilaba su PSO en cada clear (no se guardaba), y una
         * que falla se reintentaba en cada clear. Rotacion al
         * llenarse y claves fallidas recordadas en anillo. */
        static uint64_t fk[16]; static int nfk;
        MTLPixelFormat pf = P.cpf[0];
        uint64_t key = (uint64_t)pf | (uint64_t)P.dpf << 16 | (uint64_t)P.spf << 32 | (uint64_t)cmask << 48 | (uint64_t)P.samples << 52;   /* r60 */
        id<MTLRenderPipelineState> pso = nil;
        /* r153 (02-3): escaneo entero de las 16 claves por clear
         * (sin break) y de las fallidas; ultimo acierto primero. */
        static int last = -1;
        /* r260 (03-3): gemelos de sampler/DSS de r256 (03-3) sin
         * cerrar: el PSO de clear (16), su anillo de fallos (16,
         * compartiendo next_slot con la cache) y el DSS de clear
         * (32, abajo) expulsaban round-robin sin mirar uso: un
         * barrido de claves frias sacaba la caliente y al volver
         * se recompilaba el PSO (o se reintentaba el fallo) en
         * cada clear. Sello de uso y fuera el menos usado, como
         * r256; mismas cotas. */
        if (last >= 0 && last < nc && ck[last] == key) { pso = cache[last]; cuse[last] = ++ctick; }
        if (!pso) for (int i = 0; i < nc; i++) if (ck[i] == key) { pso = cache[i]; last = i; cuse[i] = ++ctick; break; }
        if (!pso) for (int i = 0; i < nfk; i++) if (fk[i] == key) { fuse[i] = ++ctick; return; }
        if (!pso && util_lib()) {   /* r228 (02-1) */
            MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
            pd.vertexFunction = [g_util newFunctionWithName:@"clr_vs"];
            pd.fragmentFunction = [g_util newFunctionWithName:pf ? (color_is_uint(pf) ? @"clr_fs_uint" : @"clr_fs") : @"clr_fs_none"];
            pd.colorAttachments[0].pixelFormat = pf;
            pd.colorAttachments[0].writeMask = mtl_color_mask(cmask);
            pd.depthAttachmentPixelFormat = P.dpf; pd.stencilAttachmentPixelFormat = P.spf;
            pd.rasterSampleCount = P.samples ? P.samples : 1;   /* r60 */
            NSError *err = nil; pso = [g_dev newRenderPipelineStateWithDescriptor:pd error:&err];
            if (!pso) { int slot; if (nfk < 16) slot = nfk++; else { slot = 0; for (int i = 1; i < 16; i++) if (fuse[i] < fuse[slot]) slot = i; }
                        fk[slot] = key; fuse[slot] = ++ctick; RED1("clear pipeline: %s", (err ? err.localizedDescription.UTF8String : NULL) ?: "no error given"); return; }   /* r151 (02-3); r260 (03-3) */
            if (nc < 16) { ck[nc] = key; cache[nc] = pso; cuse[nc] = ++ctick; last = nc; nc++; }
            else { int slot = 0; for (int i = 1; i < 16; i++) if (cuse[i] < cuse[slot]) slot = i;
                   ck[slot] = key; cache[slot] = pso; cuse[slot] = ++ctick; last = slot; }   /* r151 (02-3); r260 (03-3) */
        }
        if (!pso) return;
        int d_clr = ((bits & GL_DEPTH_BUFFER_BIT) && P.dpf) != 0;
        int s_clr = ((bits & GL_STENCIL_BUFFER_BIT) && P.spf) != 0;
        uint32_t dkey = ((uint32_t)d_clr << 10) | ((uint32_t)s_clr << 9) | (s_clr ? (uint32_t)(S.st[0].wmask & 0xff) : 0u);
        static __strong id<MTLDepthStencilState> dcache[32]; static uint32_t dck[32]; static int ndc;
        static uint64_t duse[32], dtick;   /* r260 (03-3): idem PSO de clear */
        static int dlast = -1;   /* r153 (02-3): idem DSS de clear */
        id<MTLDepthStencilState> dss = nil;
        if (dlast >= 0 && dlast < ndc && dck[dlast] == dkey) { dss = dcache[dlast]; duse[dlast] = ++dtick; }
        if (!dss) for (int i = 0; i < ndc; i++) if (dck[i] == dkey) { dss = dcache[i]; dlast = i; duse[i] = ++dtick; break; }
        if (!dss) {
            MTLDepthStencilDescriptor *dd = [MTLDepthStencilDescriptor new];
            if (d_clr) { dd.depthCompareFunction = MTLCompareFunctionAlways; dd.depthWriteEnabled = YES; }
            if (s_clr) {
                MTLStencilDescriptor *s = [MTLStencilDescriptor new]; s.stencilCompareFunction = MTLCompareFunctionAlways; s.depthStencilPassOperation = MTLStencilOperationReplace;
                s.writeMask = S.st[0].wmask & 0xff; dd.frontFaceStencil = s; dd.backFaceStencil = s;
            }
            dss = [g_dev newDepthStencilStateWithDescriptor:dd];
            /* r230 (02-5): el nil se cacheaba y todo clear parcial
             * de esa clave iba sin depth/stencil en silencio. */
            if (!dss) RED1("cannot make the clear depth / stencil state; retrying on next clear");
            else if (ndc < 32) { dck[ndc] = dkey; dcache[ndc] = dss; duse[ndc] = ++dtick; dlast = ndc; ndc++; }
            else { int slot = 0; for (int i = 1; i < 32; i++) if (duse[i] < duse[slot]) slot = i;
                   dck[slot] = dkey; dcache[slot] = dss; duse[slot] = ++dtick; dlast = slot; }   /* r151 (02-3); r260 (03-3) */
        }
        id<MTLRenderCommandEncoder> e = g_enc;
        [e setRenderPipelineState:pso]; [e setDepthStencilState:dss];
        [e setCullMode:MTLCullModeNone]; [e setTriangleFillMode:MTLTriangleFillModeFill]; [e setStencilReferenceValue:S.clear_s & 0xff];
        uint32_t pw = P.w, ph = P.h;   /* r176 (02-1): P.w/P.h y S.sc[0..1] releidos en cada cota del quad de clear parcial */
        [e setViewport:(MTLViewport){0, 0, pw, ph, 0, 1}];
        int sc[4] = {0, 0, (int)pw, (int)ph};
        if (S.scissor) {
            int scx = S.sc[0], scy = S.sc[1];
            int x0 = scx < 0 ? 0 : scx, y0 = scy < 0 ? 0 : scy; int64_t x1 = (int64_t)scx + S.sc[2], y1 = (int64_t)scy + S.sc[3];   /* r46: x+w desbordaba int */
            if (x1 > (int)pw) x1 = pw; if (y1 > (int)ph) y1 = ph;
            sc[0] = x0 < (int)pw ? x0 : (int)pw; sc[1] = y0 < (int)ph ? y0 : (int)ph; sc[2] = x1 > sc[0] ? x1 - sc[0] : 0; sc[3] = y1 > sc[1] ? y1 - sc[1] : 0;
        }
        [e setScissorRect:(MTLScissorRect){sc[0], sc[1], sc[2], sc[3]}];
        float z = (float)S.clear_d; [e setVertexBytes:&z length:4 atIndex:0];
        if (color_is_uint(pf)) {
            uint32_t c[4]; for (int i = 0; i < 4; i++) c[i] = color[i] != color[i] || color[i] <= 0 ? 0 : color[i] >= UINT32_MAX ? UINT32_MAX : (uint32_t)color[i];
            [e setFragmentBytes:c length:sizeof c atIndex:0];
        } else if (pf) { float c[4]; for (int i = 0; i < 4; i++) c[i] = (float)color[i]; [e setFragmentBytes:c length:sizeof c atIndex:0]; }
        query_count(0);   // this internal clear quad does not belong to a GL occlusion query
        [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        query_count(1);
        enc_reset();   // the next draw sets its own state again
    }
}
// Full clears become load actions. A partial colour clear uses a quad at one output at a time.
static void clear_buffers(GLbitfield mask, uint8_t colors, const double *color) {
    /* r176 (02-2): S.fb y S.sc[0..1] releidos en la cota de clear
     * completo y al guardar el pendiente, por glClear; clears_flush
     * restaura S.fb y pass_end no lo toca. */
    __auto_type sfb = S.fb; int scx = S.sc[0], scy = S.sc[1];
    uint32_t fw, fh; fb_size(sfb, &fw, &fh);
    int full = !S.scissor || (scx <= 0 && scy <= 0 && (int64_t)scx + S.sc[2] >= (int64_t)fw && (int64_t)scy + S.sc[3] >= (int64_t)fh);   /* r46 */
    int bits = mask & (GL_DEPTH_BUFFER_BIT | GL_STENCIL_BUFFER_BIT);
    if (!S.dmask) bits &= ~GL_DEPTH_BUFFER_BIT;
    if ((bits & GL_STENCIL_BUFFER_BIT) && (S.st[0].wmask & 0xff) != 0xff) full = 0;
    uint8_t active = draw_colors(); colors &= active;
    for (int i = 0; i < NGL_COLORS; i++) if (colors & (1u << i)) { uint8_t cm = S.cmask[i];   /* r176 (02-2) */
        if (!cm) colors &= ~(1u << i);
        else if (cm != 0xf) full = 0;
    }
    if (!bits && !colors) return;
    if (full) {
        if (g_pend_clear.bits && g_pend_clear.fb != sfb) clears_flush();   /* r176 (02-2) */
        if (P.open) pass_end();
        g_pend_clear.fb = sfb; g_pend_clear.bits |= bits; g_pend_clear.colors |= colors;
        if (bits & GL_DEPTH_BUFFER_BIT) g_pend_clear.d = S.clear_d;
        if (bits & GL_STENCIL_BUFFER_BIT) g_pend_clear.s = S.clear_s;
        if (colors) g_pend_clear.bits |= GL_COLOR_BUFFER_BIT;
        for (int i = 0; i < NGL_COLORS; i++) if (colors & (1u << i)) memcpy(g_pend_clear.c[i], color, sizeof g_pend_clear.c[i]);
        return;
    }
    if (active <= 1) {
        if (pass_ensure()) clear_quad(bits, color, colors ? S.cmask[0] : 0);
        return;
    }
    clears_flush(); pass_end();
    for (int i = 0; i < NGL_COLORS; i++) if (colors & (1u << i)) {
        pass_begin(i);
        if (P.open) { clear_quad(bits, color, S.cmask[i]); bits = 0; }
        pass_end();
    }
    if (bits) {
        pass_begin(NGL_COLORS);
        if (P.open) clear_quad(bits, color, 0);
        pass_end();
    }
}
GLB(glClear, void, GLbitfield mask) {   /*r70*/
    if (mask & ~(GL_COLOR_BUFFER_BIT | GL_DEPTH_BUFFER_BIT | GL_STENCIL_BUFFER_BIT | 0x80u)) { gl_error(GL_INVALID_VALUE); return; }
    if (mask & 0x80u) RED1("glClear(GL_ACCUM_BUFFER_BIT): no accumulation buffer");
    double c[4] = {S.clear_c[0], S.clear_c[1], S.clear_c[2], S.clear_c[3]}; clear_buffers(mask, mask & GL_COLOR_BUFFER_BIT ? UINT8_MAX : 0, c);
}
static float fin_f(float x) { uint32_t b; memcpy(&b, &x, 4); return (b & 0x7fffffff) > 0x7f800000 ? 0 : x > 1e30f ? 1e30f : x < -1e30f ? -1e30f : x; }   /*r72+r81: NaN por bits (x!=x se borra con finite-math-only)*/
/* r198 (02-4): isfinite/isnan/isinf se pliegan con
 * finite-math-only (nota de r197 (02-10)): el resto de
 * guardas de GL (matriz, frustum, ufloat) por bits. El CI
 * prohibe el flag, pero la guarda no debe depender de eso. */
static int fin_d(double x) { uint64_t b; memcpy(&b, &x, 8); return (b & 0x7fffffffffffffffULL) < 0x7ff0000000000000ULL; }
static int fin_fl(float x) { uint32_t b; memcpy(&b, &x, 4); return (b & 0x7fffffffu) < 0x7f800000u; }
static int nan_d(double x) { uint64_t b; memcpy(&b, &x, 8); return (b & 0x7fffffffffffffffULL) > 0x7ff0000000000000ULL; }
/* r189 (02-2): cast float->GLint de NaN o fuera de rango es UB en C;
 * saturar como ya hacia glPixelStoref (r73). Dentro de rango, el
 * mismo truncado de siempre. */
static GLint glint_f(float x) { float f = fin_f(x); return f >= 2147483648.f ? INT_MAX : f < -2147483648.f ? INT_MIN : (GLint)f; }
static GLuint gluint_f(float x) { float f = fin_f(x); return f <= 0 ? 0 : f >= 4294967296.f ? UINT32_MAX : (GLuint)f; }   /* r193 (02-1) */
/* r251 (03-3): gemelos double para el getter de textura/sampler,
 * que ahora viaja en double (ver samp_get). */
static GLint glint_d(double x) { return nan_d(x) ? 0 : x >= 2147483648.0 ? INT_MAX : x < -2147483648.0 ? INT_MIN : (GLint)x; }
static GLuint gluint_d(double x) { return !(x > 0) ? 0 : x >= 4294967296.0 ? UINT32_MAX : (GLuint)x; }
static float nan_f(float x, float dflt) { uint32_t b; memcpy(&b, &x, 4); return (b & 0x7fffffff) > 0x7f800000 ? dflt : x; }   /* r189 (02-8): NaN por bits, como fin_f */
GL(glClearColor, void, GLfloat r, GLfloat g, GLfloat b, GLfloat a) { S.clear_c[0] = fin_f(r); S.clear_c[1] = fin_f(g); S.clear_c[2] = fin_f(b); S.clear_c[3] = fin_f(a); }
/* r197 (02-10): d != d se borra con finite-math-only (como
 * fin_f/nan_f ya documentan): el NaN pasaba a clearDepth.
 * Test de bits, NaN al fondo (1) como antes. */
static double clear_depth_d(double d) { uint64_t b; memcpy(&b, &d, 8); return (b & 0x7fffffffffffffffULL) > 0x7ff0000000000000ULL || d > 1 ? 1 : d < 0 ? 0 : d; }
GL(glClearDepth, void, GLdouble d) { S.clear_d = clear_depth_d(d); }   /* r57: NaN slipped past both comparisons into clearDepth */
GL(glClearDepthf, void, GLfloat d) { S.clear_d = clear_depth_d(d); }
GL(glClearStencil, void, GLint s) { S.clear_s = s; }
static float clamp01(double x) { uint64_t b; memcpy(&b, &x, 8); return (b & 0x7fffffffffffffffULL) > 0x7ff0000000000000ULL ? 0 : x < 0 ? 0 : x > 1 ? 1 : (float)x; }   /* r57+r81: NaN por bits */
GL(glDepthRange, void, GLdouble n, GLdouble f) { S.dnear = clamp01(n); S.dfar = clamp01(f); }
GL(glDepthRangef, void, GLfloat n, GLfloat f) { S.dnear = clamp01(n); S.dfar = clamp01(f); }
/* r64: solo existía glClearBufferfv; iv/uiv/fi (core 3.0) devolvían nulo. Gemelos NVN ClearColori/ui y VK clearValue ya
 * servían el clear tipado. El color viaja en double (exacto para int/uint de 32 bits) hasta el load action o el quad. */
GLB(glClearBufferfv, void, GLenum buffer, GLint drawbuffer, const GLfloat *v) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(4*sizeof *v); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, v, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 v = (__typeof__(v))r132_s0.host;

    if (!v) { gl_error(GL_INVALID_VALUE); return; }
    { GLenum e = clear_err(buffer, drawbuffer, 0); if (e) { gl_error(e); return; } }   /*r73*/
    /* r192 (02-7): el color NaN/infinito iba crudo al clear
     * pendiente/quad; glClearColor ya saneaba con fin_f. */
    if (buffer == GL_COLOR && drawbuffer >= 0 && drawbuffer < NGL_COLORS) { double c[4] = {fin_f(v[0]), fin_f(v[1]), fin_f(v[2]), fin_f(v[3])}; clear_buffers(0, 1u << drawbuffer, c); }
    else if (buffer == GL_DEPTH && !drawbuffer) { double keep = S.clear_d; S.clear_d = clear_depth_d(v[0]);   /* r57; r198 (02-4): v[0]!=v[0] se borra con finite-math-only */ h_glClear(GL_DEPTH_BUFFER_BIT); S.clear_d = keep; }
    else { gl_error(GL_INVALID_ENUM); RED1("glClearBufferfv(%#x, %d) not implemented", buffer, drawbuffer); }
}
GLB(glClearBufferiv, void, GLenum buffer, GLint drawbuffer, const GLint *v) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(4*sizeof *v); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, v, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 v = (__typeof__(v))r132_s0.host;

    if (!v) { gl_error(GL_INVALID_VALUE); return; }
    { GLenum e = clear_err(buffer, drawbuffer, 1); if (e) { gl_error(e); return; } }   /*r73*/
    if (buffer == GL_COLOR && drawbuffer >= 0 && drawbuffer < NGL_COLORS) { double c[4] = {v[0], v[1], v[2], v[3]}; clear_buffers(0, 1u << drawbuffer, c); }
    else if (buffer == GL_STENCIL && !drawbuffer) { int keep = S.clear_s; S.clear_s = v[0]; h_glClear(GL_STENCIL_BUFFER_BIT); S.clear_s = keep; }
    else { gl_error(GL_INVALID_ENUM); RED1("glClearBufferiv(%#x, %d) not implemented", buffer, drawbuffer); }
}
GLB(glClearBufferuiv, void, GLenum buffer, GLint drawbuffer, const GLuint *v) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(4*sizeof *v); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, v, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 v = (__typeof__(v))r132_s0.host;

    if (!v) { gl_error(GL_INVALID_VALUE); return; }
    { GLenum e = clear_err(buffer, drawbuffer, 2); if (e) { gl_error(e); return; } }   /*r73*/
    if (buffer == GL_COLOR && drawbuffer >= 0 && drawbuffer < NGL_COLORS) { double c[4] = {v[0], v[1], v[2], v[3]}; clear_buffers(0, 1u << drawbuffer, c); }
    else { gl_error(GL_INVALID_ENUM); RED1("glClearBufferuiv(%#x, %d) not implemented", buffer, drawbuffer); }
}
GLB(glClearBufferfi, void, GLenum buffer, GLint drawbuffer, GLfloat depth, GLint stencil) {
    { GLenum e = clear_err(buffer, drawbuffer, 3); if (e) { gl_error(e); return; } }   /*r73*/
    double keep_d = S.clear_d; int keep_s = S.clear_s;
    S.clear_d = clear_depth_d(depth); S.clear_s = stencil;   /* r197 (02-10) */
    h_glClear(GL_DEPTH_BUFFER_BIT | GL_STENCIL_BUFFER_BIT);
    S.clear_d = keep_d; S.clear_s = keep_s;
}

// ---------- State ----------
static uint8_t *cap_of(GLenum cap) {
    if (cap >= GL_CLIP_DISTANCE0 && cap < GL_CLIP_DISTANCE0 + NCLIP) return &S.clip[cap - GL_CLIP_DISTANCE0];
    switch (cap) { case GL_DEPTH_TEST: return &S.depth; case GL_CULL_FACE: return &S.cull; case GL_SCISSOR_TEST: return &S.scissor;   /* r63: GL_BLEND es por attachment, ver cap_set */
                   case GL_STENCIL_TEST: return &S.stencil; case GL_SAMPLE_MASK: return &S.sample_mask_on;
                   case 0x809e /* SAMPLE_ALPHA_TO_COVERAGE */: return &S.a2c; case 0x809f /* SAMPLE_ALPHA_TO_ONE */: return &S.a2one; case 0x80a0 /* SAMPLE_COVERAGE */: return &S.sample_cov_on;   /* r61/r63 */
                   case 0x8f9d /* PRIMITIVE_RESTART */: return &S.restart; case 0x8d69 /* PRIMITIVE_RESTART_FIXED_INDEX */: return &S.restart_fixed;
                   case 0x864f /* DEPTH_CLAMP */: return &S.depth_clamp; case 0x8c89 /* RASTERIZER_DISCARD */: return &S.rast_discard;   /* r62 */
                   case GL_POLYGON_OFFSET_FILL: return &S.poffset; case 0x2a02 /* POLYGON_OFFSET_LINE */: return &S.poffset_line; }
    return NULL;
}
static int cap_bit2(GLenum c) {   /*r70*/
    if (c >= 0xd90 && c <= 0xd98) return 17 + (int)(c - 0xd90);   // MAP1_*
    if (c >= 0xdb0 && c <= 0xdb8) return 26 + (int)(c - 0xdb0);   // MAP2_*
    switch (c) { case 0xbd0: return 0; case 0x809d: return 1; case 0xb10: return 2; case 0xb20: return 3; case 0xb41: return 4;
        case 0x2a01: return 5; case 0xd80: return 6; case 0x8458: return 7; case 0x8861: return 8; case 0x8642: return 9;
        case 0x8643: return 10; case 0x884f: return 11; case 0x92e0: return 12; case 0x8242: return 13;
        case 0x806f: return 14; case 0x8513: return 15; case 0x84f5: return 16; }
    return -1;
}
static void cap_set(GLenum cap, int on) {
    if (cap == GL_BLEND) { memset(S.blend, on, sizeof S.blend); return; }   /* r63: el global pone todos los attachments */
    uint8_t *c = cap_of(cap);
    if (c) { *c = on; if (on && cap == 0x80a0) RED1("SAMPLE_COVERAGE: sample coverage mask not implemented");   /* r61 */
             if (on && cap == GL_SAMPLE_MASK && S.sample_mask != UINT32_MAX) RED1("SAMPLE_MASK %#x: sample mask not implemented", S.sample_mask); return; }   /* r63: se aceptaba en silencio y se dibujaban todas las muestras */
    if (cap == GL_COLOR_TABLE) { S.color_table = on; return; }
    // the fixed pipeline's (Fixed function): texturing per texture unit, the alpha test; lighting and fog are not implemented
    /* r179 (02-2): S.unit leido tres veces y F.tex2d/tex1d tres
     * por glEnable/Disable de texturado; unidad y mascara una vez. */
    if (cap == GL_TEXTURE_2D) { int unit = S.unit; if (unit < 32) { uint32_t bit = 1u << unit; F.tex2d = on ? F.tex2d | bit : F.tex2d & ~bit; } return; }
    if (cap == 0xde0) { int unit = S.unit; if (unit < 32) { uint32_t bit = 1u << unit; F.tex1d = on ? F.tex1d | bit : F.tex1d & ~bit; } if (on) RED1("GL_TEXTURE_1D: 1D texturing stored, not applied"); return; }   /* r70 */
    if (cap == GL_ALPHA_TEST) { F.atest = (uint8_t)on; return; }
    { int b = ff_cap_bit(cap); if (b >= 0) {   /* r69: luz/fog/texgen/stipple/logic/program ARB: estado guardado, no aplicado */
        if (on && !(F.caps >> b & 1)) RED1("glEnable(%#x): fixed-function state stored, not applied", cap);
        F.caps = on ? F.caps | 1u << b : F.caps & ~(1u << b); return; } }
    if (cap == GL_FRAMEBUFFER_SRGB) {
        if (S.srgb != on) { clears_flush(); pass_end(); S.srgb = on; }
        return;
    }
    { int b = cap_bit2(cap); if (b >= 0) {   /*r70*/
        if (on && !(S.caps2 >> b & 1) && b != 0 && b != 1 && b != 9 && b != 11 && b != 12 && b != 13)
            RED1("glEnable(%#x): capability stored, not applied", cap);
        S.caps2 = on ? S.caps2 | 1ull << b : S.caps2 & ~(1ull << b); return; } }
    gl_error(GL_INVALID_ENUM);   /*r70*/
    static GLenum seen[32]; static int n;
    for (int i = 0; i < n; i++) if (seen[i] == cap) return;
    if (n < 32) { seen[n++] = cap; GLOG("[RED] gl%s(%#x) not implemented", on ? "Enable" : "Disable", cap); }
}
GLB(glEnable, void, GLenum cap) { cap_set(cap, 1); }
GLB(glDisable, void, GLenum cap) { cap_set(cap, 0); }
GL(glPrimitiveRestartIndex, void, GLuint index) { S.restart_index = index; }
static uint8_t color_mask(uint32_t r, uint32_t g, uint32_t b, uint32_t a) {
    return (r & 0xff ? 1 : 0) | (g & 0xff ? 2 : 0) | (b & 0xff ? 4 : 0) | (a & 0xff ? 8 : 0);
}
GL(glColorMask, void, uint32_t r, uint32_t g, uint32_t b, uint32_t a) { memset(S.cmask, color_mask(r, g, b, a), sizeof S.cmask); }
GL(glColorMaski, void, GLuint buf, uint32_t r, uint32_t g, uint32_t b, uint32_t a) {
    if (buf >= NGL_COLORS) { gl_error(GL_INVALID_VALUE); return; }
    S.cmask[buf] = color_mask(r, g, b, a);
}
GL(glDepthMask, void, uint32_t m) { S.dmask = (m & 0xff) != 0; }
GL(glDepthFunc, void, GLenum f) { if (f >= GL_NEVER && f <= GL_NEVER + 7) S.dfunc = f; else gl_error(GL_INVALID_ENUM); }   /*r70*/
/* r61: un factor/ecuación inválido se guardaba y luego caía a GL_ONE/ADD en silencio; GL manda INVALID_ENUM y conservar el estado */
static int blend_factor_ok(GLenum f) { return bcode(f) != 19; }
static int blend_dst_ok(GLenum f) { return blend_factor_ok(f) && f != GL_SRC_ALPHA_SATURATE; }   /* r61: saturate solo es factor fuente */
static int blend_eq_ok(GLenum e) { return e == GL_FUNC_ADD || e == GL_FUNC_SUBTRACT || e == GL_FUNC_REVERSE_SUBTRACT || e == GL_MIN || e == GL_MAX; }
/* r63: el estado global pone los 8 attachments; los indexados (core 4.0) solo el suyo. Gemelos VK (pAttachments) y NVN ya mezclaban por target; aquí el entry point ni existía. */
GL(glBlendFunc, void, GLenum s, GLenum d) { if (!blend_factor_ok(s) || !blend_dst_ok(d)) { gl_error(GL_INVALID_ENUM); return; } for (int i = 0; i < NGL_COLORS; i++) { S.bsrc[i] = S.bsa[i] = s; S.bdst[i] = S.bda[i] = d; } }
GL(glBlendFuncSeparate, void, GLenum sc, GLenum dc, GLenum sa, GLenum da) {
    if (!blend_factor_ok(sc) || !blend_dst_ok(dc) || !blend_factor_ok(sa) || !blend_dst_ok(da)) { gl_error(GL_INVALID_ENUM); return; }
    for (int i = 0; i < NGL_COLORS; i++) { S.bsrc[i] = sc; S.bdst[i] = dc; S.bsa[i] = sa; S.bda[i] = da; }
}
GL(glBlendEquation, void, GLenum e) { if (!blend_eq_ok(e)) { gl_error(GL_INVALID_ENUM); return; } for (int i = 0; i < NGL_COLORS; i++) S.eqc[i] = S.eqa[i] = e; }
GL(glBlendEquationSeparate, void, GLenum c, GLenum a) { if (!blend_eq_ok(c) || !blend_eq_ok(a)) { gl_error(GL_INVALID_ENUM); return; } for (int i = 0; i < NGL_COLORS; i++) { S.eqc[i] = c; S.eqa[i] = a; } }
GL(glBlendFunci, void, GLuint buf, GLenum s, GLenum d) { if (buf >= NGL_COLORS) { gl_error(GL_INVALID_VALUE); return; } if (!blend_factor_ok(s) || !blend_dst_ok(d)) { gl_error(GL_INVALID_ENUM); return; } S.bsrc[buf] = S.bsa[buf] = s; S.bdst[buf] = S.bda[buf] = d; }
GL(glBlendFuncSeparatei, void, GLuint buf, GLenum sc, GLenum dc, GLenum sa, GLenum da) {
    if (buf >= NGL_COLORS) { gl_error(GL_INVALID_VALUE); return; }
    if (!blend_factor_ok(sc) || !blend_dst_ok(dc) || !blend_factor_ok(sa) || !blend_dst_ok(da)) { gl_error(GL_INVALID_ENUM); return; }
    S.bsrc[buf] = sc; S.bdst[buf] = dc; S.bsa[buf] = sa; S.bda[buf] = da;
}
GL(glBlendEquationi, void, GLuint buf, GLenum e) { if (buf >= NGL_COLORS) { gl_error(GL_INVALID_VALUE); return; } if (!blend_eq_ok(e)) { gl_error(GL_INVALID_ENUM); return; } S.eqc[buf] = S.eqa[buf] = e; }
GL(glBlendEquationSeparatei, void, GLuint buf, GLenum c, GLenum a) { if (buf >= NGL_COLORS) { gl_error(GL_INVALID_VALUE); return; } if (!blend_eq_ok(c) || !blend_eq_ok(a)) { gl_error(GL_INVALID_ENUM); return; } S.eqc[buf] = c; S.eqa[buf] = a; }
static void capi_set(GLenum cap, GLuint i, int on) {   /*r70*/
    if (cap == GL_BLEND) { if (i < NGL_COLORS) S.blend[i] = (uint8_t)on; else gl_error(GL_INVALID_VALUE); return; }
    if (cap == GL_SCISSOR_TEST) { if (!i) S.scissor = (uint8_t)on; else gl_error(GL_INVALID_VALUE); return; }
    gl_error(GL_INVALID_ENUM); RED1("glEnablei(%#x, %u) not implemented", cap, i);
}
GL(glEnablei, void, GLenum cap, GLuint index) { capi_set(cap, index, 1); }
GL(glDisablei, void, GLenum cap, GLuint index) { capi_set(cap, index, 0); }
GL(glIsEnabledi, uint32_t, GLenum cap, GLuint index) {
    if (cap == GL_BLEND && index < NGL_COLORS) return S.blend[index];
    if (cap == GL_SCISSOR_TEST && !index) return S.scissor;
    gl_error(cap == GL_BLEND || cap == GL_SCISSOR_TEST ? GL_INVALID_VALUE : GL_INVALID_ENUM); return 0;
}
GL(glBlendColor, void, GLfloat r, GLfloat g, GLfloat b, GLfloat a) {   /*r72: GL clampa a [0,1], NaN incluido*/
    S.blend_c[0] = clamp01(r); S.blend_c[1] = clamp01(g); S.blend_c[2] = clamp01(b); S.blend_c[3] = clamp01(a);
}
// This state affects multisample fragments. The host's attachments currently have no sample buffers.
GL(glSampleMaski, void, GLuint index, GLbitfield mask) {
    if (index) { gl_error(GL_INVALID_VALUE); return; }
    S.sample_mask = mask;
    if (S.sample_mask_on && mask != UINT32_MAX) RED1("glSampleMaski(%#x): sample mask not implemented", mask);   /* r63 */
}
/* r61: core 4.0/1.3 sin entry point: eglGetProcAddress devolvía nulo y el guest que no comprueba (es core) saltaba a 0.
 * El sombreado por muestra y la cobertura por máscara no los sirve Metal en el PSO: se guarda el estado, se dice en RED
 * al pedirlo y el draw sigue por píxel (menor, como sampleRateShading VK). */
GL(glMinSampleShading, void, GLfloat v) {
    S.min_sample_shading = clamp01(v);   /*r72: NaN se guardaba*/
    if (S.min_sample_shading > 0) RED1("glMinSampleShading(%g): fragments are shaded per pixel", (double)v);
}
GL(glSampleCoverage, void, GLfloat v, uint32_t invert) {
    S.sample_cov = clamp01(v); S.sample_cov_invert = invert != 0;   /*r72*/
    if (S.sample_cov_on) RED1("glSampleCoverage: sample coverage mask not implemented");
}
GL(glGetMultisamplefv, void, GLenum pname, GLuint index, GLfloat *val) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(2*sizeof *val); if (r132_n0 < 0 || !r132_snap_outz(&r132_s0, val, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 val = (__typeof__(val))r132_s0.host;

    if (pname != 0x8e50 /* SAMPLE_POSITION */) { gl_error(GL_INVALID_ENUM); return; }
    uint32_t samples = P.samples ? P.samples : 1;
    if (index >= samples || !OUT_OK(val)) { if (index >= samples) gl_error(GL_INVALID_VALUE); return; }   /*r72: val NULL*/
    val[0] = 0.5f; val[1] = 0.5f;   /* posición central: el patrón real de Metal no se expone (menor) */
}
GL(glCullFace, void, GLenum m) {   /* r61: inválido se guardaba y el query lo devolvía; GL manda INVALID_ENUM y conservar */
    if (m != GL_FRONT && m != GL_BACK && m != GL_FRONT_AND_BACK) { gl_error(GL_INVALID_ENUM); return; } S.cull_face = m;
}
GL(glFrontFace, void, GLenum m) { if (m == GL_CW || m == GL_CCW) S.front = m; else gl_error(GL_INVALID_ENUM); }   /* r61 */
// Points are as big as the vertex shader's point size output says (Metal has no fixed size). Wireframe is Metal's triangle fill mode, for both faces (DOOM 3 sets it once while it
// puts its state in order); points for polygons and a mode for one face only are not implemented
GL(glPointSize, void, GLfloat s) { if (!(s > 0) || s > 1e30f) { gl_error(GL_INVALID_VALUE); return; } S.psize = s; }   /*r72: Inf*/   /*r70*/
// Metal draws lines one pixel wide; Fate/hollow ataraxia REMASTERED sets 1 before its draws
GL(glLineWidth, void, GLfloat w) {   /*r70*/
    if (!(w > 0) || w > 1e30f) { gl_error(GL_INVALID_VALUE); return; }   /*r72: Inf*/
    S.lwidth = w; if (w != 1) RED1("glLineWidth(%g): lines are drawn one pixel wide", w);
}
GL(glPolygonMode, void, GLenum face, GLenum mode) {   /*r70*/
    if (mode < 0x1b00 || mode > 0x1b02 || (face != GL_FRONT && face != GL_BACK && face != GL_FRONT_AND_BACK)) { gl_error(GL_INVALID_ENUM); return; }
    if (face != GL_FRONT_AND_BACK) RED1("glPolygonMode of one face (%#x): both faces take it in Metal", face);
    if (mode == 0x1b00) RED1("glPolygonMode(GL_POINT): polygons are filled, not points");
    for (int i = 0; i < 2; i++) if (face == GL_FRONT_AND_BACK || face == (GLenum)(GL_FRONT + i)) S.pmode[i] = (uint8_t)(mode - 0x1b00);
    S.lines = S.pmode[0] == 1 || S.pmode[1] == 1;
}
static int hint_index(GLenum t) {   /* r70 */
    switch (t) { case 0xc50: return 0; case 0xc51: return 1; case 0xc52: return 2; case 0xc53: return 3; case 0xc54: return 4;
        case 0x84ef: return 5; case 0x8192: return 6; case 0x8b8b: return 7; }
    return -1;
}
GL(glHint, void, GLenum target, GLenum mode) {   /*r70*/
    int i = hint_index(target);
    if (i < 0 || mode < 0x1100 || mode > 0x1102) { gl_error(GL_INVALID_ENUM); return; }
    S.hint[i] = (uint16_t)mode;
}
// The compatibility profile's shading model applies to the fixed pipeline's colours; GLSL programs interpolate smoothly unless a varying says flat (DOOM 3 sets GL_SMOOTH)
GL(glShadeModel, void, GLenum mode) { if (mode != 0x1d00 && mode != 0x1d01) { gl_error(GL_INVALID_ENUM); return; } F.shade = mode == 0x1d01; if (!F.shade) RED1("glShadeModel(GL_FLAT): only GL_SMOOTH is implemented"); }   /* r69 */
// Two-sided stencil: DOOM 3's shadow volumes count front and back faces the other way in one draw (GL_ATI_separate_stencil, GL 2.0's glStencilOpSeparate)
static int st_faces(GLenum face, const char *fn) {   // bit 0 front, bit 1 back
    if (face == GL_FRONT) return 1; if (face == GL_BACK) return 2; if (face == GL_FRONT_AND_BACK) return 3;
    gl_error_at(GL_INVALID_ENUM, fn); return 0;
}
static void st_func(int faces, GLenum f, GLint ref, GLuint mask) {
    if (f < GL_NEVER || f > GL_NEVER + 7) { gl_error_at(GL_INVALID_ENUM, "glStencilFunc"); return; }
    for (int i = 0; i < 2; i++) if (faces >> i & 1) { S.st[i].func = f; S.st[i].ref = ref; S.st[i].mask = mask; }
}
static void st_op(int faces, GLenum sf, GLenum zf, GLenum zp) {   /*r70*/
    GLenum ops[3] = {sf, zf, zp};
    for (int k = 0; k < 3; k++) { GLenum o = ops[k];
        if (o != GL_KEEP && o != 0 && o != GL_REPLACE && o != GL_INCR && o != GL_DECR && o != GL_INVERT && o != GL_INCR_WRAP && o != GL_DECR_WRAP) {
            gl_error_at(GL_INVALID_ENUM, "glStencilOp"); return; } }
    for (int i = 0; i < 2; i++) if (faces >> i & 1) { S.st[i].fail = sf; S.st[i].zfail = zf; S.st[i].pass = zp; }
}
GL(glStencilFunc, void, GLenum f, GLint ref, GLuint mask) { st_func(3, f, ref, mask); }
GL(glStencilMask, void, GLuint m) { S.st[0].wmask = S.st[1].wmask = m; }
GL(glStencilOp, void, GLenum sf, GLenum zf, GLenum zp) { st_op(3, sf, zf, zp); }
GL(glStencilFuncSeparate, void, GLenum face, GLenum f, GLint ref, GLuint mask) { st_func(st_faces(face, __func__), f, ref, mask); }
GL(glStencilOpSeparate, void, GLenum face, GLenum sf, GLenum zf, GLenum zp) { st_op(st_faces(face, __func__), sf, zf, zp); }
GL(glStencilMaskSeparate, void, GLenum face, GLuint m) { int fs = st_faces(face, __func__); for (int i = 0; i < 2; i++) if (fs >> i & 1) S.st[i].wmask = m; }
GL(glStencilOpSeparateATI, void, GLenum face, GLenum sf, GLenum zf, GLenum zp) { st_op(st_faces(face, __func__), sf, zf, zp); }
GL(glStencilFuncSeparateATI, void, GLenum ff, GLenum bf, GLint ref, GLuint mask) { st_func(1, ff, ref, mask); st_func(2, bf, ref, mask); }
GL(glPolygonOffset, void, GLfloat f, GLfloat u) { S.pfactor = fin_f(f); S.punits = fin_f(u); S.pclamp = 0; }   /*r72*/
/* r46: w/h negativos guardados llegaban a MTLViewport/MTLScissorRect y
 * x+w desbordaba int en enc_state/clear; GL los rechaza y conserva el
 * estado anterior. */
/* r195 (02-8): w/h pasados de MAX_VIEWPORT_DIMS (16384, lo
 * anunciado) y origenes enormes llegaban crudos a MTLViewport;
 * GL acota w/h a ese maximo. El origen se acota al rango de
 * viewportBoundsRange que ya usa VK. */
GL(glViewport, void, GLint x, GLint y, GLsizei w, GLsizei h) { if (w < 0 || h < 0) { gl_error(GL_INVALID_VALUE); return; } S.vp[0] = x < -32768 ? -32768 : x > 32767 ? 32767 : x; S.vp[1] = y < -32768 ? -32768 : y > 32767 ? 32767 : y; S.vp[2] = w > 16384 ? 16384 : w; S.vp[3] = h > 16384 ? 16384 : h; }
GL(glScissor, void, GLint x, GLint y, GLsizei w, GLsizei h) { if (w < 0 || h < 0) { gl_error(GL_INVALID_VALUE); return; } S.sc[0] = x; S.sc[1] = y; S.sc[2] = w; S.sc[3] = h; }
/* r65: viewport/scissor/depth indexados (core 4.1) ausentes con el
 * singular servido; MAX_VIEWPORTS=1 (Metal: un viewport por draw), el
 * índice 0 es exacto y el resto INVALID_VALUE como manda GL. */
GL(glViewportIndexedf, void, GLuint i, GLfloat x, GLfloat y, GLfloat w, GLfloat h) {
    if (i) { gl_error(GL_INVALID_VALUE); return; }
    if (!(w >= 0) || !(h >= 0)) { gl_error(GL_INVALID_VALUE); return; }   /*r72: NaN pasaba a cast*/
    h_glViewport(glint_f(x), glint_f(y), glint_f(w), glint_f(h));   /* r189 (02-2); r195 (02-8): mismo acotado que glViewport */
}
GL(glViewportIndexedfv, void, GLuint i, const GLfloat *v) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(4*sizeof *v); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, v, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 v = (__typeof__(v))r132_s0.host;
 if (OUT_OK(v)) h_glViewportIndexedf(i, v[0], v[1], v[2], v[3]); }   /*r72*/
GL(glViewportArrayv, void, GLuint first, GLsizei n, const GLfloat *v) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(r132_bytes((int64_t)n*4,sizeof *v,65536)); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, v, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 v = (__typeof__(v))r132_s0.host;

    if (!RANGE_OK(first, n, 1, GL_INVALID_VALUE) || (n && !OUT_OK(v))) return;   /*r72*/
    for (GLsizei i = 0; i < n; i++) h_glViewportIndexedfv(first + (GLuint)i, v + 4 * i);
}
GL(glScissorIndexed, void, GLuint i, GLint x, GLint y, GLsizei w, GLsizei h) {
    if (i) { gl_error(GL_INVALID_VALUE); return; } h_glScissor(x, y, w, h);
}
GL(glScissorIndexedv, void, GLuint i, const GLint *v) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(4*sizeof *v); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, v, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 v = (__typeof__(v))r132_s0.host;
 if (OUT_OK(v)) h_glScissorIndexed(i, v[0], v[1], v[2], v[3]); }   /*r72*/
GL(glScissorArrayv, void, GLuint first, GLsizei n, const GLint *v) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(r132_bytes((int64_t)n*4,sizeof *v,65536)); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, v, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 v = (__typeof__(v))r132_s0.host;

    if (!RANGE_OK(first, n, 1, GL_INVALID_VALUE) || (n && !OUT_OK(v))) return;   /*r72*/
    for (GLsizei i = 0; i < n; i++) h_glScissorIndexedv(first + (GLuint)i, v + 4 * i);
}
GL(glDepthRangeIndexed, void, GLuint i, GLdouble n, GLdouble f) {
    if (i) { gl_error(GL_INVALID_VALUE); return; } h_glDepthRange(n, f);
}
GL(glDepthRangeArrayv, void, GLuint first, GLsizei n, const GLdouble *v) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(r132_bytes((int64_t)n*2,sizeof *v,65536)); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, v, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 v = (__typeof__(v))r132_s0.host;

    if (!RANGE_OK(first, n, 1, GL_INVALID_VALUE) || (n && !OUT_OK(v))) return;   /*r72*/
    for (GLsizei i = 0; i < n; i++) h_glDepthRangeIndexed(first + (GLuint)i, v[2 * i], v[2 * i + 1]);
}
static int px_index(GLenum p) {   /*r70*/
    switch (p) { case 0xd00: return 9; case 0xd01: return 11; case 0xd02: return 2; case 0xd03: return 3; case 0xd04: return 4;
        case 0xcf1: return 10; case 0xcf3: return 0; case 0xcf4: return 1;
        case 0x806b: return 8; case 0x806c: return 7; case 0x806d: return 6; case 0x806e: return 5; }
    if (p >= 0x9127 && p <= 0x912e) return 12 + (int)(p - 0x9127);   // PACK/UNPACK_COMPRESSED_BLOCK_*
    return -1;
}
GL(glPixelStorei, void, GLenum p, GLint v) {
    if (p == GL_UNPACK_ALIGNMENT || p == GL_PACK_ALIGNMENT) {
        if (v != 1 && v != 2 && v != 4 && v != 8) { gl_error(GL_INVALID_VALUE); return; }
        if (p == GL_UNPACK_ALIGNMENT) S.unpack_align = v; else S.pack_align = v; return;
    }
    if (p == GL_UNPACK_ROW_LENGTH) { if (v < 0) gl_error(GL_INVALID_VALUE); else S.unpack_row = v; return; }
    if (p == 0xcf0) { S.unpack_swap = v != 0; return; }   // UNPACK_SWAP_BYTES (pixels_convert)
    int i = px_index(p);
    if (i < 0) { gl_error(GL_INVALID_ENUM); RED1("glPixelStorei(%#x, %d) not implemented", p, v); return; }
    if (v < 0 && i != 9 && i != 10 && i != 11) { gl_error(GL_INVALID_VALUE); return; }
    S.px[i] = i == 9 || i == 10 || i == 11 ? v != 0 : v;
    if (v && (i >= 5)) RED1("glPixelStorei(%#x, %d): stored, not applied", p, v);   // image height/skip images, LSB, compressed blocks
}
// Colour-index images through a palette (GL's compatibility pixel transfer: glColorTable, GL_INDEX_SHIFT / GL_INDEX_OFFSET); the game's texture loader sets a palette for its
// paletted images
/* r197 (02-8): un pname ajeno o un target/format de ColorTable
 * invalido solo dejaba RED y glGetError decia NO_ERROR, contra
 * la politica del propio flag (error donde GL lo exige, RED
 * donde no se implementa). Los pname validos no servidos
 * (0x0d10..0x0d1f) y las tablas post-* siguen solo con RED. */
GL(glPixelTransferi, void, GLenum p, GLint v) { if (p == GL_INDEX_SHIFT) S.index_shift = v; else if (p == GL_INDEX_OFFSET) S.index_offset = v; else { if (p < 0x0d10 || p > 0x0d1f) gl_error(GL_INVALID_ENUM); RED1("glPixelTransferi(%#x) not implemented", p); } }
GL(glColorTable, void, GLenum target, GLenum ifmt, GLsizei w, GLenum format, GLenum type, const void *table) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)((format==GL_RGBA||format==GL_RGB)?r132_bytes(w>256?256:w,format==GL_RGBA?4:3,256):0); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, table, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 table = (__typeof__(table))r132_s0.host;

    if (target != GL_COLOR_TABLE || type != GL_UNSIGNED_BYTE || (format != GL_RGBA && format != GL_RGB) || w <= 0 || !table) {
        if (target != GL_COLOR_TABLE && target != 0x80d1 && target != 0x80d2) gl_error(GL_INVALID_ENUM);   /* r197 (02-8) */
        else if (w < 0) gl_error(GL_INVALID_VALUE);
        RED1("glColorTable(%#x, %#x, %d, %#x, %#x) not implemented", target, ifmt, w, format, type); return; }
    S.npalette = w > 256 ? 256 : w; const uint8_t *s = table;
    for (int i = 0; i < S.npalette; i++) S.palette[i] = format == GL_RGBA ? (uint32_t)s[4 * i] | s[4 * i + 1] << 8 | s[4 * i + 2] << 16 | (uint32_t)s[4 * i + 3] << 24 : (uint32_t)s[3 * i] | s[3 * i + 1] << 8 | s[3 * i + 2] << 16 | 0xff000000u;
    RED1("paletted texture (glColorTable, %d entries): palette lookup at upload, the index shift is %d", w, S.index_shift);
}
GL(glGetError, GLenum, void) { GLenum e = g_gl_error; g_gl_error = GL_NO_ERROR; return e; }   // the flag above, read and cleared
// Everything recorded so far runs to its end (LÖVE when the window changes)
// glFlush: hand the commands encoded so far to the GPU without waiting. The layer commits at the frame's end, so a game that flushes in the middle of a frame
// (GameMaker's runner does, before a menu or a surface read) would otherwise see nothing but the pointer: eglGetProcAddress returned null for a name it only
// asks for, the guest called it and jumped to address 0 (Well Dweller's `CRASH sig=11 addr=0 pc=0 lr=main+0x3409a78`, at the pause menu).
GLB(glFlush, void, void) { if (g_pend_clear.bits) clears_flush(); dm_gfx_enter(); cb_commit(); dm_gfx_leave(); }
GLB(glFinish, void, void) {
    if (g_pend_clear.bits) clears_flush();
    dm_gfx_enter();
    /* r206 (02-2): sin trabajo grabado y con el ultimo serial ya
     * completado, glFinish creaba y commiteaba un command buffer
     * vacio y esperaba su vuelta a la GPU en cada llamada (un guest
     * que lo llama por frame o en bucle de sondeo). Si queda un cb
     * suelto en vuelo (mipmaps/upload, sin serial), se espera ese. */
    if (!g_cb && (g_serial <= 1 || atomic_load(&g_done) >= g_serial - 1)) {
        pthread_mutex_lock(&g_last_mu); id<MTLCommandBuffer> last = g_last_cb; pthread_mutex_unlock(&g_last_mu);
        if (last && last.status != MTLCommandBufferStatusCompleted &&
            last.status != MTLCommandBufferStatusError)
            [last waitUntilCompleted];
        dm_gfx_leave();
        return;
    }
    id<MTLCommandBuffer> cb = cb_get(); cb_commit(); [cb waitUntilCompleted]; dm_gfx_leave();
}

// These three occlusion targets can share Metal's sample count. Closing a pass at a query boundary keeps each pass in exactly the queries that covered it.
static int query_target(GLenum target) {
    switch (target) {
        case GL_SAMPLES_PASSED: return 0;
        case GL_ANY_SAMPLES_PASSED: return 1;
        case GL_ANY_SAMPLES_PASSED_CONSERVATIVE: return 2;
    }
    if (target == 0x88bf || target == 0x8c87 || target == 0x8c88 || (target >= 0x82ec && target <= 0x82f7)) RED1("query target %#x: only occlusion queries are implemented", target);   /*r71: TIME_ELAPSED etc validos no impl.*/
    else gl_error(GL_INVALID_ENUM);   /*r71: target invalido en silencio*/
    return -1;
}
static gl_query_t *query_of(GLuint name) { return name && name < g_nqueries ? g_queries[name] : NULL; }
static int query_active(const gl_query_t *q) {
    return q == g_active_query[0] || q == g_active_query[1] || q == g_active_query[2];
}
static void query_free(gl_query_t *q) { q->passes = nil; q->timestamp = nil; free(q); }
GL(glGenQueries, void, GLsizei n, GLuint *ids) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(r132_bytes(n,sizeof *ids,1<<20)); if (r132_n0 < 0 || !r132_snap_outz(&r132_s0, ids, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 ids = (__typeof__(ids))r132_s0.host;

    if (!GEN_OK(n,ids)) return;
    for (GLsizei i = 0; i < n; i++) ids[i] = name_new(NAME_TAB(g_queries, g_nqueries, g_capqueries), sizeof(gl_query_t));
}
GL(glDeleteQueries, void, GLsizei n, const GLuint *ids) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(r132_bytes(n,sizeof *ids,1<<20)); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, ids, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 ids = (__typeof__(ids))r132_s0.host;

    if (!DEL_OK(n,ids)) return;
    for (GLsizei i = 0; i < n; i++) {
        gl_query_t *q = query_of(ids[i]);
        if (!q) continue;
        g_queries[ids[i]] = NULL; name_release(NAME_TAB(g_queries, g_nqueries, g_capqueries), ids[i]);
        if (query_active(q)) q->deleted = 1;
        else query_free(q);
    }
}
GLB(glBeginQuery, void, GLenum target, GLuint name) {
    int index = query_target(target);
    if (index < 0) return;
    gl_query_t *q = query_of(name);
    GLenum qt = q ? q->target : 0;   /* r180 (02-4): q->target leido tres veces en la guarda */
    if (!q || g_active_query[index] || query_active(q) || qt == GL_TIMESTAMP ||
        (qt && (qt == GL_SAMPLES_PASSED) != (target == GL_SAMPLES_PASSED))) {   /* r180 (02-4) */
        gl_error(GL_INVALID_OPERATION); return;
    }
    pass_end();
    q->target = target; q->serial = q->result = 0; q->name = name;   /* r65 */
    q->passes = [NSMutableArray new];
    g_active_query[index] = q;
}
GLB(glEndQuery, void, GLenum target) {
    int index = query_target(target);
    if (index < 0) return;
    gl_query_t *q = g_active_query[index];
    if (!q) { gl_error(GL_INVALID_OPERATION); return; }
    pass_end();
    g_active_query[index] = NULL;
    if (q->deleted) query_free(q);
}
GLB(glQueryCounter, void, GLuint name, GLenum target) {
    if (target != GL_TIMESTAMP) { gl_error(GL_INVALID_ENUM); return; }
    gl_query_t *q = query_of(name);
    if (!q || (q->target && q->target != GL_TIMESTAMP)) { gl_error(GL_INVALID_OPERATION); return; }
    // Place the timestamp after all work issued so far, including a deferred clear.
    // Metal reports GPU completion time for this command-buffer boundary.
    dm_gfx_enter();
    if (g_pend_clear.bits) clears_flush();
    q->target = target;
    q->timestamp = cb_get();
    q->serial = cb_commit();
    dm_gfx_leave();
}
static int query_result(GLuint name, GLenum p, uint64_t *v) {
    gl_query_t *q = query_of(name);
    /* r201 (02-1): QUERY_TARGET (0x82ea) caia a INVALID_ENUM
     * pese a que el target esta guardado; y con la query activa
     * tambien se sirve (lo prohibido es el resultado). */
    if (p == 0x82ea) {
        if (!q || !q->target) { gl_error(GL_INVALID_OPERATION); return 0; }
        *v = q->target; return 1;
    }
    if (!q || !q->target || query_active(q)) { gl_error(GL_INVALID_OPERATION); return 0; }
    GLenum qtarget = q->target; uint64_t qserial = q->serial;   /* r172 (02-4): target/serial releidos en cada rama del resultado */
    if (p == GL_QUERY_RESULT_AVAILABLE) { *v = qserial <= atomic_load(&g_done); return 1; }
    if (p != GL_QUERY_RESULT) { gl_error(GL_INVALID_ENUM); return 0; }
    if (qtarget == GL_TIMESTAMP) {
        id<MTLCommandBuffer> ts = q->timestamp;   /* r172 (02-4): timestamp leido en la condicion, la espera y el tiempo GPU */
        if (ts) {
            [ts waitUntilCompleted];
            /* r200 (03-5): un command buffer fallido daba GPUEndTime 0
             * y el timestamp salia 0 en silencio, como un instante
             * real. El resultado no cambia; se dice una vez. */
            if (ts.status == MTLCommandBufferStatusError) RED1("timestamp query command buffer failed; its result is 0");
            { double gpu_ns = ts.GPUEndTime * 1e9;   /* r193 (02-7): NaN/negativo/enorme al cast sin signo era UB */
              q->result = !(gpu_ns > 0) ? 0 : gpu_ns >= 18446744073709551616.0 ? UINT64_MAX : (uint64_t)gpu_ns; }
            q->timestamp = nil;
        }
        *v = q->result;
        return 1;
    }
    if (qserial > atomic_load(&g_done)) {
        if (qserial == g_serial) { dm_gfx_enter(); cb_commit(); dm_gfx_leave(); }
        /* r206 (02-3): dm_gl_drain esperaba el ultimo command buffer
         * commiteado, tambien el trabajo posterior a la query (frames
         * siguientes ya encolados); basta el serial de la query, que
         * es cuando sus buffers de visibilidad ya estan escritos. */
        /* r269 (03-2): sin evento la espera se saltaba y se
         * sumaban los buffers de visibilidad como si el trabajo
         * hubiera terminado (ceros en silencio). Sin espera
         * posible no hay resultado, como glClientWaitSync r264. */
        if (!g_ev) { RED1("glGetQueryObject with no event to wait on: no result"); gl_error(GL_OUT_OF_MEMORY); return 0; }
        while (atomic_load(&g_done) < qserial &&
               !sync_wait(g_ev, qserial, 10000000000ull)) {}
    }
    uint64_t qresult = q->result;   /* r177 (02-2): q->result releido y reescrito por buffer de pase y otra vez al devolver */
    @autoreleasepool {
        for (id<MTLBuffer> b in q->passes) qresult += *(const uint64_t *)b.contents;
        q->passes = nil;
    }
    q->result = qresult;
    *v = qtarget == GL_SAMPLES_PASSED ? qresult : qresult != 0;   /* r172 (02-4); r177 (02-2) */
    return 1;
}
GLB(glGetQueryObjectuiv, void, GLuint name, GLenum p, GLuint *v) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *v); if (r132_n0 < 0 || !r132_snap_outz(&r132_s0, v, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 v = (__typeof__(v))r132_s0.host;
 if (!OUT_OK(v)) return;   /*r72*/
    uint64_t result;
    if (query_result(name, p, &result)) *v = result > UINT32_MAX ? UINT32_MAX : (GLuint)result;
}
GLB(glGetQueryObjecti64v, void, GLuint name, GLenum p, int64_t *v) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *v); if (r132_n0 < 0 || !r132_snap_outz(&r132_s0, v, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 v = (__typeof__(v))r132_s0.host;
 if (!OUT_OK(v)) return;   /*r72*/
    uint64_t result;
    if (query_result(name, p, &result)) *v = result > INT64_MAX ? INT64_MAX : (int64_t)result;
}
/* r65: gemelos 64/32 sin signo y queries indexadas (core 4.0/4.2)
 * ausentes; un timestamp de 64 bits se truncaba o saltaba a nulo. */
GLB(glGetQueryObjectui64v, void, GLuint name, GLenum p, uint64_t *v) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *v); if (r132_n0 < 0 || !r132_snap_outz(&r132_s0, v, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 v = (__typeof__(v))r132_s0.host;
 if (!OUT_OK(v)) return;   /*r72*/
    uint64_t result; if (query_result(name, p, &result)) *v = result;
}
GLB(glGetQueryObjectiv, void, GLuint name, GLenum p, GLint *v) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *v); if (r132_n0 < 0 || !r132_snap_outz(&r132_s0, v, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 v = (__typeof__(v))r132_s0.host;
 if (!OUT_OK(v)) return;   /*r72*/
    uint64_t result; if (query_result(name, p, &result)) *v = result > INT32_MAX ? INT32_MAX : (GLint)result;
}
GL(glGetQueryiv, void, GLenum target, GLenum p, GLint *v) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *v); if (r132_n0 < 0 || !r132_snap_outz(&r132_s0, v, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 v = (__typeof__(v))r132_s0.host;
 if (!OUT_OK(v)) return;   /*r72*/
    int index = query_target(target); if (index < 0) return;
    if (p == 0x8865) { *v = g_active_query[index] ? (GLint)g_active_query[index]->name : 0; return; }   // CURRENT_QUERY
    if (p == 0x8864) { *v = 64; return; }   // QUERY_COUNTER_BITS
    gl_error(GL_INVALID_ENUM);
}
GLB(glBeginQueryIndexed, void, GLenum target, GLuint index, GLuint name) {
    if (index) { gl_error(GL_INVALID_VALUE); return; } h_glBeginQuery(target, name);
}
GLB(glEndQueryIndexed, void, GLenum target, GLuint index) {
    if (index) { gl_error(GL_INVALID_VALUE); return; } h_glEndQuery(target);
}
GL(glGetQueryIndexediv, void, GLenum target, GLuint index, GLenum p, GLint *v) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *v); if (r132_n0 < 0 || !r132_snap_outz(&r132_s0, v, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 v = (__typeof__(v))r132_s0.host;

    if (index) { gl_error(GL_INVALID_VALUE); return; } h_glGetQueryiv(target, p, v);
}
// Debug output and labels (LÖVE's debug groups and its GL debug callback, used when the game asks for debug output): none here
GL(glDebugMessageCallback, void, void *cb, const void *user) { (void)cb; (void)user; }
GL(glDebugMessageControl, void, GLenum src, GLenum type, GLenum sev, GLsizei n, const GLuint *ids, uint32_t on) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(r132_bytes(n,sizeof *ids,1<<20)); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, ids, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 ids = (__typeof__(ids))r132_s0.host;
 (void)on; if (n < 0 || (n && !ids)) { gl_error(GL_INVALID_VALUE); return; } if ((src != 0x1100 && (src < 0x8246 || src > 0x824b)) || (type != 0x1100 && (type < 0x824c || type > 0x8251)) || (sev != 0x1100 && sev != 0x9146 && sev != 0x9147 && sev != 0x9148 && sev != 0x826b)) gl_error(GL_INVALID_ENUM); }   /*r72*/
static int sync_live(const void *); static int g_dbg_depth;   /*r73*/   /*r72*/
GL(glPushDebugGroup, void, GLenum src, GLuint id, GLsizei len, const GLchar *msg) { (void)id; if (src != 0x824a && src != 0x824b) { gl_error(GL_INVALID_ENUM); return; } if (len < -1 || (len && !msg)) { gl_error(GL_INVALID_VALUE); return; } if (g_dbg_depth >= 64) { gl_error(0x503); return; } g_dbg_depth++; }
GL(glPopDebugGroup, void, void) { if (!g_dbg_depth) gl_error(0x504); else g_dbg_depth--; }   /*r72: pop sin push en silencio*/
GL(glPushGroupMarkerEXT, void, GLsizei len, const GLchar *msg) { if (len < -1 || (len && !msg)) { gl_error(GL_INVALID_VALUE); return; } if (g_dbg_depth >= 64) { gl_error(0x503); return; } g_dbg_depth++; }   /*r73*/
GL(glPopGroupMarkerEXT, void, void) { if (!g_dbg_depth) gl_error(0x504); else g_dbg_depth--; }   /*r73*/
GL(glObjectLabel, void, GLenum id, GLuint name, GLsizei len, const GLchar *label) { (void)name; if (id < 0x82e0 || id > 0x82ea) { gl_error(GL_INVALID_ENUM); return; } if (len < -1 || (len && !label)) gl_error(GL_INVALID_VALUE); }   /*r72*/
/* r65: resto de KHR_debug core 4.3 ausente; sin etiquetas guardadas la
 * respuesta exacta es longitud 0 y ningún mensaje en la cola. */
GL(glGetObjectLabel, void, GLenum id, GLuint name, GLsizei buf, GLsizei *len, GLchar *label) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_snap_t r132_s1 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *len); if (r132_n0 < 0 || !r132_snap_outz(&r132_s0, len, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 { int64_t r132_n1 = (int64_t)(r132_bytes(buf,sizeof *label,1<<20)); if (r132_n1 < 0 || !r132_snap_outz(&r132_s1, label, (size_t)r132_n1)) { gl_error(GL_INVALID_VALUE); return; } }
 len = (__typeof__(len))r132_s0.host;
 label = (__typeof__(label))r132_s1.host;

    (void)name; if (id < 0x82e0 || id > 0x82ea) { gl_error(GL_INVALID_ENUM); return; }   /*r73*/
    if (buf < 0) { gl_error(GL_INVALID_VALUE); return; }
    if (len) *len = 0;
    if (label && buf > 0) label[0] = 0;
}
GL(glObjectPtrLabel, void, const void *ptr, GLsizei len, const GLchar *label) { (void)ptr; if (len < -1 || (len && !label)) gl_error(GL_INVALID_VALUE); }   /*r72*/
GL(glGetObjectPtrLabel, void, const void *ptr, GLsizei buf, GLsizei *len, GLchar *label) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_snap_t r132_s1 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *len); if (r132_n0 < 0 || !r132_snap_outz(&r132_s0, len, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 { int64_t r132_n1 = (int64_t)(r132_bytes(buf,sizeof *label,1<<20)); if (r132_n1 < 0 || !r132_snap_outz(&r132_s1, label, (size_t)r132_n1)) { gl_error(GL_INVALID_VALUE); return; } }
 len = (__typeof__(len))r132_s0.host;
 label = (__typeof__(label))r132_s1.host;

    if (!sync_live(ptr)) { gl_error(GL_INVALID_VALUE); return; }   /*r73*/
    if (buf < 0) { gl_error(GL_INVALID_VALUE); return; }
    if (len) *len = 0;
    if (label && buf > 0) label[0] = 0;
}
GL(glDebugMessageInsert, void, GLenum src, GLenum type, GLuint id, GLenum sev, GLsizei len, const GLchar *msg) {
    (void)id;
    if ((src != 0x824a && src != 0x824b) || type < 0x824c || type > 0x8251 || (sev != 0x9146 && sev != 0x9147 && sev != 0x9148 && sev != 0x826b)) { gl_error(GL_INVALID_ENUM); return; }   /*r72*/
    if (len < -1 || (len && !msg)) gl_error(GL_INVALID_VALUE);
}
GL(glGetDebugMessageLog, GLuint, GLuint n, GLsizei buf, GLenum *src, GLenum *type, GLuint *ids, GLenum *sev, GLsizei *lens, GLchar *log) {
    (void)n; (void)src; (void)type; (void)ids; (void)sev; (void)lens; (void)log;
    if (buf < 0) gl_error(GL_INVALID_VALUE);   /*r72*/
    return 0;
}

// ---------- Queries ----------
// Nintendo's GLEW loads the ES 2.0 compatibility entry points through this extension even in a desktop GL 4.5 context.
static const char *const g_exts[] = {"GL_ARB_ES3_2_compatibility", "GL_ARB_ES3_compatibility", "GL_ARB_ES2_compatibility", "GL_ARB_texture_compression_bptc", "GL_ARB_texture_compression_rgtc",
    "GL_EXT_texture_compression_s3tc", "GL_EXT_texture_filter_anisotropic", "GL_ARB_vertex_array_object", "GL_ARB_direct_state_access", "GL_ARB_half_float_vertex",
    "GL_ARB_framebuffer_object", "GL_ARB_texture_float", "GL_EXT_texture_sRGB", "GL_KHR_texture_compression_astc_ldr", "GL_NV_shadow_samplers_cube",
    // core in GL 4.5, named by a renderer that checks for them (DOOM 3 stops with "<name> not available" without the ones it needs); their functions are the core ones (gl_lookup)
    "GL_ARB_multitexture", "GL_ARB_texture_compression", "GL_ARB_vertex_buffer_object", "GL_ARB_map_buffer_range", "GL_ARB_draw_elements_base_vertex",
    "GL_ARB_uniform_buffer_object", "GL_ARB_buffer_storage", "GL_ARB_sync", "GL_ARB_seamless_cube_map", "GL_ARB_copy_image",
    "GL_ATI_separate_stencil", "GL_ARB_fragment_program"};
#define NEXTS (int)(sizeof g_exts / sizeof *g_exts)
GL(glGetString, const char *, GLenum n) {
    switch (n) {
        case GL_VENDOR: return "NVIDIA Corporation";
        case GL_RENDERER: return "NVIDIA Tegra X1 (nvgpu)/integrated (Metal)";
        case GL_VERSION: return g_ctx_es ? g_ctx_es->version : "4.5.0 NVIDIA 349.00";
        case GL_SHADING_LANGUAGE_VERSION:
            if (g_ctx_es && !g_ctx_es->glsl) { gl_error(GL_INVALID_ENUM); return NULL; }
            return g_ctx_es ? g_ctx_es->glsl : "4.50 NVIDIA";
        case GL_EXTENSIONS: {   // the compatibility profile's one string
            static char all[1024]; if (!all[0]) for (int i = 0; i < NEXTS; i++) { strlcat(all, g_exts[i], sizeof all); strlcat(all, " ", sizeof all); }
            return all;
        }
    }
    gl_error(GL_INVALID_ENUM); RED1("glGetString(%#x) not implemented", n); return NULL;   /* r70 */
}
GL(glGetStringi, const char *, GLenum n, GLuint i) {   /* r70 */
    if (n != GL_EXTENSIONS) { gl_error(GL_INVALID_ENUM); return NULL; }
    if (i >= (GLuint)NEXTS) { gl_error(GL_INVALID_VALUE); return NULL; }
    return g_exts[i];
}
GL(glMaxShaderCompilerThreadsARB, void, GLuint n) { (void)n; }   // ARB_parallel_shader_compile: shaders are built offline
GL(glIsEnabled, uint32_t, GLenum cap) {
    if (cap == GL_BLEND) return S.blend[0];   /* r63 */
    uint8_t *c = cap_of(cap);
    if (c) return *c;
    if (cap == GL_FRAMEBUFFER_SRGB) return S.srgb;
    if (cap == GL_COLOR_TABLE) return S.color_table != 0;
    if (cap == GL_TEXTURE_2D) { int unit = S.unit; return unit < 32 ? (F.tex2d >> unit & 1) : 0; }   /* r179 (02-2): idem en la consulta */
    if (cap == 0xde0) { int unit = S.unit; return unit < 32 ? (F.tex1d >> unit & 1) : 0; }   /* r70 */
    if (cap == GL_ALPHA_TEST) return F.atest;
    { int b = ff_cap_bit(cap); if (b >= 0) return F.caps >> b & 1; }   /* r69 */
    { int b = cap_bit2(cap); if (b >= 0) return (uint32_t)(S.caps2 >> b & 1); }   /* r70 */
    gl_error(GL_INVALID_ENUM); RED1("glIsEnabled(%#x) not implemented (false)", cap);
    return 0;
}
static const uint8_t g_format_bits[F_N][6] = {
    [F_RGBA8] = {8, 8, 8, 8}, [F_BGRA8] = {8, 8, 8, 8}, [F_SRGBA8] = {8, 8, 8, 8}, [F_R8] = {8}, [F_RG8] = {8, 8},
    [F_RGBA16F] = {16, 16, 16, 16}, [F_RGBA32F] = {32, 32, 32, 32}, [F_R16F] = {16}, [F_RG16F] = {16, 16},
    [F_R32F] = {32}, [F_RG32F] = {32, 32}, [F_RG11B10F] = {11, 11, 10}, [F_RGB10A2] = {10, 10, 10, 2}, [F_RGBA16] = {16, 16, 16, 16}, [F_RG16] = {16, 16},
    [F_D16] = {0, 0, 0, 0, 16}, [F_D32F] = {0, 0, 0, 0, 32}, [F_D32FS8] = {0, 0, 0, 0, 32, 8}, [F_S8] = {0, 0, 0, 0, 0, 8},
    [F_R16UI] = {16}, [F_RG32UI] = {32, 32}, [F_RGBA32UI] = {32, 32, 32, 32},
    /* r203 (02-1): los comprimidos no tenian bits y sus
     * tamanos de componente (nivel e internalformat)
     * salian 0; los del formato sin comprimir equivalente. */
    [F_BC1_RGB] = {5, 6, 5}, [F_BC1] = {5, 6, 5, 1},
    [F_BC2] = {5, 6, 5, 4}, [F_BC3] = {5, 6, 5, 8},
    [F_BC1_SRGB] = {5, 6, 5, 1}, [F_BC2_SRGB] = {5, 6, 5, 4},
    [F_BC3_SRGB] = {5, 6, 5, 8}, [F_BC4] = {8}, [F_BC4S] = {8},
    [F_BC5] = {8, 8}, [F_BC5S] = {8, 8},
    [F_BC7] = {8, 8, 8, 8}, [F_BC7_SRGB] = {8, 8, 8, 8},
    [F_BC6S] = {16, 16, 16}, [F_BC6U] = {16, 16, 16},
    [F_ETC2_RGB8] = {8, 8, 8}, [F_ETC2_SRGB8] = {8, 8, 8},
    [F_ETC2_RGB8A1] = {8, 8, 8, 1}, [F_ETC2_SRGB8A1] = {8, 8, 8, 1},
    [F_EAC_RGBA8] = {8, 8, 8, 8}, [F_EAC_SRGBA8] = {8, 8, 8, 8},
    [F_EAC_R11] = {11}, [F_EAC_R11S] = {11},
    [F_EAC_RG11] = {11, 11}, [F_EAC_RG11S] = {11, 11},
    [F_ASTC4] = {8, 8, 8, 8}, [F_ASTC4_SRGB] = {8, 8, 8, 8},
    [F_L8] = {8}, [F_A8] = {0, 0, 0, 8}, [F_LA8] = {8, 0, 0, 8},
};
static int attachment_format(const att_t *a) {
    if (a->kind == 1) {
        tex_t *t = a->tex;
        if (t && (t->w || t->made)) return t->fmt;
    } else if (a->kind == 2) {
        rb_t *r = a->rb;
        if (r && r->w) return r->fmt;
    }
    return -1;
}

static GLint framebuffer_component_bits(unsigned component) {
    static const uint8_t window_bits[] = {WIN_COLOR_BITS, WIN_COLOR_BITS, WIN_COLOR_BITS, WIN_COLOR_BITS, WIN_DEPTH_BITS, WIN_STENCIL_BITS};
    if (!S.fb) return window_bits[component];
    const fb_t *fb = fb_of(S.fb);
    if (!fb) return 0;
    const att_t *a = component < 4 ? &fb->col[0] : component == 4 ? &fb->depth : &fb->stencil;
    int format = attachment_format(a);
    return format >= 0 ? g_format_bits[format][component] : 0;
}
static int g_get_depth, g_get_miss, g_attrib_depth, g_client_depth;
static void h_glGetFloatv(GLenum, GLfloat *);   /*r70*/   /*r70*/
static const float *mat_of(GLenum p, int *tr) {   /*r70*/
    *tr = p >= 0x84e3 && p <= 0x84e6;
    switch (*tr ? p - 0x84e3 : p == 0xba6 ? 0 : p == 0xba7 ? 1 : p == 0xba8 ? 2 : p == 0x80b1 ? 3 : 9) {
        case 0: return F.modelview.m[F.modelview.top]; case 1: return F.projection.m[F.projection.top];
        case 2: return S.unit < FF_UNITS ? F.texture[S.unit].m[F.texture[S.unit].top] : F.modelview.m[0];
        case 3: return F.color_m.m[F.color_m.top];
    }
    return NULL;
}
static int get_count(GLenum p) {   /*r70*/
    /* r198 (02-2): COMPRESSED_TEXTURE_FORMATS son 28 y
     * MAX_COMPUTE_WORK_GROUP_COUNT/SIZE son 3 tambien para
     * las vias Float/Double/Boolean/Integer64: con 1, esas
     * vias entregaban solo el primer valor y el resto del
     * array del guest quedaba como estuviera. */
    if (p == 0x86a3) return 28;
    if (p == 0x91be || p == 0x91bf) return 3;
    int tr; if (mat_of(p, &tr)) return 16;
    switch (p) { case 0xc22: case 0xb80: case 0x8005: case 0xb00: case 0xb03: case 0xb04: case 0xb06: case 0xb07: case 0xb66: case 0xb53:
        case GL_VIEWPORT: case GL_SCISSOR_BOX: case 0xc23: return 4;
        case 0xb02: case 0x8459: case 0x8129: return 3;
        case 0xb70: case GL_MAX_VIEWPORT_DIMS: case 0xb12: case 0x846d: case 0xb22: case 0xb23: case 0x846e: case 0xb40: case 0x825d: return 2; }   /* r199 (02-4): VIEWPORT_BOUNDS_RANGE son 2 */
    return 1;
}
/* r134: solo la via entera escribe mas que get_count: COMPRESSED_TEXTURE_FORMATS
 * (0x86a3) son 28 y MAX_COMPUTE_WORK_GROUP_COUNT/SIZE (0x91be/0x91bf) son 3;
 * con la copia de get_count=1 el cuerpo desbordaba el heap host (memcpy de 112 B
 * en 4 B) y el writeback entregaba 1. Float/Boolean/Double/Integer64 no pasan
 * de get_count (recortan a 4 o convierten), asi que su copia no crece. */
static int get_count_int(GLenum p) { return get_count(p); }   /* r198 (02-2): el conteo ya es el de todas las vias */
GL(glGetIntegerv, void, GLenum p, GLint *v) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(get_count_int(p)*sizeof *v); if (r132_n0 < 0 || !r132_snap_outz(&r132_s0, v, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 v = (__typeof__(v))r132_s0.host;
 if (!OUT_OK(v)) return;   /*r72*/
    { int tr; const float *m = mat_of(p, &tr); if (m) { for (int i = 0; i < 16; i++) v[i] = glint_f(m[tr ? (i % 4) * 4 + i / 4 : i]);   /* r189 (02-6) */ return; } }   /* r70 */
    { int i = px_index(p); if (i >= 0) { *v = S.px[i]; return; } if (p == 0xcf0) { *v = S.unpack_swap; return; }
      if (p == GL_UNPACK_ROW_LENGTH) { *v = S.unpack_row; return; } i = hint_index(p); if (i >= 0) { *v = S.hint[i]; return; } }
    if (p == GL_BLEND || p == GL_TEXTURE_2D || p == 0xde0 || p == GL_ALPHA_TEST || p == GL_COLOR_TABLE || p == GL_FRAMEBUFFER_SRGB ||
        cap_of(p) || ff_cap_bit(p) >= 0 || cap_bit2(p) >= 0) { *v = (GLint)h_glIsEnabled(p); return; }   /*r70*/
    /* r198 (02-3): el estado booleano solo lo servia
     * glGetBooleanv; por Integerv/Floatv (conversion que
     * GL permite para todo pname) caia a INVALID_ENUM. */
    if (p == 0x0b72) { *v = S.dmask; return; }   // DEPTH_WRITEMASK
    if (p == 0x0c23) { for (int i = 0; i < 4; i++) v[i] = S.cmask[0] >> i & 1; return; }   // COLOR_WRITEMASK
    if (p == 0x80ab) { *v = S.sample_cov_invert; return; }   // SAMPLE_COVERAGE_INVERT
    if (p == 0x0b43) { *v = F.edge; return; }   // EDGE_FLAG
    switch (p) {
        case GL_NUM_EXTENSIONS: *v = NEXTS; return;
        case GL_SHADER_COMPILER: *v = 1; return;   // GLSL sources are translated to Metal
        case GL_NUM_SHADER_BINARY_FORMATS: *v = 0; return;
        case GL_SHADER_BINARY_FORMATS: return;   // the list is empty
        case 0xd52: case 0xd53: case 0xd54: case 0xd55: case 0xd56: case 0xd57:
            *v = framebuffer_component_bits(p - 0xd52); return;   // RED_BITS through STENCIL_BITS
        case GL_MAJOR_VERSION: *v = g_ctx_es ? g_ctx_es->major : 4; return;
        case GL_MINOR_VERSION: *v = g_ctx_es ? g_ctx_es->minor : 5; return;
        case GL_CONTEXT_PROFILE_MASK: *v = g_ctx_profile; return;
        case GL_CONTEXT_FLAGS: *v = 0; return;
        case GL_MAX_CLIP_DISTANCES: *v = NCLIP; return;
        case 0x91b0: *v = 1; return;   // MAX_SHADER_COMPILER_THREADS_ARB
        case 0x8f9e /* PRIMITIVE_RESTART_INDEX */: *v = (GLint)S.restart_index; return;
        case GL_MAX_TEXTURE_SIZE: case GL_MAX_RENDERBUFFER_SIZE: case GL_MAX_CUBE_MAP_TEXTURE_SIZE: *v = 16384; return;
        case GL_MAX_3D_TEXTURE_SIZE: case GL_MAX_ARRAY_TEXTURE_LAYERS: *v = 2048; return;
        case GL_MAX_TEXTURE_BUFFER_SIZE: *v = (GLint)texture_buffer_limit(); return;
        case 0x9198: *v = 256; return;   /* r64: TEXTURE_BUFFER_OFFSET_ALIGNMENT, como el minTexelBufferOffsetAlignment VK */
        case GL_TEXTURE_BINDING_BUFFER: *v = (GLint)S.units[S.unit].tbuf.name; return;
        case GL_MAX_VIEWPORT_DIMS: v[0] = v[1] = 16384; return;
        case GL_MAX_ELEMENTS_VERTICES: case GL_MAX_ELEMENTS_INDICES: *v = 1048576; return;
        case GL_MAX_COLOR_ATTACHMENTS: case GL_MAX_DRAW_BUFFERS: *v = NGL_COLORS; return;
        case 0x0c01: case 0x8825: {   // GL_DRAW_BUFFER and GL_DRAW_BUFFER0
            const fb_t *f = fb_of(S.fb);
            *v = f ? (f->draw[0] ? GL_COLOR_ATTACHMENT0 + f->draw[0] - 1 : 0) : S.default_draw;
            return;
        }
        case GL_MAX_VERTEX_ATTRIBS: case 0x82da: *v = 16; return;   // and MAX_VERTEX_ATTRIB_BINDINGS (vao_t)
        case 0x82d9: *v = 2047; return;   // MAX_VERTEX_ATTRIB_RELATIVE_OFFSET, GL's minimum
        case GL_MAX_TEXTURE_IMAGE_UNITS: *v = 32; return;
        case 0x8b4c: *v = 16; return;   // MAX_VERTEX_TEXTURE_IMAGE_UNITS: the slots a translated shader's table can name (gl_shaders.py)
        case 0x8871: *v = 8; return;   // MAX_TEXTURE_COORDS: the compatibility profile's texture coordinate sets
        case 0x8a2f: *v = NUBO; return;   // MAX_UNIFORM_BUFFER_BINDINGS
        case 0x8a30: *v = 65536; return;   // MAX_UNIFORM_BLOCK_SIZE
        case 0x8a34: *v = 256; return;   // UNIFORM_BUFFER_OFFSET_ALIGNMENT, as NVIDIA's driver reports it
        case GL_MAX_COMBINED_TEXTURE_IMAGE_UNITS: *v = NUNITS; return;
        // Desktop component limits correspond to the ES vector limits below.
        case 0x8b49: case 0x8b4a: *v = 4096; return;   // MAX_FRAGMENT / VERTEX_UNIFORM_COMPONENTS
        case 0x8b4b: *v = 124; return;   // MAX_VARYING_COMPONENTS
        case GL_MAX_VERTEX_UNIFORM_VECTORS: case GL_MAX_FRAGMENT_UNIFORM_VECTORS: *v = 1024; return;
        case GL_MAX_VARYING_VECTORS: *v = 31; return;
        case GL_MAX_SAMPLES: *v = gl_max_samples(); return;   /* r60 */
        case 0x825b: *v = 1; return;   /* r65: MAX_VIEWPORTS */
        /* r199 (02-4): VIEWPORT_SUBPIXEL_BITS/BOUNDS_RANGE y
         * los provoking vertex de viewport array caian a
         * INVALID_ENUM; el rango es el que glViewport ya
         * acota (r195) y el provoking es el primero, como
         * glProvokingVertex sirve. */
        case 0x825c: *v = 4; return;
        case 0x825d: v[0] = -32768; v[1] = 32767; return;
        case 0x825e: case 0x825f: *v = 0x8e4d; return;   // FIRST_VERTEX_CONVENTION
        case 0x8260: *v = 0x8e4d; return;   // UNDEFINED_VERTEX: el primero, como arriba
        case GL_MAX_SAMPLE_MASK_WORDS: *v = 1; return;
        case GL_SAMPLE_BUFFERS: case GL_SAMPLES: *v = 0; return;   // the window surface is not multisampled
        case GL_VIEWPORT: memcpy(v, S.vp, sizeof S.vp); return;
        case GL_SCISSOR_BOX: memcpy(v, S.sc, sizeof S.sc); return;
        case GL_CULL_FACE_MODE: *v = S.cull_face; return;
        case GL_FRONT_FACE: *v = S.front; return;
        // The blend, depth and stencil state the draws are built with; the BACK queries read the back faces' stencil state (S.st[1])
        case 0x8ca0: *v = F.porigin; return; case 0xb08: *v = 1; return;   /* r68 */
        case 0xd58: case 0xd59: case 0xd5a: case 0xd5b: *v = 0; return;
        case 0xb32: *v = F.list_base; return; case 0xb31: *v = 64; return; case 0xd30: *v = 8; return;
        case 0xd31: *v = 8; return; case 0xb54: *v = F.shade ? 0x1d01 : 0x1d00; return; case 0xbf0: *v = F.logic; return; case 0xc40: *v = F.rmode; return;   /* r69 */
        case 0xd70: *v = F.nname; return; case 0xd71: *v = 64; return; case 0xdf4: *v = F.sel_n; return; case 0xdf1: *v = F.fb_n; return; case 0xdf2: *v = F.fb_type; return;
        case 0xb25: *v = F.stip[1]; return; case 0xb26: *v = F.stip[0]; return; case 0xb55: *v = F.cm[0]; return; case 0xb56: *v = F.cm[1]; return;
        case 0xb65: *v = glint_f(F.fog[0]); return; case 0x8450: *v = glint_f(F.fog[9]); return; case 0x81f8: *v = glint_f(F.lm[6]); return;   /* r189 (02-6) */
        case 0x80c9: case 0x0be1: *v = (GLint)S.bsrc[0]; return;   // BLEND_SRC_RGB, and the compatibility profile's BLEND_SRC
        case 0x80c8: case 0x0be0: *v = (GLint)S.bdst[0]; return;   // BLEND_DST_RGB, BLEND_DST
        case 0x80cb: *v = (GLint)S.bsa[0]; return;   // BLEND_SRC_ALPHA
        case 0x80ca: *v = (GLint)S.bda[0]; return;   // BLEND_DST_ALPHA
        case 0x8009: *v = (GLint)S.eqc[0]; return;   // BLEND_EQUATION_RGB (BLEND_EQUATION)
        case 0x883d: *v = (GLint)S.eqa[0]; return;   // BLEND_EQUATION_ALPHA
        case 0x0b74: *v = (GLint)S.dfunc; return;   // DEPTH_FUNC
        case 0x0b92: case 0x8800: *v = (GLint)S.st[p != 0x0b92].func; return;    // STENCIL_FUNC, STENCIL_BACK_FUNC
        case 0x0b93: case 0x8ca4: *v = (GLint)S.st[p != 0x0b93].mask; return;    // STENCIL_VALUE_MASK, STENCIL_BACK_VALUE_MASK
        case 0x0b94: case 0x8801: *v = (GLint)S.st[p != 0x0b94].fail; return;    // STENCIL_FAIL, STENCIL_BACK_FAIL
        case 0x0b95: case 0x8802: *v = (GLint)S.st[p != 0x0b95].zfail; return;   // STENCIL_PASS_DEPTH_FAIL, STENCIL_BACK_PASS_DEPTH_FAIL
        case 0x0b96: case 0x8803: *v = (GLint)S.st[p != 0x0b96].pass; return;    // STENCIL_PASS_DEPTH_PASS, STENCIL_BACK_PASS_DEPTH_PASS
        case 0x0b97: case 0x8ca3: {   // STENCIL_REF, STENCIL_BACK_REF: clamped to the draw framebuffer's stencil bits, as GL reports it
            GLint ref = S.st[p != 0x0b97].ref, max = (1 << framebuffer_component_bits(5)) - 1;
            *v = ref < 0 ? 0 : ref > max ? max : ref; return;
        }
        case 0x0b98: case 0x8ca5: *v = (GLint)S.st[p != 0x0b98].wmask; return;   // STENCIL_WRITEMASK, STENCIL_BACK_WRITEMASK
        case GL_FRAMEBUFFER_BINDING: *v = S.fb; return;   // and DRAW_FRAMEBUFFER_BINDING
        case GL_READ_FRAMEBUFFER_BINDING: *v = S.read_fb; return;
        case GL_RENDERBUFFER_BINDING: *v = S.rb.name; return;
        case GL_CURRENT_PROGRAM: *v = S.prog; return;
        case 0x8894: *v = S.array_buf.name; return;   // ARRAY_BUFFER_BINDING
        case 0x8895: *v = cur_vao()->ebo.name; return;   // ELEMENT_ARRAY_BUFFER_BINDING
        case 0x8a28: *v = S.uniform_buf.name; return;   // UNIFORM_BUFFER_BINDING
        case GL_PIXEL_PACK_BUFFER_BINDING: *v = S.pack_buf.name; return;
        case GL_PIXEL_UNPACK_BUFFER_BINDING: *v = S.unpack_buf.name; return;
        case 0x85b5: *v = S.vao; return;   // VERTEX_ARRAY_BINDING
        case 0x8069: *v = S.units[S.unit].t2d.name; return;   // TEXTURE_BINDING_2D
        case GL_TEXTURE_BINDING_CUBE_MAP: *v = S.units[S.unit].tcube.name; return;
        case GL_TEXTURE_BINDING_3D: *v = S.units[S.unit].t3d.name; return;
        case GL_TEXTURE_BINDING_2D_ARRAY: *v = S.units[S.unit].t2da.name; return;
        case 0x84e0: *v = GL_TEXTURE0 + S.unit; return;   // ACTIVE_TEXTURE
        case GL_MAX_TEXTURE_MAX_ANISOTROPY: *v = 16; return;
        case GL_UNPACK_ALIGNMENT: *v = S.unpack_align; return;
        case GL_PACK_ALIGNMENT: *v = S.pack_align; return;
        /*r70*/
        case 0x9315: case 0x9316: *v = 16384; return; case 0x9317: *v = 2048; return;
        case 0x9318: case 0x910e: case 0x910f: *v = gl_max_samples(); return; case 0x9110: *v = 1; return;
        case 0x88fc: *v = 1; return; case 0x82e5: *v = 2048; return;   // MAX_DUAL_SOURCE_DRAW_BUFFERS, MAX_VERTEX_ATTRIB_STRIDE
        case 0x8905: *v = 7; return; case 0x8904: *v = -8; return; case 0x84fd: *v = 15; return; case 0x84f8: *v = 0; return;
        case 0x9143: *v = 1024; return; case 0x9144: *v = 0; return; case 0x826c: *v = 64; return; case 0x826d: *v = 0; return;
        case 0x82e8: *v = 256; return; case 0x87fe: *v = 0; return; case 0x87ff: return;   // label, program binary
        case 0x8a2b: case 0x8a2d: *v = 12; return; case 0x8a2e: *v = 36; return; case 0x826e: *v = 1024; return;
        case 0x9122: *v = 64; return; case 0x9125: *v = 128; return; case 0x8a31: case 0x8a33: *v = 35328; return;
        case 0x8de7: *v = 256; return; case 0x8de8: *v = 1024; return;
        case 0x8b9b: *v = GL_RGBA; return; case 0x8b9a: *v = GL_UNSIGNED_BYTE; return;
        case 0x86a2: *v = 28; return;
        case 0x86a3: { static const GLint cf[28] = {0x83f0,0x83f1,0x83f2,0x83f3,0x8c4c,0x8c4d,0x8c4e,0x8c4f,0x8dbb,0x8dbc,0x8dbd,0x8dbe,
            0x8e8c,0x8e8d,0x8e8e,0x8e8f,0x9270,0x9271,0x9272,0x9273,0x9274,0x9275,0x9276,0x9277,0x9278,0x9279,0x93b0,0x93d0};
            memcpy(v, cf, sizeof cf); return; }
        case 0xc02: { const fb_t *f = fb_of(S.read_fb);   // READ_BUFFER
            *v = f ? f->read ? GL_COLOR_ATTACHMENT0 + f->read - 1 : 0 : (GLint)S.default_read_e; return; }
        case 0x8826: case 0x8827: case 0x8828: case 0x8829: case 0x882a: case 0x882b: case 0x882c: {   // DRAW_BUFFER1..7
            const fb_t *f = fb_of(S.fb); int i = (int)(p - 0x8825);
            *v = f && f->draw[i] ? GL_COLOR_ATTACHMENT0 + f->draw[i] - 1 : 0; return; }
        case 0x8f36: *v = S.copy_buf[0].name; return; case 0x8f37: *v = S.copy_buf[1].name; return;
        case 0x8919: *v = S.units[S.unit].samp.name; return;   // SAMPLER_BINDING
        case 0x84e1: *v = GL_TEXTURE0 + F.client_unit; return;   // CLIENT_ACTIVE_TEXTURE
        case 0xba0: *v = (GLint)F.mode; return;
        case 0xba3: *v = F.modelview.top + 1; return; case 0xba4: *v = F.projection.top + 1; return;
        case 0xba5: *v = S.unit < FF_UNITS ? F.texture[S.unit].top + 1 : 1; return; case 0x80b2: *v = F.color_m.top + 1; return;
        case 0xd36: case 0xd38: case 0xd39: case 0x80b3: *v = FF_DEPTH; return; case 0xd35: case 0xd3b: *v = 16; return;
        case 0xbb0: *v = g_attrib_depth; return; case 0xbb1: *v = g_client_depth; return;
        case 0xb40: v[0] = 0x1b00 + S.pmode[0]; v[1] = 0x1b00 + S.pmode[1]; return;   // POLYGON_MODE
        case 0xbc1: *v = (GLint)F.afunc; return;   // ALPHA_TEST_FUNC
        case 0xc21: *v = (GLint)F.idx_mask; return; case 0xb91: *v = S.clear_s; return;   // INDEX_WRITEMASK, STENCIL_CLEAR_VALUE
        case 0x8068: case 0x8c1c: case 0x84f6: case 0x9104: case 0x9105: case 0x900a: *v = 0; return;   // TEXTURE_BINDING_1D/1D_ARRAY/RECTANGLE/2D_MS/2D_MS_ARRAY/CUBE_ARRAY
        case 0x8c8f: case 0x8e25: case 0x90d2: case 0x8f3f: case 0x90ee: case 0x9192: case 0x92c0: case 0x825a: *v = 0; return;   // TF/SSBO/indirect/query/atomic/pipeline bindings
    }
    if ((p >= 0x886c && p <= 0x886d) || p == 0x8a2c || p == 0x8a32 || p == 0x8c29 || (p >= 0x8c8a && p <= 0x8c8c) ||
        (p >= 0x8ddf && p <= 0x8de1) || (p >= 0x8e70 && p <= 0x8e71) || (p >= 0x8e7d && p <= 0x8e8a) ||
        (p >= 0x8f38 && p <= 0x8f39) || p == 0x906d || (p >= 0x90ca && p <= 0x90de) || p == 0x90eb ||
        (p >= 0x9123 && p <= 0x9124) || (p >= 0x91bb && p <= 0x91bf) || (p >= 0x8262 && p <= 0x8266) ||
        (p >= 0x92cc && p <= 0x92dc)) {   /*r70*/
        int n = p == 0x91be || p == 0x91bf ? 3 : 1; for (int i = 0; i < n; i++) v[i] = 0; return;
    }
    if (!g_get_depth) {   /*r70*/
        GLfloat f[28] = {0}; g_get_depth = 1; g_get_miss = 0; h_glGetFloatv(p, f); g_get_depth = 0;
        if (!g_get_miss) { int n = get_count(p); if (n > 28) n = 28; for (int i = 0; i < n; i++) v[i] = glint_f(f[i]); return;   /* r189 (02-6); r198 (02-2) */ }
    }
    gl_error(GL_INVALID_ENUM);   /*r70*/
    static GLenum seen[32]; static int n;
    int known = 0; for (int i = 0; i < n; i++) known |= seen[i] == p;
    if (!known && n < 32) { seen[n++] = p; GLOG("[RED] glGetIntegerv(%#x) not implemented", p); }
}
GL(glGetIntegeri_v, void, GLenum target, GLuint index, GLint *v) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 /* r199 (02-5): VIEWPORT y COLOR_WRITEMASK indexados
  * escriben 4 y la copia era de 1 (gemelo del grave de
  * r198 (02-1) en Booleani); BLEND/SCISSOR_TEST indexados
  * caian a INVALID_ENUM pese a servirse en Booleani. */
 { int64_t r132_n0 = (int64_t)((target==GL_SCISSOR_BOX||target==GL_VIEWPORT||target==0x0c23?4:target==0x0b70?2:1)*sizeof *v); if (r132_n0 < 0 || !r132_snap_outz(&r132_s0, v, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }   /* r200 (02-3): DEPTH_RANGE indexado escribe 2 */
 v = (__typeof__(v))r132_s0.host;
 if (!OUT_OK(v)) return;   /*r72*/
    switch (target) {
        case GL_VIEWPORT:
            if (index) { gl_error(GL_INVALID_VALUE); return; }
            memcpy(v, S.vp, sizeof S.vp); return;
        case 0x0c23:   // COLOR_WRITEMASK
            if (index >= NGL_COLORS) { gl_error(GL_INVALID_VALUE); return; }
            for (int i = 0; i < 4; i++) v[i] = S.cmask[index] >> i & 1;
            return;
        case GL_BLEND:
            if (index >= NGL_COLORS) { gl_error(GL_INVALID_VALUE); return; }
            *v = S.blend[index]; return;
        case GL_SCISSOR_TEST:
            if (index) { gl_error(GL_INVALID_VALUE); return; }
            *v = S.scissor; return;
        case 0x8a28:   // GL_UNIFORM_BUFFER_BINDING
            if (index >= NUBO) { gl_error(GL_INVALID_VALUE); return; }
            *v = (GLint)S.ubo[index].buf.name; return;
        case 0x8a29:   // GL_UNIFORM_BUFFER_START
            if (index >= NUBO) { gl_error(GL_INVALID_VALUE); return; }
            *v = S.ubo[index].off > INT32_MAX ? INT32_MAX : (GLint)S.ubo[index].off; return;   /* r193 (02-6): truncaba a negativo */
        case 0x8a2a:   // GL_UNIFORM_BUFFER_SIZE
            if (index >= NUBO) { gl_error(GL_INVALID_VALUE); return; }
            *v = S.ubo[index].size > INT32_MAX ? INT32_MAX : (GLint)S.ubo[index].size; return;   /* r193 (02-6) */
        case 0x8e52: if (index) { gl_error(GL_INVALID_VALUE); return; } *v = (GLint)S.sample_mask; return;   /*r70*/
        case GL_SCISSOR_BOX: if (index) { gl_error(GL_INVALID_VALUE); return; } memcpy(v, S.sc, sizeof S.sc); return;   /* r70 */
        case 0x0b70:   /* r200 (02-3): DEPTH_RANGE indexado solo
                        * lo servia Floati; la conversion entera
                        * es la de glGetIntegerv (glint_f). */
            if (index) { gl_error(GL_INVALID_VALUE); return; }
            v[0] = glint_f(S.dnear); v[1] = glint_f(S.dfar); return;
        case 0x8c8f: case 0x90d2: case 0x92c0: *v = 0; return;   /*r70*/
        /* r63: blend por attachment */
        case 0x80c9: case 0x80c8: case 0x80cb: case 0x80ca: case 0x8009: case 0x883d:
            if (index >= NGL_COLORS) { gl_error(GL_INVALID_VALUE); return; }
            *v = (GLint)(target == 0x80c9 ? S.bsrc[index] : target == 0x80c8 ? S.bdst[index] : target == 0x80cb ? S.bsa[index] : target == 0x80ca ? S.bda[index] : target == 0x8009 ? S.eqc[index] : S.eqa[index]); return;
    }
    RED1("glGetIntegeri_v(%#x, %u) not implemented", target, index); gl_error(GL_INVALID_ENUM);
}
GL(glGetBooleanv, void, GLenum p, uint8_t *v) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(get_count(p)*sizeof *v); if (r132_n0 < 0 || !r132_snap_outz(&r132_s0, v, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 v = (__typeof__(v))r132_s0.host;
 if (!OUT_OK(v)) return;   /*r72*/
    switch (p) {
        case GL_SHADER_BINARY_FORMATS: return;
        case 0x0b72: *v = S.dmask; return;   // DEPTH_WRITEMASK
        case 0x0c23: for (int i = 0; i < 4; i++) v[i] = S.cmask[0] >> i & 1; return;   // COLOR_WRITEMASK
        case GL_FRAMEBUFFER_SRGB: *v = S.srgb; return;
        case 0xb43: *v = F.edge; return;   /* r68 */
    }
    if (p == 0x80ab) { *v = S.sample_cov_invert; return; }   /*r70*/
    if (p == GL_BLEND || p == GL_TEXTURE_2D || p == 0xde0 || p == GL_ALPHA_TEST || p == GL_COLOR_TABLE) { *v = (uint8_t)h_glIsEnabled(p); return; }   /* r70 */
    { int b = ff_cap_bit(p); if (b >= 0) { *v = F.caps >> b & 1; return; } }   /* r69 */
    { int b = cap_bit2(p); if (b >= 0) { *v = (uint8_t)(S.caps2 >> b & 1); return; } }   /* r70 */
    if (p == 0xb51 || p == 0xb52) { *v = F.lm[p - 0xb51 + 4] != 0; return; }
    uint8_t *c = cap_of(p); if (c) { *v = *c; return; }
    /* r198 (02-2): solo se convertia el primer valor; un
     * pname de varios (VIEWPORT, COLOR_CLEAR_VALUE,
     * COMPRESSED_TEXTURE_FORMATS) salia con el resto a 0. */
    GLint iv[28] = {0}; h_glGetIntegerv(p, iv);
    { int n = get_count(p); if (n > 28) n = 28; for (int i = 0; i < n; i++) v[i] = iv[i] != 0; }   /*r70*/
}
GL(glGetBooleani_v, void, GLenum target, GLuint index, uint8_t *v) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 /* r198 (02-1): COLOR_WRITEMASK escribe 4 booleanos y la
  * copia era de 1 byte: desbordaba el heap host y al guest
  * solo le llegaba el primero. */
 { int64_t r132_n0 = (int64_t)((target==GL_SCISSOR_BOX||target==GL_VIEWPORT||target==0x0c23?4:target==0x0b70?2:1)*sizeof *v); if (r132_n0 < 0 || !r132_snap_outz(&r132_s0, v, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }   /* r200 (02-3) */
 v = (__typeof__(v))r132_s0.host;
 if (!OUT_OK(v)) return;   /*r72*/   /* r63 */
    if (target == GL_SCISSOR_TEST) { if (index) { gl_error(GL_INVALID_VALUE); return; } *v = S.scissor; return; }   /* r70 */
    /* r200 (02-3): VIEWPORT/SCISSOR_BOX/DEPTH_RANGE
     * indexados caian a INVALID_ENUM en Booleani pese a
     * servirse en Integeri/Floati (la copia de SCISSOR_BOX
     * ya era de 4 desde r198, pero el cuerpo no lo servia). */
    if (target == GL_VIEWPORT || target == GL_SCISSOR_BOX) {
        if (index) { gl_error(GL_INVALID_VALUE); return; }
        const GLint *src = target == GL_VIEWPORT ? S.vp : S.sc;
        for (int i = 0; i < 4; i++) v[i] = src[i] != 0;
        return;
    }
    if (target == 0x0b70) {
        if (index) { gl_error(GL_INVALID_VALUE); return; }
        v[0] = S.dnear != 0; v[1] = S.dfar != 0; return;
    }
    if (index >= NGL_COLORS) { gl_error(GL_INVALID_VALUE); return; }
    if (target == GL_BLEND) { *v = S.blend[index]; return; }
    if (target == 0x0c23) { for (int i = 0; i < 4; i++) v[i] = S.cmask[index] >> i & 1; return; }   // COLOR_WRITEMASK
    RED1("glGetBooleani_v(%#x, %u) not implemented", target, index); gl_error(GL_INVALID_ENUM);
}
GL(glGetFloatv, void, GLenum p, GLfloat *v) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(get_count(p)*sizeof *v); if (r132_n0 < 0 || !r132_snap_outz(&r132_s0, v, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 v = (__typeof__(v))r132_s0.host;
 if (!OUT_OK(v)) return;   /*r72*/
    { int tr; const float *m = mat_of(p, &tr); if (m) { for (int i = 0; i < 16; i++) v[i] = m[tr ? (i % 4) * 4 + i / 4 : i]; return; } }   /* r70 */
    switch (p) {
        case GL_NUM_SHADER_BINARY_FORMATS: *v = 0; return;
        case GL_SHADER_BINARY_FORMATS: return;
        case 0x0b70: v[0] = S.dnear; v[1] = S.dfar; return;   // DEPTH_RANGE
        case GL_MAX_TEXTURE_LOD_BIAS: *v = 15; return;
        case GL_MAX_TEXTURE_MAX_ANISOTROPY: *v = 16; return;
        case GL_VIEWPORT: for (int i = 0; i < 4; i++) v[i] = (float)S.vp[i]; return;
        case GL_POINT_SIZE: *v = S.psize; return;
        case GL_BLEND_COLOR: memcpy(v, S.blend_c, sizeof S.blend_c); return;
        case GL_POINT_SIZE_RANGE: case GL_ALIASED_POINT_SIZE_RANGE: v[0] = 1; v[1] = 511; return;   // Metal's largest point
        case 0x8c37 /* MIN_SAMPLE_SHADING_VALUE */: *v = S.min_sample_shading; return;   /* r61 */
        case 0x80aa /* SAMPLE_COVERAGE_VALUE */: *v = S.sample_cov; return;   /* r61 */
        case 0xb00: memcpy(v, F.color, 16); return; case 0xb02: memcpy(v, F.norm, 12); return;   /* r68 CURRENT_* */
        case 0xb04: memcpy(v, F.rast_c, 16); return; case 0xb06: memcpy(v, F.rast_tc, 16); return;   /* r199 (02-3) */
        case 0xb03: memcpy(v, S.va[8], 16); return; case 0xb07: memcpy(v, F.rast, 16); return;
        case 0x8459: memcpy(v, F.sec, 12); return; case 0x8453: *v = F.fogc; return; case 0xb01: *v = F.idx; return;
        case 0x8126: *v = F.ppar[0]; return; case 0x8127: *v = F.ppar[1]; return; case 0x8128: *v = F.ppar[2]; return;
        case 0x8129: memcpy(v, F.ppar + 3, 12); return;
        case 0xb62: *v = F.fog[1]; return; case 0xb63: *v = F.fog[2]; return; case 0xb64: *v = F.fog[3]; return; case 0xb66: memcpy(v, F.fog + 4, 16); return;   /* r69 */
        case 0xb53: memcpy(v, F.lm, 16); return; case 0xd16: *v = F.zoom[0]; return; case 0xd17: *v = F.zoom[1]; return;
        /*r70*/
        case 0xc22: memcpy(v, S.clear_c, 16); return; case 0xb73: *v = (GLfloat)S.clear_d; return;
        case 0xb80: memcpy(v, F.accum, 16); return; case 0xc20: *v = F.clear_idx; return;
        case 0xb21: *v = S.lwidth; return; case 0x8038: *v = S.pfactor; return; case 0x2a00: *v = S.punits; return; case 0x8e1b: *v = S.pclamp; return;
        case 0xbc2: *v = F.aref; return;   // ALPHA_TEST_REF
        case GL_SCISSOR_BOX: for (int i = 0; i < 4; i++) v[i] = (GLfloat)S.sc[i]; return;
        case 0xb22: case 0x846e: v[0] = v[1] = 1; return; case 0xb23: *v = 0; return;   // SMOOTH/ALIASED_LINE_WIDTH_RANGE, granularity
        case 0xb13: *v = 0; return;   // SMOOTH_POINT_SIZE_GRANULARITY
    }
    if (g_get_depth) { g_get_miss = 1; return; }   /* r70 */
    { GLint iv[28] = {0}; g_get_depth = 1; h_glGetIntegerv(p, iv); g_get_depth = 0;   /*r70*/
      int n = get_count(p); if (n > 28) n = 28; for (int i = 0; i < n; i++) v[i] = (GLfloat)iv[i]; }   /* r198 (02-2) */
}

// ---------- Buffers and vertex arrays ----------
static void buf_gen(GLsizei n, GLuint *out, int created) {
    if (!gen_count_ok(n, out, created ? "glCreateBuffers" : "glGenBuffers")) return;
    for (GLsizei i = 0; i < n; i++) {
        out[i] = name_new(NAME_TAB(g_bufs, g_nbufs, g_capbufs), sizeof(buf_t));
        if (out[i]) { g_bufs[out[i]]->refs = 1; g_bufs[out[i]]->created = (uint8_t)created; }
    }
}
GL(glGenBuffers, void, GLsizei n, GLuint *out) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(r132_bytes(n,sizeof *out,1<<20)); if (r132_n0 < 0 || !r132_snap_outz(&r132_s0, out, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 out = (__typeof__(out))r132_s0.host;
 buf_gen(n, out, 0); }
GL(glCreateBuffers, void, GLsizei n, GLuint *out) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(r132_bytes(n,sizeof *out,1<<20)); if (r132_n0 < 0 || !r132_snap_outz(&r132_s0, out, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 out = (__typeof__(out))r132_s0.host;

    if (n < 0) { gl_error(GL_INVALID_VALUE); return; }
    buf_gen(n, out, 1);
}
GL(glDeleteBuffers, void, GLsizei n, const GLuint *b) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(r132_bytes(n,sizeof *b,1<<20)); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, b, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 b = (__typeof__(b))r132_s0.host;

    if (!DEL_OK(n,b)) return;
    // GL unbinds a deleted buffer from the current context and current vertex array; other vertex arrays, shared contexts and buffer textures retain it until unbound (OpenGL §5.1.2–3)
    for (GLsizei i = 0; i < n; i++) {
        buf_t *x = buf_of(b[i]); if (!x) continue;
        g_bufs[b[i]] = NULL; name_release(NAME_TAB(g_bufs, g_nbufs, g_capbufs), b[i]);
        for (int j = 0; j < NUNITS; j++) {
            tex_t *t = S.units[j].tbuf.obj;
            if (t && t->buffer == x) texture_buffer_attach(t, NULL);
        }
        vao_t *v = cur_vao();
        if (S.array_buf.obj == x) buf_bind_set(&S.array_buf, 0, NULL);
        if (S.uniform_buf.obj == x) buf_bind_set(&S.uniform_buf, 0, NULL);
        if (v->ebo.obj == x) buf_bind_set(&v->ebo, 0, NULL);
        if (S.texture_buf.obj == x) buf_bind_set(&S.texture_buf, 0, NULL);
        if (S.pack_buf.obj == x) buf_bind_set(&S.pack_buf, 0, NULL);
        if (S.unpack_buf.obj == x) buf_bind_set(&S.unpack_buf, 0, NULL);
        for (int j = 0; j < 2; j++) if (S.copy_buf[j].obj == x) buf_bind_set(&S.copy_buf[j], 0, NULL);   /* r65 */
        for (int j = 0; j < NUBO; j++) if (S.ubo[j].buf.obj == x) {
            buf_bind_set(&S.ubo[j].buf, 0, NULL); S.ubo[j].off = 0; S.ubo[j].size = 0;
        }
        for (int j = 0; j < 16; j++) if (v->b[j].buf.obj == x) buf_bind_set(&v->b[j].buf, 0, NULL);
        buf_release(x);
    }
}
GL(glBindBuffer, void, GLenum target, GLuint b) {
    buf_bind_t *slot = target == GL_ARRAY_BUFFER ? &S.array_buf :
        target == GL_ELEMENT_ARRAY_BUFFER ? &cur_vao()->ebo :
        target == GL_UNIFORM_BUFFER ? &S.uniform_buf :
        target == GL_TEXTURE_BUFFER ? &S.texture_buf :
        target == GL_PIXEL_PACK_BUFFER ? &S.pack_buf :
        target == GL_PIXEL_UNPACK_BUFFER ? &S.unpack_buf :
        target == 0x8f36 || target == 0x8f37 ? &S.copy_buf[target - 0x8f36] : NULL;   /* r65: COPY_READ/WRITE */
    if (!slot) { if (target != 0x8c8e && target != 0x90d2 && target != 0x92c0 && target != 0x8f3f && target != 0x90ee && target != 0x9192) gl_error(GL_INVALID_ENUM); RED1("glBindBuffer target %#x not implemented", target); return; }   /*r71: TF/SSBO/atomic/indirect/query validos no impl.*/
    buf_t *obj = buf_of(b);
    /* r254 (03-2): un nombre que glGenBuffers no dio se ligaba sin
     * objeto y sin error: glIsBuffer decia false tras el bind y
     * glBufferData rechazaba «no buffer bound». GL crea el buffer en
     * su primer bind, como ya hacian textura/FBO/RBO; si no nace
     * (cota/OOM, error ya puesto) el binding anterior se queda. */
    if (b && !obj) { if (b > 1u << 20) { RED1("glBindBuffer of name %u", b); return; } obj = buf_at(b); if (!obj) return; }
    buf_bind_set(slot, b, obj);
    if (obj) obj->created = 1;
}
// A uniform buffer binding point: the buffer and the range a named uniform block of a program bound to that point reads (bind_blocks); both calls also bind the generic target
static void ubo_bind(GLenum target, GLuint index, GLuint b, GLintptr off, GLsizeiptr size, const char *fn) {
    if (target != GL_UNIFORM_BUFFER) { if (target != 0x8c8e && target != 0x90d2 && target != 0x92c0) gl_error_at(GL_INVALID_ENUM, fn); RED1("%s target %#x not implemented", fn, target); return; }   /*r71: TF/SSBO/atomic validos no impl.*/
    if (index >= NUBO || off < 0 || size < 0 || (b && !size && strstr(fn, "Range"))) { gl_error_at(GL_INVALID_VALUE, fn); return; }   /*r71*/
    buf_t *obj = buf_of(b);
    if (b && !obj) { if (b > 1u << 20) { RED1("%s of name %u", fn, b); return; } obj = buf_at(b); if (!obj) return; }   /* r254 (03-2): idem glBindBuffer */
    if (obj) obj->created = 1;
    buf_bind_set(&S.uniform_buf, b, obj);
    buf_bind_set(&S.ubo[index].buf, b, obj);
    S.ubo[index].off = b ? off : 0; S.ubo[index].size = b ? size : 0;
}
GL(glBindBufferRange, void, GLenum target, GLuint index, GLuint b, GLintptr off, GLsizeiptr size) { ubo_bind(target, index, b, off, size, __func__); }
GL(glBindBufferBase, void, GLenum target, GLuint index, GLuint b) { ubo_bind(target, index, b, 0, 0, __func__); }
/* r64: multi-bind de buffers/samplers (core 4.4) ausente con glBindTextures servido; cada elemento es el singular. */
GL(glBindBuffersBase, void, GLenum target, GLuint first, GLsizei n, const GLuint *bufs) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(r132_bytes(n,sizeof *bufs,1<<20)); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, bufs, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 bufs = (__typeof__(bufs))r132_s0.host;

    if (!RANGE_OK(first, n, NUBO, GL_INVALID_VALUE)) return;   /*r72: parcial/envoltura; bufs NULL desliga*/
    for (GLsizei i = 0; i < n; i++) ubo_bind(target, first + (GLuint)i, bufs ? bufs[i] : 0, 0, 0, __func__);
}
GL(glBindBuffersRange, void, GLenum target, GLuint first, GLsizei n, const GLuint *bufs, const GLintptr *offs, const GLsizeiptr *sizes) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_snap_t r132_s1 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_snap_t r132_s2 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(r132_bytes(n,sizeof *bufs,1<<20)); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, bufs, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 { int64_t r132_n1 = (int64_t)(r132_bytes(n,sizeof *offs,1<<20)); if (r132_n1 < 0 || !r132_snap_in(&r132_s1, offs, (size_t)r132_n1)) { gl_error(GL_INVALID_VALUE); return; } }
 { int64_t r132_n2 = (int64_t)(r132_bytes(n,sizeof *sizes,1<<20)); if (r132_n2 < 0 || !r132_snap_in(&r132_s2, sizes, (size_t)r132_n2)) { gl_error(GL_INVALID_VALUE); return; } }
 bufs = (__typeof__(bufs))r132_s0.host;
 offs = (__typeof__(offs))r132_s1.host;
 sizes = (__typeof__(sizes))r132_s2.host;

    if (!RANGE_OK(first, n, NUBO, GL_INVALID_VALUE)) return;   /*r72*/
    if (bufs && n && (!offs || !sizes)) { gl_error(GL_INVALID_VALUE); return; }   /*r73*/
    for (GLsizei i = 0; i < n; i++) ubo_bind(target, first + (GLuint)i, bufs ? bufs[i] : 0, bufs && offs ? offs[i] : 0, bufs && sizes ? sizes[i] : 0, __func__);
}
static buf_t *bound_buf(GLenum target) {
    if (!buf_tgt_ok(target) && !buf_tgt_unimpl(target)) gl_error(GL_INVALID_ENUM);   /*r73*/
    return target == GL_ARRAY_BUFFER ? S.array_buf.obj : target == GL_ELEMENT_ARRAY_BUFFER ? cur_vao()->ebo.obj :
           target == GL_UNIFORM_BUFFER ? S.uniform_buf.obj : target == GL_TEXTURE_BUFFER ? S.texture_buf.obj :
           target == GL_PIXEL_PACK_BUFFER ? S.pack_buf.obj : target == GL_PIXEL_UNPACK_BUFFER ? S.unpack_buf.obj :
           target == 0x8f36 || target == 0x8f37 ? S.copy_buf[target - 0x8f36].obj : NULL;   /* r65 */
}
GL(glIsBuffer, uint32_t, GLuint b) { buf_t *x = buf_of(b); return x && x->created; }
static int buf_param(buf_t *b, GLenum p, int64_t *v) { if (!v) return 0;   /*r72*/
    switch (p) {
        case 0x8764: *v = (int64_t)b->size; return 1;
        case 0x8765: *v = b->usage ? b->usage : 0x88e4; return 1;
        case 0x88bb: *v = !b->mapped ? 0 : (b->map_access & 3) == 3 ? GL_READ_WRITE : b->map_access & 1 ? GL_READ_ONLY : GL_WRITE_ONLY; return 1;
        case 0x88bc: *v = b->mapped; return 1;
        case 0x821f: *v = b->immutable != 0; return 1;
        case 0x8220: *v = b->storage_flags; return 1;
        case 0x911f: *v = b->mapped ? b->map_access : 0; return 1;
        case 0x9120: *v = b->mapped ? b->map_off : 0; return 1;
        case 0x9121: *v = b->mapped ? b->map_len : 0; return 1;
    }
    return 0;
}
GL(glGetBufferParameteriv, void, GLenum target, GLenum p, GLint *v) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *v); if (r132_n0 < 0 || !r132_snap_outz(&r132_s0, v, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 v = (__typeof__(v))r132_s0.host;

    if (!OUT_OK(v)) return;   /*r72*/
    buf_t *b = bound_buf(target);
    if (!b) { gl_error(target == GL_ARRAY_BUFFER || target == GL_ELEMENT_ARRAY_BUFFER || target == GL_UNIFORM_BUFFER || target == GL_TEXTURE_BUFFER || target == GL_PIXEL_PACK_BUFFER || target == GL_PIXEL_UNPACK_BUFFER || target == 0x8f36 || target == 0x8f37 ? GL_INVALID_OPERATION : GL_INVALID_ENUM); return; }
    int64_t x; if (buf_param(b, p, &x)) { *v = (GLint)x; return; }
    gl_error(GL_INVALID_ENUM); RED1("glGetBufferParameteriv(%#x) not implemented", p);
}
GL(glGetBufferPointerv, void, GLenum target, GLenum p, void **v) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *v); if (r132_n0 < 0 || !r132_snap_outz(&r132_s0, v, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 v = (__typeof__(v))r132_s0.host;

    if (!OUT_OK(v)) return;   /*r72*/
    buf_t *b = bound_buf(target);
    if (!b) { gl_error(GL_INVALID_OPERATION); return; }
    if (p != 0x88bd) { gl_error(GL_INVALID_ENUM); return; }   // GL_BUFFER_MAP_POINTER
    *v = b->mapped ? b->map_ptr : NULL;
}
static int buf_usage_valid(GLenum usage) {
    return (usage >= 0x88e0 && usage <= 0x88e2) || (usage >= 0x88e4 && usage <= 0x88e6) || (usage >= 0x88e8 && usage <= 0x88ea);   // STREAM/STATIC/DYNAMIC _DRAW/_READ/_COPY
}
// Orphaning: data for a buffer a pending command buffer may still read goes into a new MTLBuffer, so draws already encoded keep the old contents
static void buf_data(buf_t *b, GLsizeiptr size, const void *data, GLenum usage, const char *fn) {
    if (size < 0) { gl_error_at(GL_INVALID_VALUE, fn); return; }
    if (b->immutable) { gl_error_at(GL_INVALID_OPERATION, fn); return; }
    if (size == 0) { b->mb = nil; b->size = 0; b->use = 0; b->write_use = 0; b->usage = usage; b->mapped = 0; b->map_ptr = NULL; return; }
    @autoreleasepool {
        NSUInteger mb_len = b->mb ? b->mb.length : 0;   /* r165 (02-9): mb.length dos veces por glBufferData */
        /* r206 (02-4): el orphan solo miraba use (lectura GPU); con
         * una escritura GPU en vuelo (readback a PBO, write_use) el
         * mismo MTLBuffer se reutilizaba, el memcpy de abajo corria
         * contra el blit y write_use se limpiaba sin esperar: datos
         * corruptos y ningun map posterior esperaba ya. */
        uint64_t done = atomic_load(&g_done);
        if (!b->mb || mb_len < (NSUInteger)size || b->use > done || b->write_use > done || mb_len > (NSUInteger)size * 2 + 4096) {
            id<MTLBuffer> nb = [g_dev newBufferWithLength:((NSUInteger)size + 15) & ~(NSUInteger)15 options:MTLResourceStorageModeShared];
            if (!nb) { gl_error_at(GL_OUT_OF_MEMORY, fn); return; }
            b->mb = nb;
        }
        b->size = size; b->use = 0; b->write_use = 0; b->usage = usage; b->mapped = 0; b->map_ptr = NULL; b->storage_flags = 0;
        void *dst = b->mb.contents;   /* r165 (02-9) */
        if (data) memcpy(dst, data, size); else memset(dst, 0, size);
    }
}
GLB(glBufferData, void, GLenum target, GLsizeiptr size, const void *data, GLenum usage) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(r132_bytes(size,1,1<<28)); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, data, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 data = (__typeof__(data))r132_s0.host;

    buf_t *b = bound_buf(target);
    if (!b) { gl_error(GL_INVALID_OPERATION); RED1("glBufferData with no buffer bound to %#x", target); return; }   /*r71*/
    if (!buf_usage_valid(usage)) { gl_error(GL_INVALID_ENUM); return; }   /*r71: gemelo Named si validaba*/
    buf_data(b, size, data, usage, __func__);
}
GLB(glNamedBufferData, void, GLuint name, GLsizeiptr size, const void *data, GLenum usage) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(r132_bytes(size,1,1<<28)); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, data, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 data = (__typeof__(data))r132_s0.host;

    buf_t *b = buf_of(name);
    if (!b || !b->created) { gl_error(GL_INVALID_OPERATION); return; }
    if (!buf_usage_valid(usage)) { gl_error(GL_INVALID_ENUM); return; }
    buf_data(b, size, data, usage, __func__);
}
// Immutable storage that stays mapped: the game writes into the MTLBuffer's own memory and fences what the GPU still reads (LÖVE's StreamBufferPersistentMapSync)
static void buf_storage(buf_t *b, GLsizeiptr size, const void *data, GLbitfield flags, const char *fn) {
    if (size <= 0 || (flags & ~0x3c3u) || (flags & 0x80 && !(flags & 0x40))) { gl_error_at(GL_INVALID_VALUE, fn); return; }   /*r71: flags invalidos/coherent sin persistent*/
    if (b->immutable) { gl_error_at(GL_INVALID_OPERATION, fn); return; }
    @autoreleasepool {
        id<MTLBuffer> nb = [g_dev newBufferWithLength:((NSUInteger)size + 15) & ~(NSUInteger)15 options:MTLResourceStorageModeShared];
        if (!nb) { gl_error_at(GL_OUT_OF_MEMORY, fn); return; }
        b->mb = nb;
    }
    b->size = size; b->use = 0; b->write_use = 0; b->mapped = 0; b->map_ptr = NULL;
    b->immutable = 1; b->dynamic_storage = (flags & GL_DYNAMIC_STORAGE_BIT) != 0; b->storage_flags = flags;   /* r70 */
    if (data) memcpy(b->mb.contents, data, size);
}
GLB(glBufferStorage, void, GLenum target, GLsizeiptr size, const void *data, GLbitfield flags) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(r132_bytes(size,1,1<<28)); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, data, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 data = (__typeof__(data))r132_s0.host;

    buf_t *b = bound_buf(target);
    if (!b) { if (buf_tgt_ok(target)) gl_error(GL_INVALID_OPERATION); RED1("glBufferStorage(%#x, %ld) with no buffer bound", target, (long)size); return; }   /*r73*/
    buf_storage(b, size, data, flags, __func__);
}
GLB(glNamedBufferStorage, void, GLuint name, GLsizeiptr size, const void *data, GLbitfield flags) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(r132_bytes(size,1,1<<28)); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, data, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 data = (__typeof__(data))r132_s0.host;

    buf_t *b = buf_of(name);
    if (!b || !b->created) { gl_error(GL_INVALID_OPERATION); return; }
    buf_storage(b, size, data, flags, __func__);
}
static int sync_wait(id<MTLSharedEvent> event, uint64_t serial, uint64_t timeout_ns);
static uint64_t g_map_wait_ns = 10000000000ull;   // 10 s cap on synchronized buffer GPU waits
// Submit the recording command buffer only when it holds b's last use, then wait for that serial before modifying b's shared memory.
static int buf_wait_gpu(buf_t *b, const char *fn, GLenum target, GLintptr off, GLsizeiptr len) {
    uint64_t serial = b->use > b->write_use ? b->use : b->write_use;
    if (serial >= g_serial) {
        dm_gfx_enter();
        if (g_cb) cb_commit();
        dm_gfx_leave();
    }
    if (!sync_wait(g_ev, serial, g_map_wait_ns)) {
        RED1("%s(%#x, %ld, %ld) timed out waiting for GPU serial %llu", fn, target, (long)off, (long)len, (unsigned long long)serial);
        gl_error_at(GL_OUT_OF_MEMORY, fn);
        return 0;
    }
    b->use = 0; b->write_use = 0;
    return 1;
}
// In command order: mutable buffers in flight orphan into a copy; permitted immutable storage keeps its MTLBuffer stable and waits for its last-use serial
static void buf_subdata(buf_t *b, GLintptr off, GLsizeiptr size, const void *data, const char *fn, GLenum tag) {
    if (!b || !b->mb) { RED1("%s(%#x, %ld, %ld) with no buffer storage", fn, tag, (long)off, (long)size); gl_error_at(GL_INVALID_OPERATION, fn); return; }
    if (off < 0 || size < 0 || (size_t)off > b->size || (size_t)size > b->size - (size_t)off) { RED1("%s(%#x, %ld, %ld) outside the buffer", fn, tag, (long)off, (long)size); gl_error_at(GL_INVALID_VALUE, fn); return; }
    if (b->immutable && !b->dynamic_storage) { gl_error_at(GL_INVALID_OPERATION, fn); return; }   // OpenGL 4.6 Core §6.2: forbidden even when size == 0
    if (!size) return;
    if (!data) { gl_error_at(GL_INVALID_VALUE, fn); return; }   /*r71: memcpy desde NULL*/
    uint64_t done = atomic_load(&g_done);
    if (b->write_use > done) {
        if (!buf_wait_gpu(b, fn, tag, off, size)) return;
    } else if (b->use > done) {
        if (b->immutable) {
            if (!buf_wait_gpu(b, fn, tag, off, size)) return;
        } else {
            /* r59: el orphan no comprobaba nil (buf_data/arena sí): con OOM,
             * memcpy a nil.contents=NULL tumbaba el host en vez de GL OOM. */
            @autoreleasepool { id<MTLBuffer> nb = [g_dev newBufferWithLength:b->mb.length options:MTLResourceStorageModeShared];
                if (!nb) { gl_error_at(GL_OUT_OF_MEMORY, fn); return; }
                /* r206 (02-5): se copiaba el buffer entero aunque la
                 * escritura de abajo sobrescribiera todo o casi todo;
                 * solo la cabeza y la cola que sobreviven. */
                if (off > 0) memcpy(nb.contents, b->mb.contents, (size_t)off);
                if (off + size < (GLintptr)b->size)
                    memcpy((uint8_t *)nb.contents + off + size,
                           (const uint8_t *)b->mb.contents + off + size,
                           b->size - (size_t)(off + size));
                b->mb = nb; }
            b->use = 0;
        }
    }
    memcpy((uint8_t *)b->mb.contents + off, data, size);
}
GLB(glBufferSubData, void, GLenum target, GLintptr off, GLsizeiptr size, const void *data) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(r132_bytes(size,1,1<<28)); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, data, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 data = (__typeof__(data))r132_s0.host;

    buf_subdata(bound_buf(target), off, size, data, __func__, target);
}
GLB(glNamedBufferSubData, void, GLuint name, GLintptr off, GLsizeiptr size, const void *data) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(r132_bytes(size,1,1<<28)); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, data, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 data = (__typeof__(data))r132_s0.host;

    buf_t *b = buf_of(name);
    if (!b || !b->created) { gl_error(GL_INVALID_OPERATION); return; }
    buf_subdata(b, off, size, data, __func__, name);
}
// The mapping is the MTLBuffer's own memory: a persistent or unsynchronized mapping is the game's to fence; invalidating a whole mutable buffer in flight orphans it, as glBufferData does;
// an ordinary synchronized write map (or a read map after a GPU write such as a PIXEL_PACK_BUFFER readback) submits the recording command buffer when needed and waits for the buffer's last-use serial.
static void *buf_map(buf_t *b, GLintptr off, GLsizeiptr len, GLbitfield access, const char *fn, GLenum tag) {
    if (!b || !b->mb) { RED1("%s(%#x, %ld, %ld) with no buffer storage", fn, tag, (long)off, (long)len); gl_error_at(GL_INVALID_OPERATION, fn); return NULL; }
    if (off < 0 || len <= 0 || (size_t)off > b->size || (size_t)len > b->size - (size_t)off) { RED1("%s(%#x, %ld, %ld) outside the buffer", fn, tag, (long)off, (long)len); gl_error_at(GL_INVALID_VALUE, fn); return NULL; }
    if (b->mapped) { gl_error_at(GL_INVALID_OPERATION, fn); return NULL; }   /*r70*/
    if (!(access & 3) || (access & 0x10 && !(access & 2)) || (access & ~0xffu)) { gl_error_at(GL_INVALID_VALUE, fn); return NULL; }   /*r71: bits de acceso invalidos*/
    if (access & 0x40 && !(b->storage_flags & 0x40)) { gl_error_at(GL_INVALID_OPERATION, fn); return NULL; }   /*r71: PERSISTENT sin storage persistente*/
    if (access & 0x80 && !(access & 0x40)) { gl_error_at(GL_INVALID_VALUE, fn); return NULL; }   /*r71: COHERENT sin PERSISTENT*/
    uint64_t done = atomic_load(&g_done);
    if ((b->use > done && (access & GL_MAP_WRITE_BIT)) || (b->write_use > done && (access & GL_MAP_READ_BIT))) {
        if (!b->immutable && (access & GL_MAP_INVALIDATE_BUFFER_BIT) && !(access & GL_MAP_READ_BIT)) {
            /* r59: gemelo del orphan de buf_subdata; sin buffer nuevo el
             * map devolvía NULL+off para que el guest escribiera ahí. */
            @autoreleasepool { id<MTLBuffer> nb = [g_dev newBufferWithLength:b->mb.length options:MTLResourceStorageModeShared];
                if (!nb) { gl_error_at(GL_OUT_OF_MEMORY, fn); return NULL; }
                b->mb = nb; }
            b->use = 0; b->write_use = 0;
        } else if (!(access & (GL_MAP_PERSISTENT_BIT | GL_MAP_UNSYNCHRONIZED_BIT))) {
            if (!buf_wait_gpu(b, fn, tag, off, len)) return NULL;
        }
    }
    b->mapped = 1; b->map_off = off; b->map_len = len; b->map_access = access;   /* r70 */
    b->map_ptr = (uint8_t *)b->mb.contents + off;
    return b->map_ptr;
}
static GLbitfield map_access_bits(GLenum access, const char *fn) {
    if (access == GL_READ_ONLY) return GL_MAP_READ_BIT;
    if (access == GL_WRITE_ONLY) return GL_MAP_WRITE_BIT;
    if (access == GL_READ_WRITE) return GL_MAP_READ_BIT | GL_MAP_WRITE_BIT;
    gl_error_at(GL_INVALID_ENUM, fn); return 0;
}
GLB(glMapBuffer, void *, GLenum target, GLenum access) {
    GLbitfield bits = map_access_bits(access, __func__); if (!bits) return NULL;
    buf_t *b = bound_buf(target);
    return buf_map(b, 0, b ? (GLsizeiptr)b->size : 0, bits, __func__, target);
}
GLB(glMapNamedBuffer, void *, GLuint name, GLenum access) {
    GLbitfield bits = map_access_bits(access, __func__); if (!bits) return NULL;
    buf_t *b = buf_of(name);
    if (!b || !b->created) { gl_error(GL_INVALID_OPERATION); return NULL; }
    return buf_map(b, 0, (GLsizeiptr)b->size, bits, __func__, name);
}
GLB(glMapBufferRange, void *, GLenum target, GLintptr off, GLsizeiptr len, GLbitfield access) {
    return buf_map(bound_buf(target), off, len, access, __func__, target);
}
GLB(glMapNamedBufferRange, void *, GLuint name, GLintptr off, GLsizeiptr len, GLbitfield access) {
    buf_t *b = buf_of(name);
    if (!b || !b->created) { gl_error(GL_INVALID_OPERATION); return NULL; }
    return buf_map(b, off, len, access, __func__, name);
}
static uint32_t buf_unmap(buf_t *b) {   /*r70*/
    if (!b || !b->mapped) { gl_error(GL_INVALID_OPERATION); return 0; }
    b->mapped = 0; b->map_ptr = NULL; b->map_off = b->map_len = 0; b->map_access = 0; return 1;
}
GL(glUnmapBuffer, uint32_t, GLenum target) { return buf_unmap(bound_buf(target)); }
GL(glUnmapNamedBuffer, uint32_t, GLuint name) {
    buf_t *b = buf_of(name);
    if (!b || !b->created) { gl_error(GL_INVALID_OPERATION); return 0; }
    return buf_unmap(b);
}
GLB(glGetBufferSubData, void, GLenum target, GLintptr off, GLsizeiptr size, void *data) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(r132_bytes(size,1,1<<28)); if (r132_n0 < 0 || !r132_snap_outz(&r132_s0, data, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 data = (__typeof__(data))r132_s0.host;

    buf_t *b = bound_buf(target);
    if (!b || !b->mb) { gl_error(GL_INVALID_OPERATION); return; }
    if (off < 0 || size < 0 || (size_t)off > b->size || (size_t)size > b->size - (size_t)off) {
        gl_error(GL_INVALID_VALUE); return;
    }
    if (size && b->write_use > atomic_load(&g_done) && !buf_wait_gpu(b, __func__, target, off, size)) return;
    if (size && !data) { gl_error(GL_INVALID_VALUE); return; }   /*r71*/
    if (size) memcpy(data, (const uint8_t *)b->mb.contents + off, size);
}
static void buf_flush_range(buf_t *b, GLintptr off, GLsizeiptr len) {   /*r70*/
    if (!b || !b->mapped) { gl_error(GL_INVALID_OPERATION); return; }
    if (off < 0 || len < 0 || off > b->map_len || len > b->map_len - off) gl_error(GL_INVALID_VALUE);
}
GL(glFlushMappedBufferRange, void, GLenum target, GLintptr off, GLsizeiptr len) { buf_flush_range(bound_buf(target), off, len); }
GL(glFlushMappedNamedBufferRange, void, GLuint name, GLintptr off, GLsizeiptr len) {
    buf_t *b = buf_of(name);
    if (!b || !b->created) { gl_error(GL_INVALID_OPERATION); return; }
    buf_flush_range(b, off, len);
}
/* r65: copia buffer->buffer (core 3.1, DSA 4.5) ausente y ni los
 * targets COPY_READ/WRITE se podían ligar; VK vkCmdCopyBuffer y NVN
 * ya servían. Espera a la GPU como GetBufferSubData y memmove: el
 * solape dentro del mismo buffer es legal en GL. */
static void buf_copy(buf_t *src, buf_t *dst, GLintptr soff, GLintptr doff, GLsizeiptr size, const char *fn) {
    if (!src || !dst || !src->mb || !dst->mb) { gl_error_at(GL_INVALID_OPERATION, fn); return; }
    if (soff < 0 || doff < 0 || size < 0 || (size_t)soff > src->size || (size_t)size > src->size - (size_t)soff ||
        (size_t)doff > dst->size || (size_t)size > dst->size - (size_t)doff) { gl_error_at(GL_INVALID_VALUE, fn); return; }
    if (dst->immutable && !dst->dynamic_storage) { gl_error_at(GL_INVALID_OPERATION, fn); return; }
    if (!size) return;
    uint64_t done = atomic_load(&g_done);
    if ((src->write_use > done || dst->use > done || dst->write_use > done) && !buf_wait_gpu(dst, fn, 0, doff, size)) return;
    if (src != dst && src->write_use > done && !buf_wait_gpu(src, fn, 0, soff, size)) return;
    memmove((uint8_t *)dst->mb.contents + doff, (const uint8_t *)src->mb.contents + soff, (size_t)size);
}
GLB(glCopyBufferSubData, void, GLenum rt, GLenum wt, GLintptr soff, GLintptr doff, GLsizeiptr size) {
    buf_copy(bound_buf(rt), bound_buf(wt), soff, doff, size, __func__);
}
GLB(glNamedCopyBufferSubData, void, GLuint rn, GLuint wn, GLintptr soff, GLintptr doff, GLsizeiptr size) {
    buf_t *src = buf_of(rn), *dst = buf_of(wn);
    if (!src || !src->created || !dst || !dst->created) { gl_error(GL_INVALID_OPERATION); return; }
    buf_copy(src, dst, soff, doff, size, __func__);
}
GL(glGetBufferParameteri64v, void, GLenum target, GLenum p, int64_t *v) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *v); if (r132_n0 < 0 || !r132_snap_outz(&r132_s0, v, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 v = (__typeof__(v))r132_s0.host;

    if (!OUT_OK(v)) return;   /*r73*/
    buf_t *b = bound_buf(target);
    if (!b) { gl_error(GL_INVALID_OPERATION); return; }
    if (!buf_param(b, p, v)) { gl_error(GL_INVALID_ENUM); RED1("glGetBufferParameteri64v(%#x) not implemented", p); }   /* r70 */
}
GL(glGetNamedBufferParameteri64v, void, GLuint name, GLenum p, int64_t *v) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *v); if (r132_n0 < 0 || !r132_snap_outz(&r132_s0, v, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 v = (__typeof__(v))r132_s0.host;

    if (!OUT_OK(v)) return;   /*r73*/
    buf_t *b = buf_of(name);
    if (!b || !b->created) { gl_error(GL_INVALID_OPERATION); return; }
    if (!buf_param(b, p, v)) { gl_error(GL_INVALID_ENUM); RED1("glGetNamedBufferParameteri64v(%#x) not implemented", p); }
}
GL(glGetNamedBufferParameteriv, void, GLuint name, GLenum p, GLint *v) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *v); if (r132_n0 < 0 || !r132_snap_outz(&r132_s0, v, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 v = (__typeof__(v))r132_s0.host;

    if (!OUT_OK(v)) return;   /*r72*/
    int64_t v64 = 0; h_glGetNamedBufferParameteri64v(name, p, &v64); *v = (GLint)v64;
}

// ---------- Sync objects ----------
// A fence is the serial of the command buffer being recorded when it was made, signalled when that command buffer completes (g_ev). LÖVE fences each third of its stream
// buffers at the end of a frame and waits for the fence three frames later, before it writes that third again
// A sync is a name, as in GL: a value this layer handed out and has not deleted, which the set of live syncs answers without reading through the value (glIsSync; DOOM 3 asks before it
// waits on or deletes one). A value that never was a sync, or one deleted already, is GL_INVALID_VALUE and is neither written nor freed (OpenGL 4.6, section 4.1). Read through, a
// GLsync left unwritten by the old NVN export path was freed as if it were a block of ours (GitHub issue #2835).
typedef struct { uint64_t serial; int from_nvn; } sync_t;
static CFMutableSetRef g_syncs;   // the live syncs, by address (no retain callbacks)
/* r232 (02-2): la cuarentena de r221 (02-9) vivia dentro de
 * glDeleteSync, pero context_free liberaba los syncs vivos del
 * share group con free directo: su direccion podia reusarse para
 * un sync nuevo y el handle viejo, ya invalido, volvia a ser
 * «vivo» aliasando el nuevo. Una sola cuarentena para los dos
 * caminos de liberacion. */
static void sync_quarantine(const void *own) {
    static void *quar[8192]; static unsigned quar_next;
    free(quar[quar_next]); quar[quar_next] = (void *)own; quar_next = (quar_next + 1) & 8191;
}
static void sync_free(const void *s, void *ctx) { (void)ctx; sync_quarantine(s); }
static int sync_live(const void *s) { return s && g_syncs && CFSetContainsValue(g_syncs, s); }
static void *sync_new(uint64_t serial, int from_nvn) {
    /* r43: glFenceSync repetido acumulaba syncs sin tope (CFSet + bloque por fence) hasta jetsam */
    if (g_syncs && CFSetGetCount(g_syncs) >= 65536) { RED1("65536 live GL syncs: no more fences"); return NULL; }
    sync_t *s = zalloc(sizeof *s);
    s->serial = serial; s->from_nvn = from_nvn;
    if (!g_syncs) g_syncs = CFSetCreateMutable(NULL, 0, NULL);
    CFSetAddValue(g_syncs, s);
    return s;
}
void *dm_gl_event(void) { return (__bridge void *)g_ev; }
void *dm_gl_sync_publish(uint64_t serial, int from_nvn) {
    gl_enter();
    /* r244 (02-4): un sync que viene de NVN espera sobre el
     * evento NVN (mtl_nvn_event), no sobre g_ev; exigir g_ev
     * devolvia NULL si GL aun no habia creado su evento y el
     * guest esperaba sobre un GLsync nulo sin orden ninguno.
     * El objeto es solo el serial: sin evento, las esperas GL
     * dan timeout/no senalado, nunca exito falso. */
    void *s = sync_new(serial, from_nvn);
    gl_leave();
    return s;
}
int dm_gl_sync_serial(const void *sync, uint64_t *serial, int *from_nvn) {
    gl_enter();
    int valid = sync_live(sync);
    if (valid) {
        const sync_t *s = sync;
        *serial = s->serial; *from_nvn = s->from_nvn;
        if (!*from_nvn && *serial == g_serial) {
            dm_gfx_enter(); cb_commit(); dm_gfx_leave();
        }
    }
    gl_leave();
    return valid;
}
static int sync_wait(id<MTLSharedEvent> event, uint64_t serial, uint64_t timeout_ns) {
    if (event.signaledValue >= serial) return 1;
    if (!timeout_ns || !event) return 0;
    /* r206 (02-1): el timeout en ns se truncaba a ms (1,9 ms esperaba
     * 1 ms y devolvia TIMEOUT antes de tiempo: el guest reintentaba
     * en bucle) y un timeout sub-ms esperaba 1 ms entero. Deadline
     * monotonico y espera en ms redondeada hacia arriba, re-juzgada
     * al despertar: ni antes ni (salvo el ultimo ms) despues. */
    uint64_t start = now_ns();
    uint64_t dl = timeout_ns > UINT64_MAX - start ? UINT64_MAX : start + timeout_ns;
    for (;;) {
        uint64_t now = now_ns();
        if (now >= dl) return event.signaledValue >= serial;
        uint64_t left_ms = (dl - now + 999999ull) / 1000000ull;
        if (left_ms > 10000) left_ms = 10000;   /* tramos: un timeout enorme (GL_TIMEOUT_IGNORED) no depende de que Metal acepte ms astronomicos */
        if ([event waitUntilSignaledValue:serial timeoutMS:left_ms]) return 1;
        if (event.signaledValue >= serial) return 1;
    }
}
int dm_gl_wait_serial(uint64_t serial, uint64_t timeout_ns) { return sync_wait(g_ev, serial, timeout_ns); }
GLB(glFenceSync, void *, GLenum cond, GLbitfield flags) {
    if (cond != 0x9117) { gl_error(GL_INVALID_ENUM); return NULL; }   /*r71: SYNC_GPU_COMMANDS_COMPLETE*/
    if (flags) { gl_error(GL_INVALID_VALUE); return NULL; }   /*r71*/
    if (g_pend_clear.bits) clears_flush();
    if (g_q) cb_get();
    void *s = sync_new(g_serial, 0);
    if (!s) gl_error(GL_OUT_OF_MEMORY);
    return s;
}
GL(glDeleteSync, void, void *s) {   // frees the set's own entry, a block glFenceSync made, never what the caller passed
    const void *own = NULL; if (!s) return;
    if (!g_syncs || !CFSetGetValueIfPresent(g_syncs, s, &own)) { gl_error(GL_INVALID_VALUE); return; }
    CFSetRemoveValue(g_syncs, own);
    /* r221 (02-9): liberar el bloque dejaba que el siguiente
     * sync_new reusara su direccion: el handle viejo, ya borrado,
     * volvia a ser «vivo» y aliasaba el sync nuevo (ABA; el
     * handle es el puntero, no hay generacion que codificar sin
     * cambiar la representacion). Cuarentena acotada de proceso:
     * la direccion no se reusa hasta 8192 borrados despues. */
    sync_quarantine(own);   /* r232 (02-2): cuarentena compartida con context_free */
}
GL(glIsSync, uint32_t, void *s) { return sync_live(s); }
GL(glGetSynciv, void, void *sy, GLenum pname, GLsizei count, GLsizei *length, GLint *values) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_snap_t r132_s1 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *length); if (r132_n0 < 0 || !r132_snap_outz(&r132_s0, length, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 { int64_t r132_n1 = (int64_t)(r132_bytes(count,sizeof *values,1<<20)); if (r132_n1 < 0 || !r132_snap_outz(&r132_s1, values, (size_t)r132_n1)) { gl_error(GL_INVALID_VALUE); return; } }
 length = (__typeof__(length))r132_s0.host;
 values = (__typeof__(values))r132_s1.host;

    if (!sync_live(sy) || count < 0) { gl_error(GL_INVALID_VALUE); return; }
    const sync_t *s = sy;
    GLint value;
    switch (pname) {
        case GL_OBJECT_TYPE: value = GL_SYNC_FENCE; break;
        case GL_SYNC_CONDITION: value = GL_SYNC_GPU_COMMANDS_COMPLETE; break;
        case GL_SYNC_FLAGS: value = 0; break;
        case GL_SYNC_STATUS: {
            id<MTLSharedEvent> event = s->from_nvn ? (__bridge id<MTLSharedEvent>)mtl_nvn_event() : g_ev;
            value = event.signaledValue >= s->serial ? GL_SIGNALED : GL_UNSIGNALED;
            break;
        }
        default: gl_error(GL_INVALID_ENUM); return;
    }
    if (count && !values) { gl_error(GL_INVALID_VALUE); return; }   /*r71*/
    if (count) *values = value;
    if (length) *length = count ? 1 : 0;
}
GLB(glWaitSync, void, void *sy, GLbitfield flags, uint64_t timeout) {
    if (!sync_live(sy) || flags || timeout != UINT64_MAX) { gl_error(GL_INVALID_VALUE); return; }
    const sync_t *s = sy;
    // Native GL fences already order work on this queue. Imported NVN fences
    // use the NVN queue's timeline and must precede the next GL encoder.
    if (!s->from_nvn) return;
    id<MTLSharedEvent> event = (__bridge id<MTLSharedEvent>)mtl_nvn_event();
    if (event.signaledValue >= s->serial) return;
    /* r261 (03-4): sin evento NVN o sin command buffer, el
     * encodeWait sobre nil no ordenaba nada y la llamada salia
     * como si el trabajo siguiente esperara a la fence. Sin
     * evento no hay espera posible (error); sin cb, la espera
     * en CPU ordena igual o mas (timeout es UINT64_MAX aqui). */
    if (!event) { RED1("glWaitSync on an NVN fence with no NVN event: nothing ordered"); gl_error(GL_OUT_OF_MEMORY); return; }
    if (g_pend_clear.bits) clears_flush();
    pass_end();
    id<MTLCommandBuffer> cb = cb_get();
    if (cb) [cb encodeWaitForEvent:event value:s->serial];
    else sync_wait(event, s->serial, UINT64_MAX);
}
// glMemoryBarrier orders shader writes (images, storage buffers, transform feedback) and the GPU's writes to persistently mapped buffers against what reads
// them next. Nothing here writes from a shader, the buffers are shared memory, and the command buffers run in order: there is nothing to wait for
GL(glMemoryBarrier, void, GLbitfield barriers) { if (barriers & ~0xffefu && barriers != 0xffffffffu) gl_error(GL_INVALID_VALUE); }   /*r72: bits invalidos en silencio*/
GLB(glClientWaitSync, GLenum, void *sy, GLbitfield flags, uint64_t timeout_ns) {
    if (flags & ~1u) { gl_error(GL_INVALID_VALUE); return 0x911d; }   /*r71: solo SYNC_FLUSH_COMMANDS_BIT*/
    sync_t *s = sy;
    if (!sync_live(s)) { gl_error(GL_INVALID_VALUE); return 0x911d; }   // WAIT_FAILED: no sync object
    id<MTLSharedEvent> event = s->from_nvn ? (__bridge id<MTLSharedEvent>)mtl_nvn_event() : g_ev;
    uint64_t serial = s->serial;
    if (event.signaledValue >= serial) return GL_ALREADY_SIGNALED;
    /* r264 (03-1): sin evento, la espera devolvia TIMEOUT al
     * instante incluso con timeout infinito y el guest seguia
     * como si el plazo hubiera vencido. Sin espera posible:
     * WAIT_FAILED, como la via de ordenacion de r261. */
    if (!event) { RED1("glClientWaitSync with no event to wait on"); gl_error(GL_OUT_OF_MEMORY); return 0x911d; }
    if (!s->from_nvn && serial >= g_serial) {   // its command buffer is still being recorded: commit it now (as GL_SYNC_FLUSH_COMMANDS_BIT asks; without it the wait could never end)
        if (!timeout_ns && !(flags & GL_SYNC_FLUSH_COMMANDS_BIT)) return GL_TIMEOUT_EXPIRED;
        dm_gfx_enter(); cb_commit(); dm_gfx_leave();
    }
    if (!timeout_ns) return GL_TIMEOUT_EXPIRED;
    gl_wait_begin();
    int ready = sync_wait(event, serial, timeout_ns);
    gl_wait_end();
    return ready ? GL_CONDITION_SATISFIED : GL_TIMEOUT_EXPIRED;
}
GL(glGenVertexArrays, void, GLsizei n, GLuint *out) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(r132_bytes(n,sizeof *out,1<<20)); if (r132_n0 < 0 || !r132_snap_outz(&r132_s0, out, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 out = (__typeof__(out))r132_s0.host;
 if (!GEN_OK(n,out)) return; for (GLsizei i = 0; i < n; i++) out[i] = name_new(NAME_TAB(g_vaos, g_nvaos, g_capvaos), sizeof(vao_t)); }
GL(glCreateVertexArrays, void, GLsizei n, GLuint *out) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(r132_bytes(n,sizeof *out,1<<20)); if (r132_n0 < 0 || !r132_snap_outz(&r132_s0, out, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 out = (__typeof__(out))r132_s0.host;
   /* r64: DSA core 4.5 ausente con CreateTextures/Framebuffers servidos */
    if (!GEN_OK(n,out)) return;
    for (GLsizei i = 0; i < n; i++) { out[i] = name_new(NAME_TAB(g_vaos, g_nvaos, g_capvaos), sizeof(vao_t)); if (out[i]) g_vaos[out[i]]->bound = 1; }
}
GL(glDeleteVertexArrays, void, GLsizei n, const GLuint *v) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(r132_bytes(n,sizeof *v,1<<20)); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, v, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 v = (__typeof__(v))r132_s0.host;

    if (!DEL_OK(n,v)) return;
    for (GLsizei i = 0; i < n; i++) if (v[i] && v[i] < g_nvaos && g_vaos[v[i]]) {
        vao_release_buffers(g_vaos[v[i]]);
        free(g_vaos[v[i]]); g_vaos[v[i]] = NULL; name_release(NAME_TAB(g_vaos, g_nvaos, g_capvaos), v[i]);
        if (S.vao == v[i]) S.vao = 0;
    }
}
GL(glBindVertexArray, void, GLuint v) {   /*r70*/
    if (v && (v >= g_nvaos || !g_vaos[v])) { gl_error(GL_INVALID_OPERATION); return; }
    S.vao = v;
    if (v) g_vaos[v]->bound = 1;
}
GL(glIsVertexArray, uint32_t, GLuint v) { return v && v < g_nvaos && g_vaos[v] && g_vaos[v]->bound; }
GL(glEnableVertexAttribArray, void, GLuint i) { if (i < 16) cur_vao()->a[i].on = 1; else gl_error(GL_INVALID_VALUE); }   /* r70 */
GL(glDisableVertexAttribArray, void, GLuint i) { if (i < 16) cur_vao()->a[i].on = 0; else gl_error(GL_INVALID_VALUE); }
GL(glEnableVertexArrayAttrib, void, GLuint vao, GLuint i) { vao_t *v = vao && vao < g_nvaos && g_vaos[vao] && g_vaos[vao]->bound ? g_vaos[vao] : NULL; if (!v) { gl_error(GL_INVALID_OPERATION); return; } if (i >= 16) { gl_error(GL_INVALID_VALUE); return; } v->a[i].on = 1;   /*r73*/ }   /* r66: antes un nombre inválido mutaba el VAO por defecto */
static void va_format(vattr_t *a, GLint size, GLenum type, uint32_t norm, GLuint rel) { a->size = size == 0x80e1 ? 4 : (uint8_t)size; a->type = type; a->norm = (norm & 0xff) != 0; a->rel = rel; a->integer = 0; }
static int va_fmt_ok(GLint size, GLenum type) { return (size >= 1 && size <= 4 && ((type >= GL_BYTE && type <= GL_FLOAT) || type == GL_HALF_FLOAT || type == 0x140c || type == 0x8d9f || type == 0x8368 || type == 0x8c3b)) || (size == 0x80e1 && type == GL_UNSIGNED_BYTE); }   /*r71*/
static int va_pointer(GLuint i, GLint size, GLenum type, uint32_t norm, GLsizei stride, const void *ptr) {
    if (i >= 16 || stride < 0) { gl_error(GL_INVALID_VALUE); return 0; }   // GL_MAX_VERTEX_ATTRIBS
    if (!va_fmt_ok(size, type)) { gl_error(GL_INVALID_VALUE); return 0; }   /*r71: size/tipo invalidos corrompian el VAO*/
    vao_t *v = cur_vao(); vattr_t *a = &v->a[i]; vbind_t *b = &v->b[i];
    va_format(a, size, type, norm, 0); a->bind = 0;
    // Stride 0 is tightly packed: GL makes it the format's size here, on the binding (its effective stride), so another attribute on it keeps it
    buf_bind_set(&b->buf, S.array_buf.name, S.array_buf.obj); b->client = !S.array_buf.name; b->off = (uintptr_t)ptr; b->stride = stride ? stride : a->size * vtype_bytes(type);
    return 1;
}
GL(glVertexAttribPointer, void, GLuint i, GLint size, GLenum type, uint32_t norm, GLsizei stride, const void *ptr) {
    va_pointer(i, size, type, norm, stride, ptr);
}
GL(glVertexAttribIPointer, void, GLuint i, GLint size, GLenum type, GLsizei stride, const void *ptr) {
    if (size < 1 || size > 4) { gl_error(GL_INVALID_VALUE); return; }
    if (type < GL_BYTE || type > GL_UNSIGNED_INT) { gl_error(GL_INVALID_ENUM); return; }
    // An integer shader input uses the existing unnormalized Metal integer formats.
    if (va_pointer(i, size, type, 0, stride, ptr)) cur_vao()->a[i].integer = 1;   /*r71: i>=16 escribia fuera del VAO*/
}
GL(glVertexAttribDivisor, void, GLuint i, GLuint d) {
    if (i >= 16) { gl_error(GL_INVALID_VALUE); return; }
    vao_t *v = cur_vao(); v->a[i].bind = 0; v->b[i].div = d;
}
GL(glVertexAttribFormat, void, GLuint i, GLint size, GLenum type, uint32_t norm, GLuint rel) {
    if (i >= 16 || rel > 2047 || !va_fmt_ok(size, type)) { gl_error(GL_INVALID_VALUE); return; }   /*r71*/
    va_format(&cur_vao()->a[i], size, type, norm, rel);
}
GL(glVertexAttribBinding, void, GLuint i, GLuint bi) {
    if (i >= 16 || bi >= 16) { gl_error(GL_INVALID_VALUE); return; }   // MAX_VERTEX_ATTRIB_BINDINGS
    cur_vao()->a[i].bind = (uint8_t)(bi + 1);
}
GL(glBindVertexBuffer, void, GLuint bi, GLuint buf, GLintptr off, GLsizei stride) {
    if (bi >= 16 || off < 0 || stride < 0 || stride > 2048) { gl_error(GL_INVALID_VALUE); return; }   /*r73*/
    buf_t *obj = buf_of(buf);
    /* r255 (03-5): gemelo de r254 03-2/03-3: un nombre que
     * glGenBuffers no dio se ligaba sin objeto y sin error (el
     * binding quedaba con nombre y obj NULL). A diferencia de
     * glBindBuffer, aqui GL exige un buffer existente:
     * INVALID_OPERATION y el binding anterior se queda, como ya
     * hacian glBindVertexArray/glBindSampler. Cubre tambien
     * glBindVertexBuffers y glVertexArrayVertexBuffer(s). */
    if (buf && !obj) { gl_error(GL_INVALID_OPERATION); return; }
    if (obj) obj->created = 1;
    vbind_t *b = &cur_vao()->b[bi]; buf_bind_set(&b->buf, buf, obj); b->client = 0; b->off = (uint64_t)off; b->stride = stride;   // stride 0 is literal (vbind_t)
}
GL(glVertexBindingDivisor, void, GLuint bi, GLuint d) {
    if (bi >= 16) { gl_error(GL_INVALID_VALUE); return; }
    cur_vao()->b[bi].div = d;
}
/* r64: glVertexAttribIFormat (core 4.3) y glBindVertexBuffers (core 4.4) no existían, con glVertexAttribFormat/Binding y
 * glBindVertexBuffer servidos: el guest 4.3 que los usa recibía nulo. IFormat es el gemelo entero de Format (norm=0, como
 * glVertexAttribIPointer); LFormat (double, core 4.1) se dice en RED como el resto de atributos double, pero existe. */
GL(glVertexAttribIFormat, void, GLuint i, GLint size, GLenum type, GLuint rel) {
    if (i >= 16 || size < 1 || size > 4 || rel > 2047) { gl_error(GL_INVALID_VALUE); return; }
    if (type < GL_BYTE || type > GL_UNSIGNED_INT) { gl_error(GL_INVALID_ENUM); return; }
    va_format(&cur_vao()->a[i], size, type, 0, rel); cur_vao()->a[i].integer = 1;   /* r66 */
}
GL(glVertexAttribLFormat, void, GLuint i, GLint size, GLenum type, GLuint rel) {
    if (i >= 16 || size < 1 || size > 4 || rel > 2047) { gl_error(GL_INVALID_VALUE); return; }   /*r73*/
    if (type != GL_DOUBLE) { gl_error(GL_INVALID_ENUM); return; }   /*r73*/
    RED1("glVertexAttribLFormat: Metal reads no double vertex attribute");
}
GL(glBindVertexBuffers, void, GLuint first, GLsizei n, const GLuint *bufs, const GLintptr *offs, const GLsizei *strides) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_snap_t r132_s1 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_snap_t r132_s2 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(r132_bytes(n,sizeof *bufs,1<<20)); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, bufs, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 { int64_t r132_n1 = (int64_t)(r132_bytes(n,sizeof *offs,1<<20)); if (r132_n1 < 0 || !r132_snap_in(&r132_s1, offs, (size_t)r132_n1)) { gl_error(GL_INVALID_VALUE); return; } }
 { int64_t r132_n2 = (int64_t)(r132_bytes(n,sizeof *strides,1<<20)); if (r132_n2 < 0 || !r132_snap_in(&r132_s2, strides, (size_t)r132_n2)) { gl_error(GL_INVALID_VALUE); return; } }
 bufs = (__typeof__(bufs))r132_s0.host;
 offs = (__typeof__(offs))r132_s1.host;
 strides = (__typeof__(strides))r132_s2.host;

    if (n < 0 || (bufs && n && (!offs || !strides))) { gl_error(GL_INVALID_VALUE); return; }   /*r73*/
    if (!RANGE_OK(first, n, 16, GL_INVALID_OPERATION)) return;   /*r72: bufs NULL desliga, offs/strides se ignoran*/
    for (GLsizei i = 0; i < n; i++) h_glBindVertexBuffer(first + (GLuint)i, bufs ? bufs[i] : 0, bufs && offs ? offs[i] : 0, bufs && strides ? strides[i] : 0);
}
GL(glDisableVertexArrayAttrib, void, GLuint vao, GLuint i) { vao_t *v = vao && vao < g_nvaos && g_vaos[vao] && g_vaos[vao]->bound ? g_vaos[vao] : NULL; if (!v) { gl_error(GL_INVALID_OPERATION); return; } if (i >= 16) { gl_error(GL_INVALID_VALUE); return; } v->a[i].on = 0;   /*r73*/ }   /* r66 */
GL(glVertexAttrib4f, void, GLuint i, GLfloat x, GLfloat y, GLfloat z, GLfloat w) { if (i >= 16) { gl_error(GL_INVALID_VALUE); return; } S.va[i][0] = x; S.va[i][1] = y; S.va[i][2] = z; S.va[i][3] = w; }   /*r71*/
GL(glVertexAttrib4fv, void, GLuint i, const GLfloat *v) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(4*sizeof *v); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, v, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 v = (__typeof__(v))r132_s0.host;
 if (i >= 16 || !v) { gl_error(GL_INVALID_VALUE); return; } memcpy(S.va[i], v, sizeof S.va[i]); }   /*r71*/

// ---------- Fixed function: arrays, the current colour, matrices, the texture environment ----------
// An array of the fixed pipeline: the vertex array's attribute at its aliased number (Fixed function), set as glVertexAttribPointer sets one; norm: integer colours and normals
// are normalized, vertices and texture coordinates are not
static void ff_pointer(int i, GLint size, GLenum type, GLsizei stride, const void *ptr, int norm, const char *fn) {
    if (stride < 0 || size < 1 || (size > 4 && size != 0x80e1)) { gl_error_at(GL_INVALID_VALUE, fn); return; }
    if (size == 0x80e1) RED1("%s with GL_BGRA components: read as RGBA", fn);
    if (type == GL_DOUBLE) RED1("%s of doubles: Metal reads no double vertex attribute", fn);
    vao_t *v = cur_vao(); vattr_t *a = &v->a[i]; vbind_t *b = &v->b[i];
    va_format(a, size, type, (uint32_t)norm, 0); a->bind = 0;
    buf_bind_set(&b->buf, S.array_buf.name, S.array_buf.obj); b->client = !S.array_buf.name; b->off = (uintptr_t)ptr; b->stride = stride ? stride : a->size * vtype_bytes(type);
}
GL(glVertexPointer, void, GLint size, GLenum type, GLsizei stride, const void *ptr) { ff_pointer(0, size, type, stride, ptr, 0, __func__); }
GL(glColorPointer, void, GLint size, GLenum type, GLsizei stride, const void *ptr) { ff_pointer(3, size, type, stride, ptr, type != GL_FLOAT && type != GL_HALF_FLOAT && type != GL_DOUBLE, __func__); }
GL(glNormalPointer, void, GLenum type, GLsizei stride, const void *ptr) { ff_pointer(2, 3, type, stride, ptr, type != GL_FLOAT && type != GL_HALF_FLOAT && type != GL_DOUBLE, __func__); }
GL(glTexCoordPointer, void, GLint size, GLenum type, GLsizei stride, const void *ptr) {
    if (F.client_unit >= FF_UNITS) { RED1("glTexCoordPointer for texture unit %d", F.client_unit); return; }
    ff_pointer(8 + F.client_unit, size, type, stride, ptr, 0, __func__);
}
GL(glClientActiveTexture, void, GLenum u) { if (u >= GL_TEXTURE0 && u < GL_TEXTURE0 + FF_UNITS) F.client_unit = (int)(u - GL_TEXTURE0); else gl_error(GL_INVALID_ENUM); }
static void client_state(GLenum a, int on_) {
    if (a == GL_INDEX_ARRAY || a == 0x8079 || a == 0x8457 || a == 0x845e) {   /* r68 */
        uint8_t *on = a == GL_INDEX_ARRAY ? &F.idx_on : a == 0x8079 ? &F.edge_on : a == 0x8457 ? &F.fog_on : &F.sec_on; *on = (uint8_t)on_; return; }
    int i = a == GL_VERTEX_ARRAY ? 0 : a == GL_NORMAL_ARRAY ? 2 : a == GL_COLOR_ARRAY ? 3 : a == GL_TEXTURE_COORD_ARRAY ? 8 + F.client_unit : -1;
    if (i < 0 || i >= 16) { RED1("gl%sClientState(%#x) not implemented", on_ ? "Enable" : "Disable", a); return; }
    cur_vao()->a[i].on = (uint8_t)on_;
}
GL(glEnableClientState, void, GLenum a) { client_state(a, 1); }
GL(glDisableClientState, void, GLenum a) { client_state(a, 0); }
GL(glColor4f, void, GLfloat r, GLfloat g, GLfloat b, GLfloat a) { F.color[0] = r; F.color[1] = g; F.color[2] = b; F.color[3] = a; }
GL(glColor3f, void, GLfloat r, GLfloat g, GLfloat b) { F.color[0] = r; F.color[1] = g; F.color[2] = b; F.color[3] = 1; }
GL(glColor4fv, void, const GLfloat *v) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(4*sizeof *v); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, v, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 v = (__typeof__(v))r132_s0.host;
 memcpy(F.color, v, sizeof F.color); }
GL(glColor4ub, void, uint32_t r, uint32_t g, uint32_t b, uint32_t a) { F.color[0] = (r & 0xff) / 255.f; F.color[1] = (g & 0xff) / 255.f; F.color[2] = (b & 0xff) / 255.f; F.color[3] = (a & 0xff) / 255.f; }
GL(glMatrixMode, void, GLenum m) { if ((m >= GL_MODELVIEW && m <= GL_TEXTURE) || m == 0x1800) F.mode = m; else gl_error(GL_INVALID_ENUM); }   /*r70*/
GL(glLoadIdentity, void, void) { ff_stack *s = ff_matrix(); if (s) m_ident(s->m[s->top]); }
GL(glLoadMatrixf, void, const GLfloat *m) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(16*sizeof *m); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, m, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 m = (__typeof__(m))r132_s0.host;
 ff_stack *s = ff_matrix(); if (s) memcpy(s->m[s->top], m, sizeof s->m[0]); }
GL(glMultMatrixf, void, const GLfloat *m) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(16*sizeof *m); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, m, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 m = (__typeof__(m))r132_s0.host;
 m_apply(m); }
GL(glPushMatrix, void, void) {
    ff_stack *s = ff_matrix();
    if (!s) return;
    if (s->top + 1 >= FF_DEPTH) { gl_error(0x503); return; }   // STACK_OVERFLOW
    memcpy(s->m[s->top + 1], s->m[s->top], sizeof s->m[0]); s->top++;
}
GL(glPopMatrix, void, void) { ff_stack *s = ff_matrix(); if (s) { if (s->top) s->top--; else gl_error(0x504); } }   // STACK_UNDERFLOW
static void m_rotate(float deg, float x, float y, float z) {   // glRotate: deg degrees about (x, y, z), counter-clockwise looking down the axis
    /* r191 (02-2): un eje enorme (1e30) desbordaba los
     * cuadrados a inf y el eje normalizado salia (0,0,0); uno
     * diminuto (1e-30) underflow a l=0 y no rotaba. Escalar
     * por el mayor componente antes de normalizar; eje cero o
     * no finito y angulo no finito no rotan, como l==0 antes. */
    if (!fin_fl(deg) || !fin_fl(x) || !fin_fl(y) || !fin_fl(z)) return;   /* r198 (02-4) */
    float m = fmaxf(fabsf(x), fmaxf(fabsf(y), fabsf(z))); if (m == 0) return;
    x /= m; y /= m; z /= m;
    float l = sqrtf(x * x + y * y + z * z); if (l == 0) return;
    x /= l; y /= l; z /= l;
    float c = cosf(deg * (float)M_PI / 180), s = sinf(deg * (float)M_PI / 180), k = 1 - c;
    float r[16] = {x * x * k + c, y * x * k + z * s, x * z * k - y * s, 0,   x * y * k - z * s, y * y * k + c, y * z * k + x * s, 0,
                   x * z * k + y * s, y * z * k - x * s, z * z * k + c, 0,   0, 0, 0, 1};
    m_apply(r);
}
GL(glRotatef, void, GLfloat a, GLfloat x, GLfloat y, GLfloat z) { m_rotate(a, x, y, z); }
GL(glTranslatef, void, GLfloat x, GLfloat y, GLfloat z) { float t[16]; m_ident(t); t[12] = x; t[13] = y; t[14] = z; m_apply(t); }
GL(glScalef, void, GLfloat x, GLfloat y, GLfloat z) { float t[16]; m_ident(t); t[0] = x; t[5] = y; t[10] = z; m_apply(t); }
/* r251 (03-1): con extremos finitos enormes los intermedios
 * double desbordaban aunque el termino float cupiera:
 * l=1e308, r=1.5e308 daba o[12]=-inf en vez de -5, y en
 * frustum 2*n o 2*f*n desbordaban igual. Escalar cada par
 * por una potencia de dos (exacto: la resta escalada es la
 * resta, sin el redondeo de dividir por el maximo) y
 * deshacer la escala solo donde el termino la lleva. */
static int pair_scaled(double a, double b, double *as, double *bs) {
    int e; double m = fabs(a) > fabs(b) ? fabs(a) : fabs(b);
    frexp(m, &e); *as = ldexp(a, -e); *bs = ldexp(b, -e); return e;
}
static void m_ortho(double l, double r, double b, double t, double n, double f) {
    /* r191 (02-3): NaN pasaba las igualdades y la matriz
     * quedaba NaN; infinito daba terminos NaN (inf/inf). */
    if (!fin_d(l) || !fin_d(r) || !fin_d(b) || !fin_d(t) || !fin_d(n) || !fin_d(f) ||
        l == r || b == t || n == f) { gl_error(GL_INVALID_VALUE); return; }   /* r198 (02-4) */
    float o[16]; m_ident(o); double as, bs; int e;
    e = pair_scaled(l, r, &as, &bs); o[0] = (float)ldexp(2 / (bs - as), -e); o[12] = (float)(-(bs + as) / (bs - as));   /* r251 (03-1) */
    e = pair_scaled(b, t, &as, &bs); o[5] = (float)ldexp(2 / (bs - as), -e); o[13] = (float)(-(bs + as) / (bs - as));
    e = pair_scaled(n, f, &as, &bs); o[10] = (float)ldexp(-2 / (bs - as), -e); o[14] = (float)(-(bs + as) / (bs - as));
    m_apply(o);
}
GL(glOrtho, void, GLdouble l, GLdouble r, GLdouble b, GLdouble t, GLdouble n, GLdouble f) { m_ortho(l, r, b, t, n, f); }
GL(glOrthof, void, GLfloat l, GLfloat r, GLfloat b, GLfloat t, GLfloat n, GLfloat f) { m_ortho(l, r, b, t, n, f); }
GL(glFrustum, void, GLdouble l, GLdouble r, GLdouble b, GLdouble t, GLdouble n, GLdouble f) {
    if (!fin_d(l) || !fin_d(r) || !fin_d(b) || !fin_d(t) || !fin_d(n) || !fin_d(f) ||
        n <= 0 || f <= 0 || l == r || b == t || n == f) { gl_error(GL_INVALID_VALUE); return; }   /* r191 (02-3): gemelo de m_ortho; r198 (02-4) */
    float o[16]; memset(o, 0, sizeof o); double as, bs; int e;   /* r251 (03-1): pares escalados como m_ortho; o[14] = -2n * f/(f-n) sin formar f*n */
    e = pair_scaled(l, r, &as, &bs); o[0] = (float)(2 * ldexp(n, -e) / (bs - as)); o[8] = (float)((bs + as) / (bs - as));
    e = pair_scaled(b, t, &as, &bs); o[5] = (float)(2 * ldexp(n, -e) / (bs - as)); o[9] = (float)((bs + as) / (bs - as));
    e = pair_scaled(n, f, &as, &bs); o[10] = (float)(-(bs + as) / (bs - as)); o[11] = -1; o[14] = (float)(-2 * n * (bs / (bs - as)));
    m_apply(o);
}
// glTexEnv: the active texture unit's GL_TEXTURE_ENV_MODE and GL_TEXTURE_ENV_COLOR (GL_COMBINE and point sprites are not implemented)
static int envx_off(GLenum p) {   /* r69: GL_COMBINE params */
    if (p == 0x8571) return 0; if (p == 0x8572) return 1;
    if (p >= 0x8580 && p <= 0x8582) return 2 + (int)(p - 0x8580);
    if (p >= 0x8588 && p <= 0x858a) return 5 + (int)(p - 0x8588);
    if (p >= 0x8590 && p <= 0x8592) return 8 + (int)(p - 0x8590);
    if (p >= 0x8598 && p <= 0x859a) return 11 + (int)(p - 0x8598);
    if (p == 0x8573) return 14; if (p == 0x8574) return 15; return -1;
}
static void envx_set(GLenum p, double v) {
    int o = envx_off(p); if (o < 0) return;
    int ok = o < 2 ? (v == GL_REPLACE || v == GL_MODULATE || v == GL_ADD || v == 0x8574 || v == 0x8575 || v == 0x84e7 || v == 0x86ae || v == 0x86af)
        : o < 8 ? (v == GL_TEXTURE || v == 0x8576 || v == 0x8577 || v == 0x8578)
        : o < 14 ? (v >= GL_SRC_COLOR && v <= GL_ONE_MINUS_SRC_ALPHA) : v > 0;
    if (!ok) { gl_error(o < 14 ? GL_INVALID_ENUM : GL_INVALID_VALUE); return; }
    /* r190 (02-3): la escala RGB/ALPHA infinita o enorme
     * pasaba v > 0 y (int)(v * 1024) desbordaba (UB). Saturar
     * al mayor valor que el int guardado admite. */
    F.envx[S.unit][o] = o < 14 ? (int)v : v >= INT_MAX / 1024 ? INT_MAX : (int)(v * 1024); RED1("GL_COMBINE texture environment stored, not applied");
}
static int tex_env_params(GLenum target, GLenum pname, int vector) {
    if (target != GL_TEXTURE_ENV || (pname != GL_TEXTURE_ENV_MODE && envx_off(pname) < 0 && (!vector || pname != GL_TEXTURE_ENV_COLOR))) {
        gl_error(GL_INVALID_ENUM); return 0;
    }
    if (S.unit >= FF_UNITS) { RED1("glTexEnv on texture unit %d", S.unit); return 0; }
    return 1;
}
static void tex_env_mode(double mode) {
    if (mode == 0x8570) { F.env[S.unit] = 0x8570; RED1("GL_COMBINE is stored, not applied"); return; }   /* r69 */
    if (mode != GL_MODULATE && mode != GL_REPLACE && mode != GL_DECAL && mode != GL_BLEND && mode != GL_ADD) { gl_error(GL_INVALID_ENUM); return; }
    F.env[S.unit] = (GLenum)mode;
}
GL(glTexEnvf, void, GLenum t, GLenum p, GLfloat v) { if (tex_env_params(t, p, 0)) { if (envx_off(p) >= 0) envx_set(p, v); else tex_env_mode(v); } }
GL(glTexEnvi, void, GLenum t, GLenum p, GLint v) { if (tex_env_params(t, p, 0)) { if (envx_off(p) >= 0) envx_set(p, v); else tex_env_mode(v); } }
GL(glTexEnvfv, void, GLenum t, GLenum p, const GLfloat *v) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)((p==GL_TEXTURE_ENV_COLOR?4:1)*sizeof *v); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, v, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 v = (__typeof__(v))r132_s0.host;

    if (!tex_env_params(t, p, 1)) return;
    if (p == GL_TEXTURE_ENV_MODE) tex_env_mode(v[0]);
    else if (envx_off(p) >= 0) envx_set(p, v[0]);
    else for (int k = 0; k < 4; k++) F.envc[S.unit][k] = fminf(1, fmaxf(0, v[k]));
}
GL(glTexEnviv, void, GLenum t, GLenum p, const GLint *v) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)((p==GL_TEXTURE_ENV_COLOR?4:1)*sizeof *v); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, v, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 v = (__typeof__(v))r132_s0.host;

    if (!tex_env_params(t, p, 1)) return;
    if (p == GL_TEXTURE_ENV_MODE) tex_env_mode(v[0]);
    else if (envx_off(p) >= 0) envx_set(p, v[0]);
    else for (int k = 0; k < 4; k++) F.envc[S.unit][k] = (float)fmax(0, (2.0 * v[k] + 1) / UINT32_MAX);
}
GL(glAlphaFunc, void, GLenum f, GLfloat ref) { if (f >= GL_NEVER && f <= GL_NEVER + 7) { F.afunc = f; F.aref = clamp01(ref); } else gl_error(GL_INVALID_ENUM); }   /* r190 (02-5): ref NaN pasaba las dos comparaciones y quedaba guardado para el shader; clamp01 ya lo sanea */
/*r68:compat 4.5 a nulo(inmediato/valores/punto/raster/listas/píxel);sirve o RED,nunca salto a 0.*/
static void ff_set(float *d,int n,const double*v){for(int k=0;k<n;k++)d[k]=(float)v[k];}
#define FF_ID(x)(double)(x)
#define FF_NB(x)fmax(-1,(x)/127.0)
#define FF_NS(x)fmax(-1,(x)/32767.0)
#define FF_NI(x)fmax(-1,(x)/2147483647.0)
#define FF_NUB(x)((x)/255.0)
#define FF_NUS(x)((x)/65535.0)
#define FF_NUI(x)((x)/4294967295.0)
#define FF3(name,T,c,dst)GL(name,void,T x,T y,T z){double v[3]={c(x),c(y),c(z)};ff_set(dst,3,v);}
#define FF3V(name,T,c,dst)GL(name,void,const T*p){r132_snap_t r132_s __attribute__((cleanup(r132_snap_done))) = {0}; if (!r132_snap_in(&r132_s, p, 3*sizeof *p)) { gl_error(GL_INVALID_VALUE); return; } p = (__typeof__(p))r132_s.host; if(p){double v[3]={c(p[0]),c(p[1]),c(p[2])};ff_set(dst,3,v);}}
#define FF4(name,T,c,dst)GL(name,void,T x,T y,T z,T w){double v[4]={c(x),c(y),c(z),c(w)};ff_set(dst,4,v);}
#define FF4V(name,T,c,dst)GL(name,void,const T*p){r132_snap_t r132_s __attribute__((cleanup(r132_snap_done))) = {0}; if (!r132_snap_in(&r132_s, p, 4*sizeof *p)) { gl_error(GL_INVALID_VALUE); return; } p = (__typeof__(p))r132_s.host; if(p){double v[4]={c(p[0]),c(p[1]),c(p[2]),c(p[3])};ff_set(dst,4,v);}}
static void ff_col3(const double*v){ff_set(F.color,3,v);F.color[3]=1;}
#define FC3(name,T,c)GL(name,void,T x,T y,T z){double v[3]={c(x),c(y),c(z)};ff_col3(v);}
#define FC3V(name,T,c)GL(name,void,const T*p){r132_snap_t r132_s __attribute__((cleanup(r132_snap_done))) = {0}; if (!r132_snap_in(&r132_s, p, 3*sizeof *p)) { gl_error(GL_INVALID_VALUE); return; } p = (__typeof__(p))r132_s.host; if(p){double v[3]={c(p[0]),c(p[1]),c(p[2])};ff_col3(v);}}
FC3(glColor3b,int8_t,FF_NB)FC3(glColor3d,GLdouble,FF_ID)FC3(glColor3i,GLint,FF_NI)FC3(glColor3s,int16_t,FF_NS)FC3(glColor3ub,uint8_t,FF_NUB)FC3(glColor3ui,GLuint,FF_NUI)FC3(glColor3us,uint16_t,FF_NUS)
FC3V(glColor3bv,int8_t,FF_NB)FC3V(glColor3dv,GLdouble,FF_ID)FC3V(glColor3fv,GLfloat,FF_ID)FC3V(glColor3iv,GLint,FF_NI)
FC3V(glColor3sv,int16_t,FF_NS)FC3V(glColor3ubv,uint8_t,FF_NUB)FC3V(glColor3uiv,GLuint,FF_NUI)FC3V(glColor3usv,uint16_t,FF_NUS)
FF4(glColor4b,int8_t,FF_NB,F.color)FF4(glColor4d,GLdouble,FF_ID,F.color)FF4(glColor4i,GLint,FF_NI,F.color)
FF4(glColor4s,int16_t,FF_NS,F.color)FF4(glColor4ui,GLuint,FF_NUI,F.color)FF4(glColor4us,uint16_t,FF_NUS,F.color)
FF4V(glColor4bv,int8_t,FF_NB,F.color)FF4V(glColor4dv,GLdouble,FF_ID,F.color)FF4V(glColor4iv,GLint,FF_NI,F.color)
FF4V(glColor4sv,int16_t,FF_NS,F.color)FF4V(glColor4ubv,uint8_t,FF_NUB,F.color)FF4V(glColor4uiv,GLuint,FF_NUI,F.color)FF4V(glColor4usv,uint16_t,FF_NUS,F.color)
FF3(glNormal3b,int8_t,FF_NB,F.norm)FF3(glNormal3d,GLdouble,FF_ID,F.norm)FF3(glNormal3f,GLfloat,FF_ID,F.norm)FF3(glNormal3i,GLint,FF_NI,F.norm)FF3(glNormal3s,int16_t,FF_NS,F.norm)
FF3V(glNormal3bv,int8_t,FF_NB,F.norm)FF3V(glNormal3dv,GLdouble,FF_ID,F.norm)FF3V(glNormal3fv,GLfloat,FF_ID,F.norm)FF3V(glNormal3iv,GLint,FF_NI,F.norm)FF3V(glNormal3sv,int16_t,FF_NS,F.norm)
FF3(glSecondaryColor3b,int8_t,FF_NB,F.sec)FF3(glSecondaryColor3d,GLdouble,FF_ID,F.sec)FF3(glSecondaryColor3f,GLfloat,FF_ID,F.sec)
FF3(glSecondaryColor3i,GLint,FF_NI,F.sec)FF3(glSecondaryColor3s,int16_t,FF_NS,F.sec)FF3(glSecondaryColor3ub,uint8_t,FF_NUB,F.sec)
FF3(glSecondaryColor3ui,GLuint,FF_NUI,F.sec)FF3(glSecondaryColor3us,uint16_t,FF_NUS,F.sec)
FF3V(glSecondaryColor3bv,int8_t,FF_NB,F.sec)FF3V(glSecondaryColor3dv,GLdouble,FF_ID,F.sec)FF3V(glSecondaryColor3fv,GLfloat,FF_ID,F.sec)
FF3V(glSecondaryColor3iv,GLint,FF_NI,F.sec)FF3V(glSecondaryColor3sv,int16_t,FF_NS,F.sec)FF3V(glSecondaryColor3ubv,uint8_t,FF_NUB,F.sec)
FF3V(glSecondaryColor3uiv,GLuint,FF_NUI,F.sec)FF3V(glSecondaryColor3usv,uint16_t,FF_NUS,F.sec)
GL(glFogCoordf,void,GLfloat c){F.fogc=c;}GL(glFogCoordd,void,GLdouble c){F.fogc=(float)c;}
GL(glFogCoordfv,void,const GLfloat *p){ /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(1*sizeof *p); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, p, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 p = (__typeof__(p))r132_s0.host;
if(p)F.fogc=p[0];}GL(glFogCoorddv,void,const GLdouble*p){ /*r133: gemelo dv de glFogCoordfv, leia guest en sitio*/ r132_snap_t r132_s __attribute__((cleanup(r132_snap_done))) = {0}; if (!r132_snap_in(&r132_s, p, sizeof *p)) { gl_error(GL_INVALID_VALUE); return; } p = (__typeof__(p))r132_s.host; if(p)F.fogc=(float)p[0];}
GL(glEdgeFlag,void,uint32_t f){F.edge=f!=0;}GL(glEdgeFlagv,void,const uint8_t*p){ /*r133: leia guest en sitio*/ r132_snap_t r132_s __attribute__((cleanup(r132_snap_done))) = {0}; if (!r132_snap_in(&r132_s, p, sizeof *p)) { gl_error(GL_INVALID_VALUE); return; } p = (__typeof__(p))r132_s.host; if(p)F.edge=p[0]!=0;}
static void ff_tc(int n,const double*v){double d[4]={0,0,0,1};for(int k=0;k<n;k++)d[k]=v[k];ff_set(S.va[8],4,d);}
#define FT1(name,T)GL(name,void,T x){double v[1]={x};ff_tc(1,v);}
#define FT2(name,T)GL(name,void,T x,T y){double v[2]={x,y};ff_tc(2,v);}
#define FT3(name,T)GL(name,void,T x,T y,T z){double v[3]={x,y,z};ff_tc(3,v);}
#define FTV(name,T,n)GL(name,void,const T*p){r132_snap_t r132_s __attribute__((cleanup(r132_snap_done))) = {0}; if (!r132_snap_in(&r132_s, p, (size_t)n*sizeof *p)) { gl_error(GL_INVALID_VALUE); return; } p = (__typeof__(p))r132_s.host; if(p){double v[4];for(int k=0;k<n;k++)v[k]=p[k];ff_tc(n,v);}}
FT1(glTexCoord1d,GLdouble)FT1(glTexCoord1f,GLfloat)FT1(glTexCoord1i,GLint)FT1(glTexCoord1s,int16_t)FT2(glTexCoord2d,GLdouble)FT2(glTexCoord2f,GLfloat)FT2(glTexCoord2i,GLint)FT2(glTexCoord2s,int16_t)
FT3(glTexCoord3d,GLdouble)FT3(glTexCoord3f,GLfloat)FT3(glTexCoord3i,GLint)FT3(glTexCoord3s,int16_t)FF4(glTexCoord4d,GLdouble,FF_ID,S.va[8])FF4(glTexCoord4f,GLfloat,FF_ID,S.va[8])
FF4(glTexCoord4i,GLint,FF_ID,S.va[8])FF4(glTexCoord4s,int16_t,FF_ID,S.va[8])FTV(glTexCoord1dv,GLdouble,1)FTV(glTexCoord1fv,GLfloat,1)FTV(glTexCoord1iv,GLint,1)FTV(glTexCoord1sv,int16_t,1)
FTV(glTexCoord2dv,GLdouble,2)FTV(glTexCoord2fv,GLfloat,2)FTV(glTexCoord2iv,GLint,2)FTV(glTexCoord2sv,int16_t,2)
FTV(glTexCoord3dv,GLdouble,3)FTV(glTexCoord3fv,GLfloat,3)FTV(glTexCoord3iv,GLint,3)FTV(glTexCoord3sv,int16_t,3)FF4V(glTexCoord4dv,GLdouble,FF_ID,S.va[8])FF4V(glTexCoord4fv,GLfloat,FF_ID,S.va[8])
FF4V(glTexCoord4iv,GLint,FF_ID,S.va[8])FF4V(glTexCoord4sv,int16_t,FF_ID,S.va[8])
/*inmediato:vértices pos/color/tex0 recogidos y dibujados por draw_arrays restaurando el VAO*/
static float *g_im;static int g_im_n,g_im_cap,g_im_mode=-1;
typedef struct {int mode,n;float *v;} im_seg;
typedef struct {im_seg*seg;int n,cap;uint8_t used;} im_list;
static im_list*g_lists;static int g_nlists,g_list_next=1,g_list_rec,g_list_exec;
static im_list*list_of(GLuint id,int make){
if(!id||id>1048576)return NULL;
if((int)id>=g_nlists){if(!make)return NULL;int n=(int)id+64;
/* r84: realloc sin comprobar: en OOM memset escribia en NULL y se perdia la tabla */
im_list*nl=realloc(g_lists,(size_t)n*sizeof *g_lists);if(!nl){RED1("display list table out of memory");return NULL;}
g_lists=nl;memset(g_lists+g_nlists,0,(size_t)(n-g_nlists)*sizeof *g_lists);g_nlists=n;}
return&g_lists[id];
}
/* r84: grabar un segmento sin OOM silencioso (cap solo sube si realloc acierta) */
static void im_seg_push(im_list*l,int mode,const float*v,int n){
if(l->n==l->cap){if(l->cap>INT_MAX/2){RED1("display list segments out of memory: segment dropped");return;}int nc=l->cap?l->cap*2:8;im_seg*ns=realloc(l->seg,(size_t)nc*sizeof *l->seg);   /* r159 (02-4): cap*2 sin cota int */
if(!ns){RED1("display list segments out of memory: segment dropped");return;}l->seg=ns;l->cap=nc;}
float*copy=malloc((size_t)(n?n:1)*48);if(!copy){RED1("display list segment out of memory: dropped");return;}
if(n)memcpy(copy,v,(size_t)n*48);
l->seg[l->n++]=(im_seg){mode,n,copy};
}
static void im_draw(int mode,const float *v,int n){
if(n<=0)return;
vao_t*o=cur_vao();static const int at[3]={0,3,8};vattr_t sa[3];vbind_t sb[3];
for(int k=0;k<3;k++){int i=at[k];sa[k]=o->a[i];sb[k]=o->b[i];vbind_t*bi=&o->b[i];   /* r172 (02-6): o->b[i] recalculado en cada campo al montar y restaurar */
o->a[i]=(vattr_t){1,4,0,0,0,GL_FLOAT,0};
buf_bind_set(&bi->buf,0,NULL);bi->client=1;bi->stride=48;bi->div=0;
bi->off=(uintptr_t)(v+k*4);}
draw_arrays((GLenum)mode,0,n,1,0);
for(int k=0;k<3;k++){int i=at[k];o->a[i]=sa[k];vbind_t*bi=&o->b[i];   /* r172 (02-6) */
buf_bind_set(&bi->buf,sb[k].buf.name,sb[k].buf.obj);
bi->client=sb[k].client;bi->stride=sb[k].stride;bi->div=sb[k].div;bi->off=sb[k].off;}
}
static void ff_vertex(double x,double y,double z,double w){
if(g_im_mode<0)return;
if(g_im_n>=(1<<20)){RED1("immediate mode over 1M vertices: dropped");return;}
if(g_im_n==g_im_cap){int nc=g_im_cap?g_im_cap*2:256;float*nv=realloc(g_im,(size_t)nc*48);
if(!nv){RED1("immediate mode out of memory: vertex dropped");return;}g_im=nv;g_im_cap=nc;}
float *d=g_im+(size_t)g_im_n++*12;
d[0]=(float)x;d[1]=(float)y;d[2]=(float)z;d[3]=(float)w;
memcpy(d+4,F.color,16);memcpy(d+8,S.va[8],16);
}
GL(glBegin,void,GLenum mode){
if(mode>9){gl_error(GL_INVALID_ENUM);return;}
if(g_im_mode>=0){gl_error(GL_INVALID_OPERATION);return;}
g_im_mode=(int)mode;g_im_n=0;
}
GL(glEnd,void,void){
if(g_im_mode<0){gl_error(GL_INVALID_OPERATION);return;}
int mode=g_im_mode;g_im_mode=-1;
if(g_list_rec){im_list*l=list_of((GLuint)g_list_rec,1);
if(l)im_seg_push(l,mode,g_im,g_im_n);
if(!g_list_exec)return;}
im_draw(mode,g_im,g_im_n);
}
#define FV2(name,T)GL(name,void,T x,T y){ff_vertex(x,y,0,1);}
#define FV3(name,T)GL(name,void,T x,T y,T z){ff_vertex(x,y,z,1);}
#define FV4(name,T)GL(name,void,T x,T y,T z,T w){ff_vertex(x,y,z,w);}
#define FVV(name,T,n)GL(name,void,const T*p){r132_snap_t r132_s __attribute__((cleanup(r132_snap_done))) = {0}; if (!r132_snap_in(&r132_s, p, (size_t)n*sizeof *p)) { gl_error(GL_INVALID_VALUE); return; } p = (__typeof__(p))r132_s.host; if(p)ff_vertex(p[0],n>1?p[1]:0,n>2?p[2]:0,n>3?p[3]:1);}
FV2(glVertex2d,GLdouble)FV2(glVertex2f,GLfloat)FV2(glVertex2i,GLint)FV2(glVertex2s,int16_t)FV3(glVertex3d,GLdouble)FV3(glVertex3f,GLfloat)FV3(glVertex3i,GLint)FV3(glVertex3s,int16_t)
FV4(glVertex4d,GLdouble)FV4(glVertex4f,GLfloat)FV4(glVertex4i,GLint)FV4(glVertex4s,int16_t)FVV(glVertex2dv,GLdouble,2)FVV(glVertex2fv,GLfloat,2)FVV(glVertex2iv,GLint,2)FVV(glVertex2sv,int16_t,2)
FVV(glVertex3dv,GLdouble,3)FVV(glVertex3fv,GLfloat,3)FVV(glVertex3iv,GLint,3)FVV(glVertex3sv,int16_t,3)
FVV(glVertex4dv,GLdouble,4)FVV(glVertex4fv,GLfloat,4)FVV(glVertex4iv,GLint,4)FVV(glVertex4sv,int16_t,4)
static void ff_rect(double x1,double y1,double x2,double y2){
int was=g_im_mode;if(was<0)h_glBegin(GL_QUADS);
ff_vertex(x1,y1,0,1);ff_vertex(x2,y1,0,1);ff_vertex(x2,y2,0,1);ff_vertex(x1,y2,0,1);
if(was<0)h_glEnd();
}
#define FR(name,T)GL(name,void,T a,T b,T c,T d){ff_rect(a,b,c,d);}
#define FRV(name,T)GL(name,void,const T*p,const T*q){r132_snap_t r132_s __attribute__((cleanup(r132_snap_done))) = {0}; r132_snap_t r132_t __attribute__((cleanup(r132_snap_done))) = {0}; if (!r132_snap_in(&r132_s, p, 2*sizeof *p) || !r132_snap_in(&r132_t, q, 2*sizeof *q)) { gl_error(GL_INVALID_VALUE); return; } p = (__typeof__(p))r132_s.host; q = (__typeof__(q))r132_t.host; if(p&&q)ff_rect(p[0],p[1],q[0],q[1]);}
FR(glRectd,GLdouble)FR(glRectf,GLfloat)FR(glRecti,GLint)FR(glRects,int16_t)FRV(glRectdv,GLdouble)FRV(glRectfv,GLfloat)FRV(glRectiv,GLint)FRV(glRectsv,int16_t)
/*listas:solo segmentos inmediato;otro comando dentro de la lista no se graba(RED al llamar)*/
GL(glGenLists,GLuint,GLsizei n){
/* r84: sin tope, g_list_next desbordaba y se devolvian ids que list_of rechaza */
if(n<0){gl_error(GL_INVALID_VALUE);return 0;}   /* r233 (02-1): negativo es INVALID_VALUE, no OUT_OF_MEMORY */
if(!n)return 0;   /* r233 (02-1): rango 0 no reserva nada ni es error, como el resto de Gen con n=0 */
if(n>1048576||g_list_next>1048576-n+1){gl_error(GL_OUT_OF_MEMORY);return 0;}
GLuint base=(GLuint)g_list_next;g_list_next+=n;
for(GLsizei i=0;i<n;i++){im_list*l=list_of(base+(GLuint)i,1);if(l)l->used=1;}
return base;
}
GL(glIsList,uint32_t,GLuint id){im_list*l=list_of(id,0);return l&&l->used;}
GL(glNewList,void,GLuint id,GLenum mode){
if(mode!=0x1300&&mode!=0x1301){gl_error(GL_INVALID_ENUM);return;}   /* r229 (02-6): un modo inventado compilaba como GL_COMPILE */
if(g_list_rec||g_im_mode>=0){gl_error(GL_INVALID_OPERATION);return;}
im_list*l=list_of(id,1);if(!l){gl_error(GL_INVALID_VALUE);return;}
for(int i=0;i<l->n;i++)free(l->seg[i].v);
l->n=0;l->used=1;g_list_rec=(int)id;g_list_exec=mode==0x1301;
}
GL(glEndList,void,void){if(g_im_mode>=0){gl_error(GL_INVALID_OPERATION);return;}   /* r229 (02-6): cerraba la lista dentro de glBegin y el segmento quedaba fuera */ if(!g_list_rec)gl_error(GL_INVALID_OPERATION);g_list_rec=0;}
GL(glDeleteLists,void,GLuint base,GLsizei n){
/* r198 (02-8): n negativo no borraba nada ni daba error, y
 * base+n envolvia el GLuint y borraba listas bajas ajenas. */
if(n<0){gl_error(GL_INVALID_VALUE);return;}
for(GLsizei i=0;i<n;i++){uint64_t id=(uint64_t)base+(uint64_t)i;if(id>UINT32_MAX)break;im_list*l=list_of((GLuint)id,0);if(!l)continue;
for(int j=0;j<l->n;j++)free(l->seg[j].v);
free(l->seg);memset(l,0,sizeof *l);}
}
GL(glCallList,void,GLuint id){
if(g_im_mode>=0){gl_error(GL_INVALID_OPERATION);return;}   /* r229 (02-6): dibujaba la lista dentro de glBegin, como EndList */
im_list*l=list_of(id,0);if(!l||!l->used)return;
int n0=l->n;/* r84: foto al entrar (auto-llamada grabando, abajo) */
if(g_list_rec){im_list*d=list_of((GLuint)g_list_rec,1);//anidada:copia segmentos
/* r84: auto-llamada grabando (d==l): l->n crecia al copiar y el bucle no acababa.
   list_of puede realojar g_lists, asi que l se re-resuelve tras obtener d. */
if(d){l=list_of(id,0);if(l)for(int i=0;i<n0;i++)im_seg_push(d,l->seg[i].mode,l->seg[i].v,l->seg[i].n);}
if(!g_list_exec||!l)return;}
for(int i=0;i<n0;i++)im_draw(l->seg[i].mode,l->seg[i].v,l->seg[i].n);
}
GL(glListBase,void,GLuint b){F.list_base=b>INT32_MAX?INT32_MAX:(int)b;}   /* r198 (02-8): una base > INT_MAX se volvia negativa y CallLists sumaba hacia atras */
GL(glCallLists,void,GLsizei n,GLenum type,const void *lists){ /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(r132_bytes(n,type==GL_BYTE||type==GL_UNSIGNED_BYTE?1:type==GL_SHORT||type==GL_UNSIGNED_SHORT?2:4,1<<20)); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, lists, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 lists = (__typeof__(lists))r132_s0.host;

/* r198 (02-8): un type ajeno con n=0 no entraba al bucle y
 * salia sin INVALID_ENUM. */
if(type!=GL_BYTE&&type!=GL_UNSIGNED_BYTE&&type!=GL_SHORT&&type!=GL_UNSIGNED_SHORT&&type!=GL_INT&&type!=GL_UNSIGNED_INT&&type!=GL_FLOAT){gl_error(GL_INVALID_ENUM);return;}
if(n<0||!lists){gl_error(GL_INVALID_VALUE);return;}
for(GLsizei i=0;i<n;i++){int64_t id;
switch(type){case GL_BYTE:id=((const int8_t*)lists)[i];break; case GL_UNSIGNED_BYTE:id=((const uint8_t*)lists)[i];break;
case GL_SHORT:id=((const int16_t*)lists)[i];break; case GL_UNSIGNED_SHORT:id=((const uint16_t*)lists)[i];break;
case GL_INT:id=((const int32_t*)lists)[i];break; case GL_UNSIGNED_INT:id=((const uint32_t*)lists)[i];break;
case GL_FLOAT:{double fv=((const float *)lists)[i];id=fv!=fv?0:fv>4e18?(int64_t)4e18:fv<-4e18?-(int64_t)4e18:(int64_t)fv;break;}   /* r191 (02-6): NaN/inf/enorme al cast a int64 era UB */
default: gl_error(GL_INVALID_ENUM);return;}
if(id+F.list_base>0)h_glCallList((GLuint)(id+F.list_base));}
}
/*punto/raster/píxel compat*/
static void point_param(GLenum p,const double*v,int n){
int i=p==0x8126?0:p==0x8127?1:p==0x8128?2:p==0x8129?3:-1;
if(p==0x8ca0){if(v[0]==0x8ca1||v[0]==0x8ca2)F.porigin=(int)v[0];else gl_error(GL_INVALID_ENUM);return;}
if(i<0){gl_error(GL_INVALID_ENUM);return;}
/* r191 (02-8): NaN pasaba v[0]<0 y los componentes 1/2 de la
 * atenuacion ni se miraban: negativo/NaN quedaba guardado. */
for(int k=0;k<n;k++)if(!(v[k]>=0)){gl_error(GL_INVALID_VALUE);return;}
for(int k=0;k<n&&i+k<6;k++)F.ppar[i+k]=(float)v[k];
if(F.ppar[3]!=1||F.ppar[4]||F.ppar[5])RED1("point distance attenuation unimpl");
}
GL(glPointParameterf,void,GLenum p,GLfloat v){double d=v;point_param(p,&d,1);}
GL(glPointParameteri,void,GLenum p,GLint v){double d=v;point_param(p,&d,1);}
GL(glPointParameterfv,void,GLenum p,const GLfloat *v){ /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)((p==0x8129?3:1)*sizeof *v); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, v, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 v = (__typeof__(v))r132_s0.host;
if(v){double d[3]={v[0],p==0x8129?v[1]:0,p==0x8129?v[2]:0};point_param(p,d,p==0x8129?3:1);}}
GL(glPointParameteriv,void,GLenum p,const GLint*v){ /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)((p==0x8129?3:1)*sizeof *v); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, v, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 v = (__typeof__(v))r132_s0.host;
if(v){double d[3]={v[0],p==0x8129?v[1]:0,p==0x8129?v[2]:0};point_param(p,d,p==0x8129?3:1);}}
#define FW2(name,T)GL(name,void,T x,T y){F.rast[0]=x;F.rast[1]=y;F.rast[2]=0;F.rast[3]=1;rast_capture();}
#define FW3(name,T)GL(name,void,T x,T y,T z){F.rast[0]=x;F.rast[1]=y;F.rast[2]=z;F.rast[3]=1;rast_capture();}
#define FWV(name,T,n)GL(name,void,const T*p){r132_snap_t r132_s __attribute__((cleanup(r132_snap_done))) = {0}; if (!r132_snap_in(&r132_s, p, (size_t)n*sizeof *p)) { gl_error(GL_INVALID_VALUE); return; } p = (__typeof__(p))r132_s.host; if(p){F.rast[0]=p[0];F.rast[1]=n>1?p[1]:0;F.rast[2]=n>2?p[2]:0;F.rast[3]=n>3?p[3]:1;rast_capture();}}
#define FW4(name,T)GL(name,void,T x,T y,T z,T w){F.rast[0]=x;F.rast[1]=y;F.rast[2]=z;F.rast[3]=w;rast_capture();}
#define FW4V(name,T)GL(name,void,const T*p){r132_snap_t r132_s __attribute__((cleanup(r132_snap_done))) = {0}; if (!r132_snap_in(&r132_s, p, (size_t)4*sizeof *p)) { gl_error(GL_INVALID_VALUE); return; } p = (__typeof__(p))r132_s.host; if(p){F.rast[0]=p[0];F.rast[1]=p[1];F.rast[2]=p[2];F.rast[3]=p[3];rast_capture();}}
FW2(glWindowPos2d,GLdouble)FW2(glWindowPos2f,GLfloat)FW2(glWindowPos2i,GLint)FW2(glWindowPos2s,int16_t)
FW3(glWindowPos3d,GLdouble)FW3(glWindowPos3f,GLfloat)FW3(glWindowPos3i,GLint)FW3(glWindowPos3s,int16_t)
FWV(glWindowPos2dv,GLdouble,2)FWV(glWindowPos2fv,GLfloat,2)FWV(glWindowPos2iv,GLint,2)FWV(glWindowPos2sv,int16_t,2)
FWV(glWindowPos3dv,GLdouble,3)FWV(glWindowPos3fv,GLfloat,3)FWV(glWindowPos3iv,GLint,3)FWV(glWindowPos3sv,int16_t,3)
FW2(glRasterPos2d,GLdouble)FW2(glRasterPos2f,GLfloat)FW2(glRasterPos2i,GLint)FW2(glRasterPos2s,int16_t)
FW3(glRasterPos3d,GLdouble)FW3(glRasterPos3f,GLfloat)FW3(glRasterPos3i,GLint)FW3(glRasterPos3s,int16_t)FW4(glRasterPos4d,GLdouble)FW4(glRasterPos4f,GLfloat)
FW4(glRasterPos4i,GLint)FW4(glRasterPos4s,int16_t)FWV(glRasterPos2dv,GLdouble,2)FWV(glRasterPos2fv,GLfloat,2)FWV(glRasterPos2iv,GLint,2)FWV(glRasterPos2sv,int16_t,2)
FWV(glRasterPos3dv,GLdouble,3)FWV(glRasterPos3fv,GLfloat,3)FWV(glRasterPos3iv,GLint,3)FWV(glRasterPos3sv,int16_t,3)FW4V(glRasterPos4dv,GLdouble)FW4V(glRasterPos4fv,GLfloat)
FW4V(glRasterPos4iv,GLint)FW4V(glRasterPos4sv,int16_t)
/* r198 (02-9): argumentos invalidos solo dejaban RED y
 * glGetError decia NO_ERROR (gemelo de r197 (02-8)); lo
 * valido no servido sigue solo con RED. */
GL(glBitmap,void,GLsizei w,GLsizei h,GLfloat xo,GLfloat yo,GLfloat xm,GLfloat ym,const uint8_t*b){
(void)xo;(void)yo;(void)b;
if(w<0||h<0){gl_error(GL_INVALID_VALUE);return;}
RED1("glBitmap unimpl");F.rast[0]+=fin_f(xm);F.rast[1]+=fin_f(ym);
}
GL(glDrawPixels,void,GLsizei w,GLsizei h,GLenum fmt,GLenum type,const void *p){
(void)p;
if(w<0||h<0){gl_error(GL_INVALID_VALUE);return;}
if(!fmt||!type){gl_error(GL_INVALID_ENUM);return;}
RED1("glDrawPixels unimpl");
}
GL(glCopyPixels,void,GLint x,GLint y,GLsizei w,GLsizei h,GLenum type){
(void)x;(void)y;
if(w<0||h<0){gl_error(GL_INVALID_VALUE);return;}
if(type!=GL_COLOR&&type!=GL_DEPTH&&type!=GL_STENCIL){gl_error(GL_INVALID_ENUM);return;}
RED1("glCopyPixels unimpl");
}
GL(glAccum,void,GLenum op,GLfloat v){(void)v;if(op<0x100||op>0x104){gl_error(GL_INVALID_ENUM);return;}RED1("glAccum: no accumulation buffer");}
/* r197 (02-9): GL acota el clear de acumulacion a [-1,1];
 * NaN/infinito/2 quedaban guardados y el getter los devolvia
 * crudos (glClearColor ya sanea con fin_f/clamp01). */
GL(glClearAccum,void,GLfloat r,GLfloat g,GLfloat b,GLfloat a){F.accum[0]=fmaxf(-1,fminf(1,nan_f(r,0)));F.accum[1]=fmaxf(-1,fminf(1,nan_f(g,0)));F.accum[2]=fmaxf(-1,fminf(1,nan_f(b,0)));F.accum[3]=fmaxf(-1,fminf(1,nan_f(a,0)));}   /* r70 */
GL(glClearIndex,void,GLfloat c){F.clear_idx=c;if(c)RED1("glClearIndex: colour-index mode unimpl");}
GL(glIndexMask,void,GLuint m){F.idx_mask=m;}
#define FI(name,T)GL(name,void,T c){F.idx=(float)c;}
#define FIV(name,T)GL(name,void,const T*p){r132_snap_t r132_s __attribute__((cleanup(r132_snap_done))) = {0}; if (!r132_snap_in(&r132_s, p, sizeof *p)) { gl_error(GL_INVALID_VALUE); return; } p = (__typeof__(p))r132_s.host; if(p)F.idx=(float)p[0];}
FI(glIndexd,GLdouble)FI(glIndexf,GLfloat)FI(glIndexi,GLint)FI(glIndexs,int16_t)FI(glIndexub,uint8_t)
FIV(glIndexdv,GLdouble)FIV(glIndexfv,GLfloat)FIV(glIndexiv,GLint)FIV(glIndexsv,int16_t)FIV(glIndexubv,uint8_t)
static float g_pmap[10][256];static int g_pmap_n[10];
static int pmap_i(GLenum m){return m>=0xc70&&m<=0xc79?(int)(m-0xc70):-1;}//PIXEL_MAP_*_TO_*
GL(glPixelMapfv,void,GLenum m,GLsizei n,const GLfloat *v){ /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(r132_bytes(n,sizeof *v,1<<20)); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, v, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 v = (__typeof__(v))r132_s0.host;

int i=pmap_i(m);if(i<0||n<0||n>256||(n&&(n&(n-1)))||(n&&!v)){if(i<0)gl_error(GL_INVALID_ENUM);else gl_error(GL_INVALID_VALUE);return;}   /* r198 (02-7): mapa ajeno solo RED sin error, y un tamano que no es potencia de dos se guardaba */
g_pmap_n[i]=n;for(int k=0;k<n;k++)g_pmap[i][k]=v[k];
RED1("pixel maps are stored but not applied");
}
GL(glPixelMapuiv,void,GLenum m,GLsizei n,const GLuint*v){ /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(r132_bytes(n,sizeof *v,1<<20)); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, v, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 v = (__typeof__(v))r132_s0.host;

int i=pmap_i(m);if(i<0||n<0||n>256||(n&&(n&(n-1)))||(n&&!v)){if(i<0)gl_error(GL_INVALID_ENUM);else gl_error(GL_INVALID_VALUE);return;}   /* r198 (02-7): mapa ajeno solo RED sin error, y un tamano que no es potencia de dos se guardaba */
g_pmap_n[i]=n;for(int k=0;k<n;k++)g_pmap[i][k]=(float)v[k];
RED1("pixel maps are stored but not applied");
}
GL(glPixelMapusv,void,GLenum m,GLsizei n,const uint16_t*v){ /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(r132_bytes(n,sizeof *v,1<<20)); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, v, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 v = (__typeof__(v))r132_s0.host;

int i=pmap_i(m);if(i<0||n<0||n>256||(n&&(n&(n-1)))||(n&&!v)){if(i<0)gl_error(GL_INVALID_ENUM);else gl_error(GL_INVALID_VALUE);return;}   /* r198 (02-7): mapa ajeno solo RED sin error, y un tamano que no es potencia de dos se guardaba */
g_pmap_n[i]=n;for(int k=0;k<n;k++)g_pmap[i][k]=v[k];
RED1("pixel maps are stored but not applied");
}
GL(glGetPixelMapfv,void,GLenum m,GLfloat *v){int i=pmap_i(m);if(i<0||!v){if(i<0)gl_error(GL_INVALID_ENUM);return;}if(plat_mem_write((uint64_t)(uintptr_t)v,g_pmap[i],(size_t)g_pmap_n[i]*4))gl_error(GL_INVALID_VALUE);}   /* r132 */
GL(glGetPixelMapuiv,void,GLenum m,GLuint*v){int i=pmap_i(m);if(i<0||!v){if(i<0)gl_error(GL_INVALID_ENUM);return;}uint32_t o[256];for(int k=0;k<g_pmap_n[i];k++){float f=fin_f(g_pmap[i][k]);o[k]=f<=0?0:f>=4294967296.f?UINT32_MAX:(uint32_t)f;}   /* r189 (02-3): negativo/NaN/enorme al cast sin signo era UB */if(plat_mem_write((uint64_t)(uintptr_t)v,o,(size_t)g_pmap_n[i]*4))gl_error(GL_INVALID_VALUE);}   /* r132 */
GL(glGetPixelMapusv,void,GLenum m,uint16_t*v){int i=pmap_i(m);if(i<0||!v){if(i<0)gl_error(GL_INVALID_ENUM);return;}uint16_t o[256];for(int k=0;k<g_pmap_n[i];k++){float f=fin_f(g_pmap[i][k]);o[k]=f<=0?0:f>=65536.f?65535:(uint16_t)f;}   /* r189 (02-3) */if(plat_mem_write((uint64_t)(uintptr_t)v,o,(size_t)g_pmap_n[i]*2))gl_error(GL_INVALID_VALUE);}   /* r132 */
GL(glPixelTransferf,void,GLenum p,GLfloat v){h_glPixelTransferi(p,glint_f(v));}   /* r189 (02-3): su gemelo glPixelStoref ya acotaba (r73) */
/*arrays cliente compat:punteros,ArrayElement,InterleavedArrays,attrib stack*/
GL(glSecondaryColorPointer,void,GLint size,GLenum type,GLsizei stride,const void *p){
(void)size;(void)type;(void)stride;F.sec_ptr=p;RED1("secondary colour array unread");
}
GL(glFogCoordPointer,void,GLenum type,GLsizei stride,const void *p){
(void)type;(void)stride;F.fog_ptr=p;RED1("fog coordinate array unread");
}
GL(glEdgeFlagPointer,void,GLsizei stride,const void *p){(void)stride;F.edge_ptr=p;}
GL(glIndexPointer,void,GLenum type,GLsizei stride,const void *p){(void)type;(void)stride;F.idx_ptr=p;}
static double arr_read(const uint8_t*p,GLenum type){
switch(type){case GL_FLOAT:{float v;memcpy(&v,p,4);return v;}case GL_DOUBLE:{double v;memcpy(&v,p,8);return v;}
case GL_INT:{int32_t v;memcpy(&v,p,4);return v;}case GL_UNSIGNED_INT:{uint32_t v;memcpy(&v,p,4);return v;}
case GL_SHORT:{int16_t v;memcpy(&v,p,2);return v;}case GL_UNSIGNED_SHORT:{uint16_t v;memcpy(&v,p,2);return v;}
case GL_BYTE:return(int8_t)*p;default:return*p;}
}
GL(glArrayElement,void,GLint i){
if(i<0){gl_error(GL_INVALID_VALUE);return;}
vao_t*o=cur_vao();double pos[4]={0,0,0,1};
static const int at[3]={0,3,8};
for(int k=0;k<3;k++){int a=at[k];vattr_t*atv=&o->a[a];if(!atv->on)continue;   /* r171 (02-1): o->a[a] recalculado y size/type releidos por atributo y componente */
vbind_t*b=vb_of(o,a);
if(!b->client){RED1("glArrayElement with a buffer array unimpl");continue;}
int asz=atv->size;GLenum aty=atv->type;   /* r171 (02-1) */
uint8_t elem[32]={0};size_t esz=(size_t)(asz<4?asz:4)*(size_t)vtype_bytes(aty);   /* r132; r171 (02-1) */
if(esz>sizeof elem||plat_mem_read(b->off+(uint64_t)i*(uint64_t)b->stride+atv->rel,elem,esz)){RED1("glArrayElement: client array unreadable");continue;}   /* r171 (02-1) */
double v[4]={0,0,0,1};
for(int c=0;c<asz&&c<4;c++)v[c]=arr_read(elem+(size_t)c*(size_t)vtype_bytes(aty),aty);   /* r171 (02-1) */
if(a==0)memcpy(pos,v,sizeof pos);
else if(a==3){ff_set(F.color,4,v);if(asz==3)F.color[3]=1;}   /* r171 (02-1) */
else ff_tc(asz,v);}   /* r171 (02-1) */
if(g_im_mode>=0)ff_vertex(pos[0],pos[1],pos[2],pos[3]);
}
GL(glInterleavedArrays,void,GLenum fmt,GLsizei stride,const void *p){
/*formato:tex(0/2/4f)color(0/3f/4f/4ub)normal(0/3f)vertex(2/3/4f),offsets en bytes*/
static const struct {int t,c,n,v;}tab[16]={{0,0,0,2},{0,0,0,3},{0,4,0,2},{0,4,0,3},{0,3,0,3},{0,0,3,3},{0,4,3,3},{2,0,0,3},
{4,0,0,4},{2,4,0,3},{2,3,0,3},{2,0,3,3},{2,4,3,3},{4,4,3,4},{0,0,0,0},{0,0,0,0}};
if(fmt<0x2a20||fmt>0x2a2d){gl_error(GL_INVALID_ENUM);return;}
const int*f=(const int*)&tab[fmt-0x2a20];
int tc=f[0]*4,cc=f[1]==4&&(fmt==0x2a22||fmt==0x2a23||fmt==0x2a29)?4:f[1]*4,nc=f[2]*4;
int total=tc+cc+nc+f[3]*4;if(!stride)stride=total;
const uint8_t*b=p;
if(f[0]){ff_pointer(8,f[0],GL_FLOAT,stride,b,0,__func__);cur_vao()->a[8].on=1;}
if(f[1]){int ub=cc==4&&f[1]==4&&(fmt==0x2a22||fmt==0x2a23||fmt==0x2a29);
ff_pointer(3,f[1],ub?GL_UNSIGNED_BYTE:GL_FLOAT,stride,b+tc,ub,__func__);cur_vao()->a[3].on=1;}
if(f[2]){ff_pointer(2,3,GL_FLOAT,stride,b+tc+cc,0,__func__);cur_vao()->a[2].on=1;}
ff_pointer(0,f[3],GL_FLOAT,stride,b+tc+cc+nc,0,__func__);cur_vao()->a[0].on=1;
}
/* g_attrib_depth/g_client_depth: declarados junto a los getters r70 */
GL(glPushAttrib,void,GLbitfield mask){(void)mask;if(g_attrib_depth>=16)gl_error(0x503);else g_attrib_depth++;RED1("glPushAttrib state is not saved");}
GL(glPopAttrib,void,void){if(!g_attrib_depth)gl_error(0x504);else g_attrib_depth--;}
GL(glPushClientAttrib,void,GLbitfield mask){(void)mask;if(g_client_depth>=16)gl_error(0x503);else g_client_depth++;RED1("glPushClientAttrib state is not saved");}
GL(glPopClientAttrib,void,void){if(!g_client_depth)gl_error(0x504);else g_client_depth--;}
/*residencia de textura+evaluadores compat*/
GL(glPrioritizeTextures,void,GLsizei n,const GLuint*t,const GLfloat *p){(void)n;(void)t;(void)p;}
GL(glAreTexturesResident,uint32_t,GLsizei n,const GLuint*t,uint8_t*r){ /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_snap_t r132_s1 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(r132_bytes(n,sizeof *t,1<<20)); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, t, (size_t)r132_n0)) return 0; }
 { int64_t r132_n1 = (int64_t)(r132_bytes(n,sizeof *r,1<<20)); if (r132_n1 < 0 || !r132_snap_outz(&r132_s1, r, (size_t)r132_n1)) return 0; }
 t = (__typeof__(t))r132_s0.host;
 r = (__typeof__(r))r132_s1.host;

if(n<0){gl_error(GL_INVALID_VALUE);return 0;}
uint32_t all=1;
for(GLsizei i=0;i<n;i++){tex_t*x=tex_of(t[i]);int res=x&&x->target!=0;if(r)r[i]=(uint8_t)res;all&=(uint32_t)res;}
return all;
}
#define FF_RED(name,...)GL(name,void,__VA_ARGS__){RED1(#name " unimpl");}
FF_RED(glMap1d,GLenum t,GLdouble a,GLdouble b,GLint s,GLint o,const GLdouble*p)FF_RED(glMap1f,GLenum t,GLfloat a,GLfloat b,GLint s,GLint o,const GLfloat *p)
FF_RED(glMap2d,GLenum t,GLdouble a,GLdouble b,GLint s,GLint o,GLdouble c,GLdouble d,GLint e,GLint f,const GLdouble*p)
FF_RED(glMap2f,GLenum t,GLfloat a,GLfloat b,GLint s,GLint o,GLfloat c,GLfloat d,GLint e,GLint f,const GLfloat *p)FF_RED(glEvalCoord1d,GLdouble u)FF_RED(glEvalCoord1f,GLfloat u)
FF_RED(glEvalCoord2d,GLdouble u,GLdouble v)FF_RED(glEvalCoord2f,GLfloat u,GLfloat v)FF_RED(glEvalCoord1dv,const GLdouble*p)FF_RED(glEvalCoord1fv,const GLfloat *p)
FF_RED(glEvalCoord2dv,const GLdouble*p)FF_RED(glEvalCoord2fv,const GLfloat *p)FF_RED(glEvalMesh1,GLenum m,GLint a,GLint b)FF_RED(glEvalMesh2,GLenum m,GLint a,GLint b,GLint c,GLint d)
FF_RED(glEvalPoint1,GLint i)FF_RED(glEvalPoint2,GLint i,GLint j)FF_RED(glMapGrid1d,GLint n,GLdouble a,GLdouble b)FF_RED(glMapGrid1f,GLint n,GLfloat a,GLfloat b)
FF_RED(glMapGrid2d,GLint n,GLdouble a,GLdouble b,GLint m,GLdouble c,GLdouble d)FF_RED(glMapGrid2f,GLint n,GLfloat a,GLfloat b,GLint m,GLfloat c,GLfloat d)
GL(glGetMapdv,void,GLenum t,GLenum q,GLdouble*v){ /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *v); if (r132_n0 < 0 || !r132_snap_outz(&r132_s0, v, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 v = (__typeof__(v))r132_s0.host;
(void)t;(void)q;if(v)*v=0;RED1("glGetMapdv unimpl");}
GL(glGetMapfv,void,GLenum t,GLenum q,GLfloat *v){ /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *v); if (r132_n0 < 0 || !r132_snap_outz(&r132_s0, v, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 v = (__typeof__(v))r132_s0.host;
(void)t;(void)q;if(v)*v=0;RED1("glGetMapfv unimpl");}
GL(glGetMapiv,void,GLenum t,GLenum q,GLint*v){ /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *v); if (r132_n0 < 0 || !r132_snap_outz(&r132_s0, v, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 v = (__typeof__(v))r132_s0.host;
(void)t;(void)q;if(v)*v=0;RED1("glGetMapiv unimpl");}
/*r69:compat 4.5 a nulo(luz/material/fog/clip/texgen/combine/stipple/selección/logic);estado exacto,RED si no se aplica,nunca salto a 0.*/
static int fface(GLenum f){return f==GL_FRONT?0:f==GL_BACK?1:f==GL_FRONT_AND_BACK?2:-1;}
static void fput(float*d,int n,const double*v){for(int k=0;k<n;k++)d[k]=(float)v[k];}
static int ptab(GLenum p,GLenum base,const uint8_t*t,int m,int*off,int*n){if(p<base||p>=base+(GLenum)m)return 0;*off=t[2*(p-base)];*n=t[2*(p-base)+1];return 1;}
static void fgeti(const float*s,int n,int norm,GLint*v){if(v){GLint o[4];for(int k=0;k<n;k++){double x=norm?s[k]*2147483647.0:s[k];o[k]=(GLint)(nan_d(x)?0:x>2147483647.0?2147483647:x<-2147483647.0?-2147483647:x);   /* r198 (02-4) */}if(plat_mem_write((uint64_t)(uintptr_t)v,o,(size_t)n*4))gl_error(GL_INVALID_VALUE);}}   /* r132; r190 (02-4): un estado float NaN (luz/material/fog/texgen) llegaba al cast, UB */
static const uint8_t ltab[]={0,4,4,4,8,4,12,4,16,3,19,1,20,1,21,1,22,1,23,1};
static void lset(GLenum li,GLenum p,const double*v,int isint){
int o,n;if(li<0x4000||li>0x4007||!ptab(p,0x1200,ltab,10,&o,&n)){gl_error(GL_INVALID_ENUM);return;}
double x[4];for(int k=0;k<n;k++)x[k]=isint&&n>1?v[k]/2147483647.0:v[k];
if(p==0x1205&&!(x[0]>=0&&x[0]<=128)){gl_error(GL_INVALID_VALUE);return;}   /* r191 (02-7): NaN pasaba el rango */
if(p==0x1206&&!((x[0]>=0&&x[0]<=90)||x[0]==180)){gl_error(GL_INVALID_VALUE);return;}
if(p>=0x1207&&!(x[0]>=0)){gl_error(GL_INVALID_VALUE);return;}   /* r191 (02-7) */
fput(F.light[li-0x4000]+o,n,x);}
#define LS(name,T)GL(name,void,GLenum li,GLenum p,T v){double d=v;lset(li,p,&d,0);}
#define LV(name,T,isint)GL(name,void,GLenum li,GLenum p,const T*v){double d[4]={0,0,0,0};int o,n;r132_snap_t r132_s __attribute__((cleanup(r132_snap_done))) = {0}; if (!r132_snap_in(&r132_s, v, (v&&ptab(p,0x1200,ltab,10,&o,&n)?(size_t)n:0)*sizeof *v)) { gl_error(GL_INVALID_VALUE); return; } v = (__typeof__(v))r132_s.host; if(v&&ptab(p,0x1200,ltab,10,&o,&n))for(int k=0;k<n;k++)d[k]=v[k];lset(li,p,d,isint);}
LS(glLightf,GLfloat)LS(glLighti,GLint)LV(glLightfv,GLfloat,0)LV(glLightiv,GLint,1)
static void lget(GLenum li,GLenum p,void*v,int isint){int o,n;if(li<0x4000||li>0x4007||!ptab(p,0x1200,ltab,10,&o,&n)){gl_error(GL_INVALID_ENUM);return;}if(isint)fgeti(F.light[li-0x4000]+o,n,n>1,v);else if(v&&plat_mem_write((uint64_t)(uintptr_t)v,F.light[li-0x4000]+o,(size_t)n*4))gl_error(GL_INVALID_VALUE);}
GL(glGetLightfv,void,GLenum li,GLenum p,GLfloat*v){lget(li,p,v,0);}GL(glGetLightiv,void,GLenum li,GLenum p,GLint*v){lget(li,p,v,1);}
static const uint8_t lmt[]={4,1,5,1,0,4};
static void lmset(GLenum p,const double*v,int isint){int o,n;
if(p==0x81f8){if(v[0]!=0x81f9&&v[0]!=0x81fa){gl_error(GL_INVALID_ENUM);return;}F.lm[6]=(float)v[0];return;}
if(!ptab(p,0xb51,lmt,3,&o,&n)){gl_error(GL_INVALID_ENUM);return;}
double x[4];for(int k=0;k<n;k++)x[k]=isint&&n>1?v[k]/2147483647.0:v[k];
if(n==1)x[0]=x[0]!=0;fput(F.lm+o,n,x);}
#define LMS(name,T)GL(name,void,GLenum p,T v){double d=v;lmset(p,&d,0);}
#define LMV(name,T,isint)GL(name,void,GLenum p,const T*v){double d[4]={0,0,0,0};int o,n;r132_snap_t r132_s __attribute__((cleanup(r132_snap_done))) = {0}; if (!r132_snap_in(&r132_s, v, (ptab(p,0xb51,lmt,3,&o,&n)?(size_t)n:1)*sizeof *v)) { gl_error(GL_INVALID_VALUE); return; } v = (__typeof__(v))r132_s.host; if(v&&ptab(p,0xb51,lmt,3,&o,&n))for(int k=0;k<n;k++)d[k]=v[k];else if(v)d[0]=v[0];lmset(p,d,isint);}
LMS(glLightModelf,GLfloat)LMS(glLightModeli,GLint)LMV(glLightModelfv,GLfloat,0)LMV(glLightModeliv,GLint,1)
GL(glColorMaterial,void,GLenum face,GLenum mode){if(fface(face)<0||mode<0x1200||(mode>0x1202&&mode!=0x1600&&mode!=0x1602)){gl_error(GL_INVALID_ENUM);return;}F.cm[0]=(int)face;F.cm[1]=(int)mode;}
static int mpn(GLenum p,int*o,int*n){switch(p){case 0x1200:*o=0;*n=4;return 1;case 0x1201:*o=4;*n=4;return 1;case 0x1202:*o=8;*n=4;return 1;
case 0x1600:*o=12;*n=4;return 1;case 0x1601:*o=16;*n=1;return 1;case 0x1602:*o=-1;*n=4;return 1;case 0x1603:*o=17;*n=3;return 1;}return 0;}
static void mset(GLenum face,GLenum p,const double*v,int isint){
int f=fface(face),o,n;if(f<0||!mpn(p,&o,&n)){gl_error(GL_INVALID_ENUM);return;}
double x[4];for(int k=0;k<n;k++)x[k]=isint&&n>1&&p!=0x1603?v[k]/2147483647.0:v[k];
if(p==0x1601&&!(x[0]>=0&&x[0]<=128)){gl_error(GL_INVALID_VALUE);return;}   /* r191 (02-7) */
for(int i=0;i<2;i++)if(f==2||f==i){if(o<0){fput(F.mat[i],4,x);fput(F.mat[i]+4,4,x);}else  fput(F.mat[i]+o,n,x);}}
#define MS(name,T)GL(name,void,GLenum face,GLenum p,T v){double d=v;mset(face,p,&d,0);}
#define MV(name,T,isint)GL(name,void,GLenum face,GLenum p,const T*v){double d[4]={0,0,0,0};int o,n;r132_snap_t r132_s __attribute__((cleanup(r132_snap_done))) = {0}; if (!r132_snap_in(&r132_s, v, (mpn(p,&o,&n)?(size_t)n:0)*sizeof *v)) { gl_error(GL_INVALID_VALUE); return; } v = (__typeof__(v))r132_s.host; if(v&&mpn(p,&o,&n))for(int k=0;k<n;k++)d[k]=v[k];mset(face,p,d,isint);}
MS(glMaterialf,GLfloat)MS(glMateriali,GLint)MV(glMaterialfv,GLfloat,0)MV(glMaterialiv,GLint,1)
static void mget(GLenum face,GLenum p,void*v,int isint){int f=fface(face),o,n;if(f<0||f==2||!mpn(p,&o,&n)||o<0){gl_error(GL_INVALID_ENUM);return;}if(isint)fgeti(F.mat[f]+o,n,n>1&&p!=0x1603,v);else if(v&&plat_mem_write((uint64_t)(uintptr_t)v,F.mat[f]+o,(size_t)n*4))gl_error(GL_INVALID_VALUE);}
GL(glGetMaterialfv,void,GLenum face,GLenum p,GLfloat*v){mget(face,p,v,0);}GL(glGetMaterialiv,void,GLenum face,GLenum p,GLint*v){mget(face,p,v,1);}
static const uint8_t ftab[]={8,1,1,1,2,1,3,1,0,1,4,4};
static void fset(GLenum p,const double*v,int isint){int o,n;
if(p==0x8450){if(v[0]!=0x8451&&v[0]!=0x8452){gl_error(GL_INVALID_ENUM);return;}F.fog[9]=(float)v[0];return;}
if(!ptab(p,0xb61,ftab,6,&o,&n)){gl_error(GL_INVALID_ENUM);return;}
double x[4];for(int k=0;k<n;k++)x[k]=isint&&n>1?v[k]/2147483647.0:v[k];
if(p==0xb65&&x[0]!=0x800&&x[0]!=0x801&&x[0]!=0x2601){gl_error(GL_INVALID_ENUM);return;}
if(p==0xb62&&!(x[0]>=0)){gl_error(GL_INVALID_VALUE);return;}   /* r191 (02-7) */
fput(F.fog+o,n,x);if(F.caps&2)RED1("fog stored,not applied");}
#define FS(name,T)GL(name,void,GLenum p,T v){double d=v;fset(p,&d,0);}
#define FV(name,T,isint)GL(name,void,GLenum p,const T*v){double d[4]={0,0,0,0};int o,n;r132_snap_t r132_s __attribute__((cleanup(r132_snap_done))) = {0}; if (!r132_snap_in(&r132_s, v, (ptab(p,0xb61,ftab,6,&o,&n)?(size_t)n:1)*sizeof *v)) { gl_error(GL_INVALID_VALUE); return; } v = (__typeof__(v))r132_s.host; if(v&&ptab(p,0xb61,ftab,6,&o,&n))for(int k=0;k<n;k++)d[k]=v[k];else if(v)d[0]=v[0];fset(p,d,isint);}
FS(glFogf,GLfloat)FS(glFogi,GLint)FV(glFogfv,GLfloat,0)FV(glFogiv,GLint,1)
GL(glClipPlane,void,GLenum pl,const GLdouble*eq){ /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(4*sizeof *eq); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, eq, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 eq = (__typeof__(eq))r132_s0.host;
if(pl<0x3000||pl>0x3007||!eq){gl_error(GL_INVALID_ENUM);return;}
double a[4][8];float*m=F.modelview.m[F.modelview.top];
for(int i=0;i<4;i++)for(int j=0;j<4;j++){a[i][j]=m[j*4+i];a[i][4+j]=i==j;}
for(int c=0;c<4;c++){int piv=c;for(int r=c;r<4;r++)if(fabs(a[r][c])>fabs(a[piv][c]))piv=r;
if(fabs(a[piv][c])<1e-12){memcpy(F.clip[pl-0x3000],eq,32);return;}
if(piv!=c)for(int j=0;j<8;j++){double t=a[c][j];a[c][j]=a[piv][j];a[piv][j]=t;}
double d=a[c][c];for(int j=0;j<8;j++)a[c][j]/=d;
for(int r=0;r<4;r++)if(r!=c){double f=a[r][c];for(int j=0;j<8;j++)a[r][j]-=f*a[c][j];}}
for(int j=0;j<4;j++){double s=0;for(int i=0;i<4;i++)s+=eq[i]*a[i][4+j];F.clip[pl-0x3000][j]=s;}}
GL(glGetClipPlane,void,GLenum pl,GLdouble*eq){ /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(4*sizeof *eq); if (r132_n0 < 0 || !r132_snap_outz(&r132_s0, eq, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 eq = (__typeof__(eq))r132_s0.host;
if(pl<0x3000||pl>0x3007){gl_error(GL_INVALID_ENUM);return;}if(eq)memcpy(eq,F.clip[pl-0x3000],32);}
static const uint8_t tgt[]={0,1,1,4,5,4};
static void tgset(GLenum coord,GLenum p,const double*v,int vec){
int o,n;if(coord<0x2000||coord>0x2003||!ptab(p,0x2500,tgt,3,&o,&n)||(n>1&&!vec)){gl_error(GL_INVALID_ENUM);return;}
if(S.unit>=FF_UNITS){RED1("glTexGen on texture unit%d",S.unit);return;}
if(p==0x2500&&v[0]!=0x2400&&v[0]!=0x2401&&v[0]!=0x2402&&v[0]!=0x8511&&v[0]!=0x8512){gl_error(GL_INVALID_ENUM);return;}
fput(F.tgen[S.unit][coord-0x2000]+o,n,v);if(F.caps>>11&15)RED1("texture coordinate generation stored,not applied");}
#define TGS(name,T)GL(name,void,GLenum c,GLenum p,T v){double d=v;tgset(c,p,&d,0);}
#define TGV(name,T)GL(name,void,GLenum c,GLenum p,const T*v){double d[4]={0,0,0,0};int o,n;r132_snap_t r132_s __attribute__((cleanup(r132_snap_done))) = {0}; if (!r132_snap_in(&r132_s, v, (ptab(p,0x2500,tgt,3,&o,&n)?(size_t)n:0)*sizeof *v)) { gl_error(GL_INVALID_VALUE); return; } v = (__typeof__(v))r132_s.host; if(v&&ptab(p,0x2500,tgt,3,&o,&n))for(int k=0;k<n;k++)d[k]=v[k];tgset(c,p,d,1);}
TGS(glTexGenf,GLfloat)TGS(glTexGeni,GLint)TGV(glTexGenfv,GLfloat)TGV(glTexGeniv,GLint)
static void tgget(GLenum c,GLenum p,void*v,int isint){int o,n;if(c<0x2000||c>0x2003||!ptab(p,0x2500,tgt,3,&o,&n)||S.unit>=FF_UNITS){gl_error(GL_INVALID_ENUM);return;}if(isint)fgeti(F.tgen[S.unit][c-0x2000]+o,n,0,v);else if(v&&plat_mem_write((uint64_t)(uintptr_t)v,F.tgen[S.unit][c-0x2000]+o,(size_t)n*4))gl_error(GL_INVALID_VALUE);}
GL(glGetTexGenfv,void,GLenum c,GLenum p,GLfloat*v){tgget(c,p,v,0);}GL(glGetTexGeniv,void,GLenum c,GLenum p,GLint*v){tgget(c,p,v,1);}
static void eget(GLenum t,GLenum p,void*v,int isint){if(t!=GL_TEXTURE_ENV||S.unit>=FF_UNITS||!v){gl_error(GL_INVALID_ENUM);return;}
float x[4];int n=1;if(p==GL_TEXTURE_ENV_MODE)x[0]=(float)F.env[S.unit];else if(p==GL_TEXTURE_ENV_COLOR){memcpy(x,F.envc[S.unit],16);n=4;}
else{int o=envx_off(p);if(o<0){gl_error(GL_INVALID_ENUM);return;}x[0]=o<14?(float)F.envx[S.unit][o]:F.envx[S.unit][o]/1024.0f;}
if(isint)fgeti(x,n,p==GL_TEXTURE_ENV_COLOR,v);else if(plat_mem_write((uint64_t)(uintptr_t)v,x,(size_t)n*4))gl_error(GL_INVALID_VALUE);}
GL(glGetTexEnvfv,void,GLenum t,GLenum p,GLfloat*v){eget(t,p,v,0);}GL(glGetTexEnviv,void,GLenum t,GLenum p,GLint*v){eget(t,p,v,1);}
GL(glLineStipple,void,GLint f,uint16_t pat){F.stip[0]=f<1?1:f>256?256:f;F.stip[1]=pat;if(F.caps>>15&1)RED1("line stipple stored,not applied");}
GL(glPolygonStipple,void,const uint8_t*m){ /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(128*sizeof *m); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, m, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 m = (__typeof__(m))r132_s0.host;
if(m)memcpy(F.pstip,m,128);if(F.caps>>16&1)RED1("polygon stipple stored,not applied");}
GL(glGetPolygonStipple,void,uint8_t*m){ /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(128*sizeof *m); if (r132_n0 < 0 || !r132_snap_outz(&r132_s0, m, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 m = (__typeof__(m))r132_s0.host;
if(m)memcpy(m,F.pstip,128);}
GL(glLogicOp,void,GLenum op){if(op<0x1500||op>0x150f){gl_error(GL_INVALID_ENUM);return;}F.logic=(int)op;if(op!=0x1503&&(F.caps>>17&1))RED1("logic op stored,not applied");}
GL(glPixelZoom,void,GLfloat x,GLfloat y){F.zoom[0]=x;F.zoom[1]=y;if(x!=1||y!=1)RED1("pixel zoom stored,not applied");}
GL(glSelectBuffer,void,GLsizei n,GLuint*b){if(n<0){gl_error(GL_INVALID_VALUE);return;}F.sel=b;F.sel_n=n;}
GL(glFeedbackBuffer,void,GLsizei n,GLenum t,GLfloat*b){if(n<0){gl_error(GL_INVALID_VALUE);return;}if(t<0x600||t>0x604){gl_error(GL_INVALID_ENUM);return;}F.fb=b;F.fb_n=n;F.fb_type=(int)t;}
GL(glRenderMode,GLint,GLenum m){if(m<0x1c00||m>0x1c02){gl_error(GL_INVALID_ENUM);return 0;}
F.rmode=(int)m;if(m!=0x1c00)RED1("selection/feedback:draws still render,no hits recorded");return 0;}
GL(glInitNames,void,void){if(F.rmode!=0x1c02)gl_error(GL_INVALID_OPERATION);else F.nname=0;}
GL(glPushName,void,GLuint n){if(F.rmode!=0x1c02){gl_error(GL_INVALID_OPERATION);return;}if(F.nname>=64){gl_error(0x503);return;}F.names[F.nname++]=(int)n;}
GL(glPopName,void,void){if(F.rmode!=0x1c02){gl_error(GL_INVALID_OPERATION);return;}if(!F.nname){gl_error(0x504);return;}F.nname--;}
GL(glLoadName,void,GLuint n){if(F.rmode!=0x1c02||!F.nname){gl_error(GL_INVALID_OPERATION);return;}F.names[F.nname-1]=(int)n;}
GL(glPassThrough,void,GLfloat t){(void)t;}
/*r69end*/
// ---------- Textures ----------
GL(glGenTextures, void, GLsizei n, GLuint *out) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(r132_bytes(n,sizeof *out,1<<20)); if (r132_n0 < 0 || !r132_snap_outz(&r132_s0, out, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 out = (__typeof__(out))r132_s0.host;
 if (!GEN_OK(n,out)) return; for (GLsizei i = 0; i < n; i++) out[i] = tex_new(); }
GL(glIsTexture, uint32_t, GLuint t) { tex_t *x = tex_of(t); return x && x->target != 0; }
GL(glCreateTextures, void, GLenum target, GLsizei n, GLuint *out) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(r132_bytes(n,sizeof *out,1<<20)); if (r132_n0 < 0 || !r132_snap_outz(&r132_s0, out, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 out = (__typeof__(out))r132_s0.host;

    int supported = target == GL_TEXTURE_2D || target == GL_TEXTURE_CUBE_MAP || target == GL_TEXTURE_3D || target == GL_TEXTURE_2D_ARRAY || target == GL_TEXTURE_BUFFER;
    int unimpl = target == 0x0de0 /* 1D */ || target == 0x8c18 /* 1D_ARRAY */ || target == 0x84f5 /* RECTANGLE */ ||
                 target == 0x9009 /* CUBE_MAP_ARRAY */ || target == 0x9100 /* 2D_MULTISAMPLE */ || target == 0x9102 /* 2D_MULTISAMPLE_ARRAY */;
    if (!supported && !unimpl) { gl_error(GL_INVALID_ENUM); return; }
    if (!GEN_OK(n,out)) return;
    if (unimpl) { RED1("glCreateTextures target %#x not implemented", target); return; }
    for (GLsizei i = 0; i < n; i++) {
        out[i] = tex_new();
        if (out[i]) tex_init_params(tex_of(out[i]), target);
    }
}
GLB(glDeleteTextures, void, GLsizei n, const GLuint *t) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(r132_bytes(n,sizeof *t,1<<20)); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, t, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 t = (__typeof__(t))r132_s0.host;

    if (!DEL_OK(n,t)) return;
    // OpenGL §5.1.2–3 / §9.2.3: unbind from current context's texture units and detach from currently bound draw/read FBOs;
    // other shared contexts and unbound FBOs retain the texture until replaced or destroyed.
    for (GLsizei i = 0; i < n; i++) {
        tex_t *x = tex_of(t[i]); if (!x) continue;
        g_texs[t[i]] = NULL; name_release(NAME_TAB(g_texs, g_ntexs, g_captexs), t[i]);
        for (int u = 0; u < NUNITS; u++) {
            if (S.units[u].t2d.obj == x) tex_bind_set(&S.units[u].t2d, 0, NULL);
            if (S.units[u].tcube.obj == x) tex_bind_set(&S.units[u].tcube, 0, NULL);
            if (S.units[u].t3d.obj == x) tex_bind_set(&S.units[u].t3d, 0, NULL);
            if (S.units[u].t2da.obj == x) tex_bind_set(&S.units[u].t2da, 0, NULL);
            if (S.units[u].tbuf.obj == x) tex_bind_set(&S.units[u].tbuf, 0, NULL);
        }
        if (S.fb) fb_detach_obj(S.fb, 1, x);
        if (S.read_fb && S.read_fb != S.fb) fb_detach_obj(S.read_fb, 1, x);
        tex_release(x);
    }
}
GL(glActiveTexture, void, GLenum u) { if (u >= GL_TEXTURE0 && u < GL_TEXTURE0 + NUNITS) S.unit = u - GL_TEXTURE0; else gl_error(GL_INVALID_ENUM); }   /*r70*/
GL(glBindTexture, void, GLenum target, GLuint t) {
    tex_bind_t *slot = target == GL_TEXTURE_2D || target == GL_TEXTURE_CUBE_MAP || target == GL_TEXTURE_3D || target == GL_TEXTURE_2D_ARRAY || target == GL_TEXTURE_BUFFER ? unit_slot(S.unit, target) : NULL;
    if (!slot) { gl_error(GL_INVALID_ENUM); RED1("texture target %#x not implemented", target); return; }   /* r70 */
    tex_t *x = tex_of(t);
    if (t && !x) {   // a name glGenTextures never gave: GL makes the texture on its first bind
        if (t > 1u << 20) { RED1("glBindTexture of name %u", t); return; }
        x = tex_at(t);
        if (!x) return;   /* r254 (03-3): no nacio (OOM/tope, error ya puesto) y se ligaba el nombre sin objeto, pisando el binding anterior */
    }
    if (x && !x->target) tex_init_params(x, target);
    else if (x && x->target != target) { gl_error(GL_INVALID_OPERATION); return; }   /*r70*/
    tex_bind_set(slot, t, x);
}
// OpenGL 4.4 multi-bind: bind textures[0..count-1] to units first..first+count-1 by each texture's own target; NULL or 0 unbinds every target on that unit
GL(glBindTextures, void, GLuint first, GLsizei count, const GLuint *textures) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(r132_bytes(count,sizeof *textures,1<<20)); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, textures, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 textures = (__typeof__(textures))r132_s0.host;

    if (count < 0) { gl_error(GL_INVALID_VALUE); return; }
    if (!RANGE_OK(first, count, NUNITS, GL_INVALID_OPERATION)) return;   /*r72: count=0,first=NUNITS es valido*/
    for (GLsizei i = 0; i < count; i++) {
        GLuint u = first + (GLuint)i, name = textures ? textures[i] : 0;
        if (!name) {
            tex_bind_set(&S.units[u].t2d, 0, NULL); tex_bind_set(&S.units[u].tcube, 0, NULL);
            tex_bind_set(&S.units[u].t3d, 0, NULL); tex_bind_set(&S.units[u].t2da, 0, NULL);
            tex_bind_set(&S.units[u].tbuf, 0, NULL);
            continue;
        }
        tex_t *x = tex_of(name);
        if (!x || !x->target) { gl_error(GL_INVALID_OPERATION); continue; }
        tex_bind_t *slot = unit_slot((int)u, x->target);
        if (!slot) { RED1("glBindTextures: texture target %#x not implemented", x->target); continue; }
        tex_bind_set(slot, name, x);
    }
}
static void tex_buffer_set(tex_t *t, GLenum internal_format, GLuint name, GLintptr off, GLsizeiptr size) {
    buf_t *b = buf_of(name);
    if (!t || (name && !b) || off < 0 || size < 0) { gl_error(GL_INVALID_OPERATION); return; }
    /* r197 (02-2): offset/tamano fuera del buffer se guardaban
     * y texture_buffer servia el placeholder negro en silencio
     * (size 0 de Range, que GL rechaza, valia como «todo el
     * buffer»); GL manda INVALID_VALUE y conservar la fijacion.
     * size 0 aqui es el centinela de glTexBuffer (sin Range). */
    if (b && ((uint64_t)off > b->size || (uint64_t)size > b->size - (uint64_t)off)) { gl_error(GL_INVALID_VALUE); return; }
    int f;
    /* r196 (02-9): solo tres formatos de texture buffer se
     * servian y el resto valido (R8, RGBA8, RGBA16F, enteros
     * que la tabla de formatos ya tiene) salia INVALID_ENUM
     * con la fijacion anterior viva. Los que g_fmt ya
     * representa se mapean; sin representacion, INVALID_ENUM. */
    switch (internal_format) {
        case GL_R8: f = F_R8; break;
        case GL_RG8: f = F_RG8; break;
        case GL_RGBA8: f = F_RGBA8; break;
        case GL_RG16: f = F_RG16; break;
        case GL_RGBA16: f = F_RGBA16; break;
        case GL_R16F: f = F_R16F; break;
        case GL_RG16F: f = F_RG16F; break;
        case GL_R32F: f = F_R32F; break;
        case GL_RG32F: f = F_RG32F; break;
        case GL_RGBA16F: f = F_RGBA16F; break;
        case GL_RGBA32F: f = F_RGBA32F; break;
        case GL_RGB10_A2: f = F_RGB10A2; break;
        case GL_R11F_G11F_B10F: f = F_RG11B10F; break;
        case GL_R16UI: f = F_R16UI; break;
        case GL_RG32UI: f = F_RG32UI; break;
        case GL_RGBA32UI: f = F_RGBA32UI; break;
        default: gl_error(GL_INVALID_ENUM); return;
    }
    texture_buffer_attach(t, b); t->fmt = f; t->ifmt = (GLint)internal_format; t->buf_off = (uint64_t)off; t->buf_size = (uint64_t)size; t->tex = nil;
}
GL(glTexBuffer, void, GLenum target, GLenum internal_format, GLuint name) {
    if (target != GL_TEXTURE_BUFFER) { gl_error(GL_INVALID_ENUM); return; }
    tex_buffer_set(bound_tex(target), internal_format, name, 0, 0);
}
GL(glTextureBuffer, void, GLuint texture, GLenum internal_format, GLuint buffer) {
    tex_t *t = tex_of(texture);
    if (!t || t->target != GL_TEXTURE_BUFFER) { gl_error(GL_INVALID_OPERATION); return; }
    tex_buffer_set(t, internal_format, buffer, 0, 0);
}
/* r64: glTexBufferRange (core 4.3) y glTextureBufferRange (DSA 4.5) no existían; la vista Metal lleva el offset. */
GL(glTexBufferRange, void, GLenum target, GLenum internal_format, GLuint name, GLintptr off, GLsizeiptr size) {
    if (target != GL_TEXTURE_BUFFER) { gl_error(GL_INVALID_ENUM); return; }
    if (off < 0 || size <= 0 || off % 256) { gl_error(GL_INVALID_VALUE); return; }   /*r73; r197 (02-2): size 0 en Range no es «todo el buffer»*/
    tex_buffer_set(bound_tex(target), internal_format, name, off, size);
}
GL(glTextureBufferRange, void, GLuint texture, GLenum internal_format, GLuint buffer, GLintptr off, GLsizeiptr size) {
    tex_t *t = tex_of(texture);
    if (!t || t->target != GL_TEXTURE_BUFFER) { gl_error(GL_INVALID_OPERATION); return; }
    if (off < 0 || size <= 0 || off % 256) { gl_error(GL_INVALID_VALUE); return; }   /*r73; r197 (02-2): size 0 en Range no es «todo el buffer»*/
    tex_buffer_set(t, internal_format, buffer, off, size);
}
// A sampling parameter (samp_p) from glTexParameter* or glSamplerParameter*; v: the value as floats (four for the border colour). 0 for a parameter that is not one of them
static int samp_param(samp_p *s, GLenum p, const float *v) {
    float f = v[0]; GLint i = glint_f(f);   /* r189 (02-4): el cast iba antes de validar el parametro */
    /*r71: valores invalidos se guardaban y llegaban al sampler Metal/getter*/
    if ((p == GL_TEXTURE_MIN_FILTER && !(i == GL_NEAREST || i == GL_LINEAR || (i >= 0x2700 && i <= 0x2703))) ||
        (p == GL_TEXTURE_MAG_FILTER && i != GL_NEAREST && i != GL_LINEAR) ||
        ((p == GL_TEXTURE_WRAP_S || p == GL_TEXTURE_WRAP_T || p == GL_TEXTURE_WRAP_R) &&
         !(i == GL_REPEAT || i == GL_CLAMP || i == GL_CLAMP_TO_EDGE || i == 0x812d || i == 0x8742 || i == 0x8743 || i == GL_MIRRORED_REPEAT)) ||   /* r194 (02-3); r195 (02-9): GL_CLAMP legacy lo servia wrap_of pero el setter lo rechazaba */
        (p == GL_TEXTURE_COMPARE_MODE && i != 0 && i != 0x884e)) { gl_error_at(GL_INVALID_ENUM, "glTexParameter"); return 1; }
    if (p == GL_TEXTURE_MAX_ANISOTROPY && !(f >= 1)) { gl_error_at(GL_INVALID_VALUE, "glTexParameter"); return 1; }   /*r71*/
    switch (p) {
        case GL_TEXTURE_MIN_FILTER: s->minf = i; return 1; case GL_TEXTURE_MAG_FILTER: s->magf = i; return 1;
        case GL_TEXTURE_WRAP_S: s->ws = i; return 1; case GL_TEXTURE_WRAP_T: s->wt = i; return 1; case GL_TEXTURE_WRAP_R: s->wr = i; return 1;
        case GL_TEXTURE_MAX_ANISOTROPY: s->aniso = fminf(f, 16); return 1;   /* r189 (02-8): infinito quedaba guardado y el getter lo devolvia pese a anunciar maximo 16; la clave de cache distinguia inf de 16 con el mismo descriptor */
        case GL_TEXTURE_COMPARE_MODE: s->cmode = i != 0; return 1;   // COMPARE_REF_TO_TEXTURE or NONE
        case GL_TEXTURE_COMPARE_FUNC:   /* r57: unchecked, cfunc-GL_NEVER reached MTLSamplerDescriptor raw (glDepthFunc/glStencilFunc already guard the same range) */
            if (i < GL_NEVER || i > GL_NEVER + 7) { gl_error_at(GL_INVALID_ENUM, "glTexParameter"); return 1; }
            s->cfunc = i; return 1;
        case GL_TEXTURE_LOD_BIAS: s->lodbias = fmaxf(-15, fminf(15, nan_f(f, 0))); return 1;   /* r189 (02-8): NaN salia como +15 en la clave del sampler; r192 (02-8): infinito/100 quedaba guardado y el getter pasaba del maximo anunciado (15), con claves de cache distintas para el mismo descriptor */   // LÖVE sets −(mipmap sharpness), 0 by default; DOOM 3 0.5 on some images
        case GL_TEXTURE_MIN_LOD: s->minlod = nan_f(f, 0); return 1; case GL_TEXTURE_MAX_LOD: s->maxlod = nan_f(f, INFINITY); return 1;   /* r189 (02-8): NaN en min/max lod salia como el nivel maximo */
        case GL_TEXTURE_BORDER_COLOR: for (int c = 0; c < 4; c++) s->border[c] = nan_f(v[c], 0); return 1;   /* r190 (02-10): borde NaN guardado y devuelto por el getter, como el lod de r189 (02-8); el infinito se conserva */
    }
    return 0;
}
static int swz_ok(GLint s) { return s == GL_RED || s == GL_GREEN || s == GL_BLUE || s == GL_ALPHA || s == 0 || s == 1; }   /*r73*/
static void tex_set_swz(tex_t *t, int c, GLint s) {   // fixed once the texture is made (tex_make)
    /* r197 (02-1): el RED decia «ignored» pero se asignaba
     * igual: el getter devolvia el swizzle nuevo y la textura
     * Metal ya hecha seguia muestreando con el viejo. */
    if (t->made && t->swz[c] != s) { RED1("texture swizzle changed after the texture was made: ignored"); return; }
    t->swz[c] = s;
}
// glTexParameter* / glTextureParameter*: v as floats, from an integer or a float call alike (GL converts between them the same way)
/* r251 (03-3): la llamada entera pasaba por float y un
 * MAX_LEVEL de 16777217 se guardaba 16777216 (2^24+1 no cabe
 * en float); iv lleva el entero exacto cuando la llamada lo
 * es. Los parametros float de samp_param siguen con v: ahi
 * convertir el entero a float es lo que GL manda. */
static void tex_param_obj(tex_t *t, GLenum p, const float *v, const GLint *iv) {
    if (!t) return;
    GLint i = iv ? *iv : glint_f(v[0]);   /* r189 (02-4) */
    if (samp_param(&t->sp, p, v)) { t->smp_dirty = 1; return; }
    switch (p) {
        case GL_TEXTURE_MAX_LEVEL: if (i < 0) { gl_error(GL_INVALID_VALUE); break; } t->maxlv = i; t->smp_dirty = 1; break;   /*r71*/
        case 0x813c: if (i < 0) gl_error(GL_INVALID_VALUE); else if (i > 0) RED1("glTexParameter(GL_TEXTURE_BASE_LEVEL=%d) not implemented: level 0 is the base", i); break;   /*r73; r193 (02-2): >0 se ignoraba y el getter decia 0 en silencio */
        case GL_GENERATE_MIPMAP: t->gen_mip = i != 0; break;
        case GL_TEXTURE_SWIZZLE_R: case GL_TEXTURE_SWIZZLE_R + 1: case GL_TEXTURE_SWIZZLE_R + 2: case GL_TEXTURE_SWIZZLE_A:
            if (!swz_ok(i)) { gl_error(GL_INVALID_ENUM); break; }   /*r71*/
            tex_set_swz(t, p - GL_TEXTURE_SWIZZLE_R, i); break;
        default: if (p != 0x884b && p != 0x8a48 && p != 0x912f && p != 0x82df) gl_error(GL_INVALID_ENUM); RED1("glTexParameter(%#x) not implemented", p); break;   /*r71: depth-mode/srgb-decode/immutable validos no impl.*/
    }
}
static void tex_param_fv_obj(tex_t *t, GLenum p, const GLfloat *v) {
    if (!t) return;
    if (p == GL_TEXTURE_SWIZZLE_RGBA) { for (int c = 0; c < 4; c++) if (!(v[c] >= 0 && v[c] <= 0x1908) || !swz_ok((GLint)v[c])) { gl_error(GL_INVALID_ENUM); return; } for (int c = 0; c < 4; c++) tex_set_swz(t, c, (GLint)v[c]); return; }   /*r73*/
    float f[4] = {v[0]}; if (p == GL_TEXTURE_BORDER_COLOR) memcpy(f, v, sizeof f); tex_param_obj(t, p, f, NULL);
}
GL(glTexParameteri, void, GLenum target, GLenum p, GLint v) { float f[4] = {(float)v}; tex_param_obj(bound_tex(target), p, f, &v); }   /* r251 (03-3) */
GL(glTexParameterf, void, GLenum target, GLenum p, GLfloat v) { float f[4] = {v}; tex_param_obj(bound_tex(target), p, f, NULL); }
GL(glTexParameterfv, void, GLenum target, GLenum p, const GLfloat *v) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)((p==GL_TEXTURE_BORDER_COLOR||p==GL_TEXTURE_SWIZZLE_RGBA?4:1)*sizeof *v); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, v, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 v = (__typeof__(v))r132_s0.host;
 if (!v) { gl_error(GL_INVALID_VALUE); return; } tex_param_fv_obj(bound_tex(target), p, v); }   /*r71*/
GL(glTexParameteriv, void, GLenum target, GLenum p, const GLint *v) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)((p==GL_TEXTURE_BORDER_COLOR||p==GL_TEXTURE_SWIZZLE_RGBA?4:1)*sizeof *v); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, v, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 v = (__typeof__(v))r132_s0.host;
 if (!v) { gl_error(GL_INVALID_VALUE); return; }   /*r71*/
    if (p == GL_TEXTURE_SWIZZLE_RGBA) { tex_t *t = bound_tex(target); for (int c = 0; c < 4; c++) if (!swz_ok(v[c])) { gl_error(GL_INVALID_ENUM); return; } if (t) for (int c = 0; c < 4; c++) tex_set_swz(t, c, v[c]); return; }   /*r73*/
    float f[4] = {(float)v[0]};
    if (p == GL_TEXTURE_BORDER_COLOR) for (int c = 0; c < 4; c++) f[c] = (float)((double)v[c] / 2147483647.0);
    tex_param_obj(bound_tex(target), p, f, v);   /* r251 (03-3) */
}
GL(glTextureParameteri, void, GLuint name, GLenum p, GLint v) {
    tex_t *t = tex_of(name);
    if (!t || !t->target || t->target == GL_TEXTURE_BUFFER) { gl_error(GL_INVALID_OPERATION); return; }
    float f[4] = {(float)v}; tex_param_obj(t, p, f, &v);   /* r251 (03-3) */
}
GL(glTextureParameterf, void, GLuint name, GLenum p, GLfloat v) {
    tex_t *t = tex_of(name);
    if (!t || !t->target || t->target == GL_TEXTURE_BUFFER) { gl_error(GL_INVALID_OPERATION); return; }
    float f[4] = {v}; tex_param_obj(t, p, f, NULL);
}
GL(glTextureParameterfv, void, GLuint name, GLenum p, const GLfloat *v) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)((p==GL_TEXTURE_BORDER_COLOR||p==GL_TEXTURE_SWIZZLE_RGBA?4:1)*sizeof *v); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, v, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 v = (__typeof__(v))r132_s0.host;

    tex_t *t = tex_of(name);
    if (!t || !t->target || t->target == GL_TEXTURE_BUFFER) { gl_error(GL_INVALID_OPERATION); return; }
    if (!OUT_OK(v)) return;   /*r73*/
    tex_param_fv_obj(t, p, v);
}

// ---------- Sampler objects ----------
GL(glGenSamplers, void, GLsizei n, GLuint *out) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(r132_bytes(n,sizeof *out,1<<20)); if (r132_n0 < 0 || !r132_snap_outz(&r132_s0, out, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 out = (__typeof__(out))r132_s0.host;

    if (!GEN_OK(n,out)) return;
    for (GLsizei i = 0; i < n; i++) out[i] = so_new();
}
GL(glCreateSamplers, void, GLsizei n, GLuint *out) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(r132_bytes(n,sizeof *out,1<<20)); if (r132_n0 < 0 || !r132_snap_outz(&r132_s0, out, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 out = (__typeof__(out))r132_s0.host;
 if (!GEN_OK(n,out)) return; for (GLsizei i = 0; i < n; i++) out[i] = so_new(); }   /* r64 */
GL(glDeleteSamplers, void, GLsizei n, const GLuint *s) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(r132_bytes(n,sizeof *s,1<<20)); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, s, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 s = (__typeof__(s))r132_s0.host;
   // OpenGL §5.1.2–3: unbind from current context; other shared contexts retain the sampler until unbound
    if (!DEL_OK(n,s)) return;
    for (GLsizei i = 0; i < n; i++) {
        so_t *x = so_of(s[i]); if (!x) continue;
        g_sos[s[i]] = NULL; name_release(NAME_TAB(g_sos, g_nsos, g_capsos), s[i]);
        for (int u = 0; u < NUNITS; u++)
            if (S.units[u].samp.obj == x) so_bind_set(&S.units[u].samp, 0, NULL);
        so_release(x);
    }
}
GL(glIsSampler, uint32_t, GLuint s) { return so_of(s) != NULL; }
GL(glBindSampler, void, GLuint unit, GLuint s) {
    if (unit >= NUNITS) { gl_error(GL_INVALID_VALUE); RED1("glBindSampler on unit %u: the layer has %d", unit, NUNITS); return; }   /* r70 */
    so_t *o = so_of(s);
    if (s && !o) { gl_error(GL_INVALID_OPERATION); RED1("glBindSampler of sampler %u, which glGenSamplers did not give", s); return; }
    so_bind_set(&S.units[unit].samp, s, o);
}
GL(glBindSamplers, void, GLuint first, GLsizei n, const GLuint *samplers) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(r132_bytes(n,sizeof *samplers,1<<20)); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, samplers, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 samplers = (__typeof__(samplers))r132_s0.host;

    if (n < 0) { gl_error(GL_INVALID_VALUE); return; }
    if (!RANGE_OK(first, n, NUNITS, GL_INVALID_OPERATION)) return;   /*r72*/
    for (GLsizei i = 0; i < n; i++) h_glBindSampler(first + (GLuint)i, samplers ? samplers[i] : 0);
}
static void so_param(GLuint s, GLenum p, const float *v) {
    so_t *o = so_of(s);
    if (!o) { gl_error(GL_INVALID_OPERATION); RED1("glSamplerParameter on sampler %u, which glGenSamplers did not give", s); return; }   /*r71*/
    if (!samp_param(&o->sp, p, v)) { gl_error(GL_INVALID_ENUM); RED1("glSamplerParameter(%#x) not implemented", p); }   /*r71*/
}
GL(glSamplerParameteri, void, GLuint s, GLenum p, GLint v) { float f[4] = {(float)v}; so_param(s, p, f); }
GL(glSamplerParameterf, void, GLuint s, GLenum p, GLfloat v) { float f[4] = {v}; so_param(s, p, f); }
GL(glSamplerParameterfv, void, GLuint s, GLenum p, const GLfloat *v) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)((p==GL_TEXTURE_BORDER_COLOR||p==GL_TEXTURE_SWIZZLE_RGBA?4:1)*sizeof *v); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, v, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 v = (__typeof__(v))r132_s0.host;
 if (!v) { gl_error(GL_INVALID_VALUE); return; } float f[4] = {v[0]};   /*r71*/ if (p == GL_TEXTURE_BORDER_COLOR) memcpy(f, v, sizeof f); so_param(s, p, f); }
GL(glSamplerParameteriv, void, GLuint s, GLenum p, const GLint *v) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)((p==GL_TEXTURE_BORDER_COLOR||p==GL_TEXTURE_SWIZZLE_RGBA?4:1)*sizeof *v); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, v, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 v = (__typeof__(v))r132_s0.host;

    if (!v) { gl_error(GL_INVALID_VALUE); return; }   /*r71*/
    float f[4] = {(float)v[0]};
    if (p == GL_TEXTURE_BORDER_COLOR) for (int c = 0; c < 4; c++) f[c] = (float)((double)v[c] / 2147483647.0);
    so_param(s, p, f);
}
/* r65: parámetros enteros sin normalizar (core 3.0) y TODOS los
 * getters de textura/sampler ausentes con los setters servidos: el
 * guest que lee de vuelta su estado saltaba a nulo. El borde Iiv/Iuiv
 * es entero crudo (para texturas enteras), no normalizado. */
/* r195 (02-10): devuelve 0 si p no es de sampler; el llamante
 * de textura lo pasa a tex_param_obj (MAX_LEVEL, BASE_LEVEL,
 * SWIZZLE...), que la forma Iiv rechazaba como no implementado
 * pese a ser parametros enteros validos. */
static int samp_param_i(samp_p *sp, GLenum p, const int32_t *v, int unsig) {
    if (p == GL_TEXTURE_BORDER_COLOR) {
        /* r197 (02-7): el borde con signo se normalizaba como
         * sin signo: un borde entero (0,0,0,1) de textura
         * entera quedaba (0.5,0.5,0.5,~0.5) y se aproximaba a
         * blanco en vez de negro opaco. El borde Iiv/Iuiv es
         * entero crudo (no normalizado): se guarda acotado a
         * [-1,1]/[0,1], que conserva exactos los tres colores
         * que Metal tiene; el resto ya salia aproximado con
         * RED en samp_state. */
        for (int c = 0; c < 4; c++) sp->border[c] = unsig ? (float)fmin(1.0, (double)(uint32_t)v[c])
                                                          : (float)fmax(-1.0, fmin(1.0, (double)v[c]));
        return 1;
    }
    float f[4] = {(float)v[0]};
    return samp_param(sp, p, f);
}
static void tex_param_i_obj(tex_t *t, GLenum p, const int32_t *v, int unsig) {   /* r195 (02-10) */
    if (p == GL_TEXTURE_SWIZZLE_RGBA) { for (int c = 0; c < 4; c++) if (!swz_ok(v[c])) { gl_error(GL_INVALID_ENUM); return; } for (int c = 0; c < 4; c++) tex_set_swz(t, c, v[c]); return; }
    if (!samp_param_i(&t->sp, p, v, unsig)) { float f[4] = {(float)v[0]}; tex_param_obj(t, p, f, unsig ? NULL : v); }   /* r251 (03-3): Iuiv sigue saturando por float */
}
GL(glTexParameterIiv, void, GLenum target, GLenum p, const GLint *v) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)((p==GL_TEXTURE_BORDER_COLOR||p==GL_TEXTURE_SWIZZLE_RGBA?4:1)*sizeof *v); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, v, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 v = (__typeof__(v))r132_s0.host;

    tex_t *t = bound_tex(target); if (!OUT_OK(v)) return; if (t) { tex_param_i_obj(t, p, v, 0); t->smp_dirty = 1; }   /*r73; r195 (02-10)*/
}
GL(glTexParameterIuiv, void, GLenum target, GLenum p, const GLuint *v) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)((p==GL_TEXTURE_BORDER_COLOR||p==GL_TEXTURE_SWIZZLE_RGBA?4:1)*sizeof *v); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, v, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 v = (__typeof__(v))r132_s0.host;

    tex_t *t = bound_tex(target); if (!OUT_OK(v)) return; if (t) { tex_param_i_obj(t, p, (const int32_t *)v, 1); t->smp_dirty = 1; }   /*r73; r195 (02-10)*/
}
GL(glTextureParameterIiv, void, GLuint name, GLenum p, const GLint *v) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)((p==GL_TEXTURE_BORDER_COLOR||p==GL_TEXTURE_SWIZZLE_RGBA?4:1)*sizeof *v); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, v, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 v = (__typeof__(v))r132_s0.host;

    tex_t *t = tex_of(name);
    if (!t || !t->target || t->target == GL_TEXTURE_BUFFER) { gl_error(GL_INVALID_OPERATION); return; }   /* r197 (02-6): i/f/fv DSA ya rechazaban el objetivo buffer; iv/Iiv/Iuiv lo aceptaban */
    if (OUT_OK(v)) { tex_param_i_obj(t, p, v, 0); t->smp_dirty = 1; }   /*r73; r195 (02-10)*/
}
GL(glTextureParameterIuiv, void, GLuint name, GLenum p, const GLuint *v) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)((p==GL_TEXTURE_BORDER_COLOR||p==GL_TEXTURE_SWIZZLE_RGBA?4:1)*sizeof *v); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, v, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 v = (__typeof__(v))r132_s0.host;

    tex_t *t = tex_of(name);
    if (!t || !t->target || t->target == GL_TEXTURE_BUFFER) { gl_error(GL_INVALID_OPERATION); return; }   /* r197 (02-6): i/f/fv DSA ya rechazaban el objetivo buffer; iv/Iiv/Iuiv lo aceptaban */
    if (OUT_OK(v)) { tex_param_i_obj(t, p, (const int32_t *)v, 1); t->smp_dirty = 1; }   /*r73; r195 (02-10)*/
}
GL(glSamplerParameterIiv, void, GLuint s, GLenum p, const GLint *v) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)((p==GL_TEXTURE_BORDER_COLOR||p==GL_TEXTURE_SWIZZLE_RGBA?4:1)*sizeof *v); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, v, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 v = (__typeof__(v))r132_s0.host;

    so_t *o = so_of(s); if (!o) { gl_error(GL_INVALID_OPERATION); return; }
    if (OUT_OK(v) && !samp_param_i(&o->sp, p, v, 0)) { if (p < 0x8e42 || p > 0x8e46) { if (p != 0x813c && p != 0x813d && p != 0x8191 && p != 0x884b && p != 0x8a48 && p != 0x912f && p != 0x82df) gl_error(GL_INVALID_ENUM); } RED1("glSamplerParameterI(%#x) not implemented", p); }   /*r73; r195 (02-10)*/
}
GL(glSamplerParameterIuiv, void, GLuint s, GLenum p, const GLuint *v) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)((p==GL_TEXTURE_BORDER_COLOR||p==GL_TEXTURE_SWIZZLE_RGBA?4:1)*sizeof *v); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, v, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 v = (__typeof__(v))r132_s0.host;

    so_t *o = so_of(s); if (!o) { gl_error(GL_INVALID_OPERATION); return; }
    if (OUT_OK(v) && !samp_param_i(&o->sp, p, (const int32_t *)v, 1)) { if (p < 0x8e42 || p > 0x8e46) { if (p != 0x813c && p != 0x813d && p != 0x8191 && p != 0x884b && p != 0x8a48 && p != 0x912f && p != 0x82df) gl_error(GL_INVALID_ENUM); } RED1("glSamplerParameterI(%#x) not implemented", p); }   /*r73; r195 (02-10)*/
}
GL(glTextureParameteriv, void, GLuint name, GLenum p, const GLint *v) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)((p==GL_TEXTURE_BORDER_COLOR||p==GL_TEXTURE_SWIZZLE_RGBA?4:1)*sizeof *v); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, v, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 v = (__typeof__(v))r132_s0.host;

    tex_t *t = tex_of(name);
    if (!t || !t->target || t->target == GL_TEXTURE_BUFFER) { gl_error(GL_INVALID_OPERATION); return; }   /* r197 (02-6): i/f/fv DSA ya rechazaban el objetivo buffer; iv/Iiv/Iuiv lo aceptaban */
    if (!OUT_OK(v)) return;   /*r73*/
    if (p == GL_TEXTURE_SWIZZLE_RGBA) { for (int c = 0; c < 4; c++) if (!swz_ok(v[c])) { gl_error(GL_INVALID_ENUM); return; } for (int c = 0; c < 4; c++) tex_set_swz(t, c, v[c]); return; }   /*r73*/
    float f[4] = {(float)v[0]};
    if (p == GL_TEXTURE_BORDER_COLOR) for (int c = 0; c < 4; c++) f[c] = (float)((double)v[c] / 2147483647.0);
    tex_param_obj(t, p, f, v);   /* r251 (03-3) */
}
/* r251 (03-3): el getter viajaba en float y devolvia el
 * MAX_LEVEL redondeado a 2^24 aunque el setter ya guardara
 * el entero exacto; en double caben exactos el entero y
 * todo float de sampler/borde. */
static int samp_get(const samp_p *sp, GLenum p, double *f) {
    switch (p) {
        case GL_TEXTURE_MIN_FILTER: *f = (float)sp->minf; return 1;
        case GL_TEXTURE_MAG_FILTER: *f = (float)sp->magf; return 1;
        case GL_TEXTURE_WRAP_S: *f = (float)sp->ws; return 1;
        case GL_TEXTURE_WRAP_T: *f = (float)sp->wt; return 1;
        case GL_TEXTURE_WRAP_R: *f = (float)sp->wr; return 1;
        case GL_TEXTURE_MAX_ANISOTROPY: *f = sp->aniso; return 1;
        case GL_TEXTURE_COMPARE_MODE: *f = sp->cmode ? (float)0x884e : (float)0; return 1;
        case GL_TEXTURE_COMPARE_FUNC: *f = (float)sp->cfunc; return 1;
        case GL_TEXTURE_LOD_BIAS: *f = sp->lodbias; return 1;
        case GL_TEXTURE_MIN_LOD: *f = sp->minlod; return 1;
        case GL_TEXTURE_MAX_LOD: *f = sp->maxlod; return 1;
        case GL_TEXTURE_BORDER_COLOR: for (int c = 0; c < 4; c++) f[c] = sp->border[c]; return 1;   /* r251 (03-3) */
    }
    return 0;
}
static void tex_get(tex_t *t, GLenum p, double *f, int *ok) {
    *ok = 0;
    if (!t) return;
    if (samp_get(&t->sp, p, f)) { *ok = 1; return; }
    switch (p) {
        case GL_TEXTURE_MAX_LEVEL: f[0] = t->maxlv; *ok = 1; return;   /* r251 (03-3) */
        case 0x813c: f[0] = 0; *ok = 1; return;   // BASE_LEVEL
        /* r200 (02-6): GENERATE_MIPMAP se guardaba y se
         * aplicaba al subir el nivel 0, pero el getter caia
         * a INVALID_ENUM+RED como si no existiera. */
        case GL_GENERATE_MIPMAP: f[0] = (float)t->gen_mip; *ok = 1; return;
        /* r201 (02-2): TEXTURE_IMMUTABLE_FORMAT/LEVELS caian a
         * INVALID_ENUM pese a que el setter ya los reconoce;
         * salen de ilevels, no de slevels (tex_generate_mipmap
         * pone slevels=MAXLV en una mutable y mentiria). */
        case 0x912f: f[0] = t->ilevels ? 1 : 0; *ok = 1; return;
        case 0x82df: f[0] = t->ilevels; *ok = 1; return;
        /* r202 (02-8): TEXTURE_TARGET y
         * TEXTURE_DEPTH_STENCIL_MODE caian a INVALID_ENUM;
         * el target vive en tex_t y el modo nunca se cambia
         * (el setter no lo sirve: el defecto DEPTH_COMPONENT
         * es el estado real). */
        case 0x1006: f[0] = t->target; *ok = 1; return;   // TEXTURE_TARGET
        case 0x90ea: f[0] = (float)GL_DEPTH_COMPONENT; *ok = 1; return;   // TEXTURE_DEPTH_STENCIL_MODE
        case GL_TEXTURE_SWIZZLE_R: case GL_TEXTURE_SWIZZLE_R + 1: case GL_TEXTURE_SWIZZLE_R + 2: case GL_TEXTURE_SWIZZLE_A:
            f[0] = t->swz[p - GL_TEXTURE_SWIZZLE_R]; *ok = 1; return;
        case GL_TEXTURE_SWIZZLE_RGBA:
            for (int c = 0; c < 4; c++) f[c] = t->swz[c];
            *ok = 1; return;
    }
}
#define TEXGET(name, type, cast) GL(name, void, GLenum target, GLenum p, type *v) { \
    if (!OUT_OK(v)) return; double f[4] = {0}; int ok; tex_get(bound_tex(target), p, f, &ok); \
    if (!ok) { RED1(#name "(%#x) not implemented", p); gl_error(GL_INVALID_ENUM); return; } \
    int n = p == GL_TEXTURE_BORDER_COLOR || p == GL_TEXTURE_SWIZZLE_RGBA ? 4 : 1; \
    /* r193 (02-1): el cast crudo de un borde/lod infinito o enorme \
     * a GLint/GLuint era UB; saturar como glint_f (r189). */ \
    type r132_o[4] = {0}; for (int c = 0; c < n; c++) r132_o[c] = _Generic((type)0, GLfloat: (type)f[c], GLint: (type)glint_d(f[c]), GLuint: (type)gluint_d(f[c])); \
    if (plat_mem_write((uint64_t)(uintptr_t)v, r132_o, (size_t)n * sizeof *v)) gl_error(GL_INVALID_VALUE); }
TEXGET(glGetTexParameterfv, GLfloat, GLfloat)
TEXGET(glGetTexParameteriv, GLint, GLint)
TEXGET(glGetTexParameterIiv, GLint, GLint)
TEXGET(glGetTexParameterIuiv, GLuint, GLuint)
#define TGETN(name, type, cast) GL(name, void, GLuint tn, GLenum p, type *v) { \
    if (!OUT_OK(v)) return; double f[4] = {0}; int ok; tex_get(tex_of(tn), p, f, &ok); \
    if (!ok) { RED1(#name "(%#x) not implemented", p); gl_error(GL_INVALID_ENUM); return; } \
    int n = p == GL_TEXTURE_BORDER_COLOR || p == GL_TEXTURE_SWIZZLE_RGBA ? 4 : 1; \
    type r132_o[4] = {0}; for (int c = 0; c < n; c++) r132_o[c] = _Generic((type)0, GLfloat: (type)f[c], GLint: (type)glint_d(f[c]), GLuint: (type)gluint_d(f[c])); \
    if (plat_mem_write((uint64_t)(uintptr_t)v, r132_o, (size_t)n * sizeof *v)) gl_error(GL_INVALID_VALUE); }
TGETN(glGetTextureParameterfv, GLfloat, GLfloat)
TGETN(glGetTextureParameteriv, GLint, GLint)
TGETN(glGetTextureParameterIiv, GLint, GLint)
TGETN(glGetTextureParameterIuiv, GLuint, GLuint)
#define SGET(name, type, cast) GL(name, void, GLuint s, GLenum p, type *v) { \
    if (!OUT_OK(v)) return; so_t *o = so_of(s); double f[4] = {0}; \
    if (!o || !samp_get(&o->sp, p, f)) { gl_error(o ? GL_INVALID_ENUM : GL_INVALID_OPERATION); return; } \
    int n = p == GL_TEXTURE_BORDER_COLOR ? 4 : 1; \
    type r132_o[4] = {0}; for (int c = 0; c < n; c++) r132_o[c] = _Generic((type)0, GLfloat: (type)f[c], GLint: (type)glint_d(f[c]), GLuint: (type)gluint_d(f[c])); \
    if (plat_mem_write((uint64_t)(uintptr_t)v, r132_o, (size_t)n * sizeof *v)) gl_error(GL_INVALID_VALUE); }
SGET(glGetSamplerParameterfv, GLfloat, GLfloat)
SGET(glGetSamplerParameteriv, GLint, GLint)
SGET(glGetSamplerParameterIiv, GLint, GLint)
SGET(glGetSamplerParameterIuiv, GLuint, GLuint)
// The conversion of data given in format and type into a texture's own format f (glTexSubImage2D, glTextureSubImage2D, glTexSubImage3D)
static int sub_cv(int f, GLenum format, GLenum type) {
    if (type == GL_UNSIGNED_BYTE && (((f == F_RGBA8 || f == F_SRGBA8) && format == GL_BGRA) || (f == F_BGRA8 && format == GL_RGBA)))
        return CV_SWAP_RB;
    if (f != F_RGBA8) return CV_COPY;
    return type == GL_UNSIGNED_SHORT_5_6_5 ? CV_565 : type == GL_UNSIGNED_SHORT_4_4_4_4 ? CV_4444 : type == GL_UNSIGNED_SHORT_5_5_5_1 ? CV_5551 :
           format == GL_RGB ? CV_RGB8 : format == GL_COLOR_INDEX ? CV_INDEX : CV_COPY;
}
// With GL_PIXEL_UNPACK_BUFFER bound, an upload's pointer is a byte offset into it.
static int unpack_resolve(const void *p, size_t need, const void **out) {
    if (!S.unpack_buf.obj) {   /* r132: pixeles guest copiados acotados; el caller libera *out si != p */
        if (!p) { *out = NULL; return 1; }
        if (need > (256u << 20)) { gl_error(GL_INVALID_VALUE); return 0; }
        void *copy = malloc(need ? need : 1);
        if (!copy) { gl_error(GL_OUT_OF_MEMORY); return 0; }
        if (need && plat_mem_read((uint64_t)(uintptr_t)p, copy, need)) { free(copy); gl_error(GL_INVALID_VALUE); return 0; }
        *out = copy; return 1;
    }
    buf_t *b = S.unpack_buf.obj;
    uintptr_t off = (uintptr_t)p;
    id<MTLBuffer> mb = b->mb; size_t bsize = b->size;   /* r172 (02-3): b->mb/b->size releidos en la cota, el RED y el puntero */
    if (!mb || off > bsize || need > bsize - off) {
        RED1("texture upload from pixel unpack buffer %u at %#lx (+%zu > %zu): outside it",
             S.unpack_buf.name, (unsigned long)off, need, bsize);
        gl_error(GL_INVALID_OPERATION);
        return 0;
    }
    *out = (const uint8_t *)mb.contents + off;
    return 1;
}
static void tex_generate_mipmap(tex_t *t);
// glTexImage2D, glTexSubImage2D and glTextureSubImage2D take nine arguments, the last on the stack, which the big-stack entry does not carry: they pack them here, on the game's stack, and enter there
typedef struct { GLenum target; GLint level, ifmt, x, y; GLsizei w, h; GLenum format, type; const void *pixels; GLsizei size; int sub, compressed, dsa; GLuint tex_name; } teximg_args;
static void teximg_impl(const teximg_args *a) __attribute__((used));
BIGSTUB(teximg_impl);
static void teximg_impl(const teximg_args *a) {
    @autoreleasepool {
        if (a->sub) {
            GLenum atarget = a->target; GLint alevel = a->level;   /* r181 (02-9): a->target/a->level releidos en cara, have y el resto de la rama */
            tex_t *t = a->dsa ? tex_of(a->tex_name) : bound_tex(atarget);
            int face = !a->dsa && atarget >= GL_TEXTURE_CUBE_MAP_POSITIVE_X && atarget <= GL_TEXTURE_CUBE_MAP_NEGATIVE_Z ? (int)(atarget - GL_TEXTURE_CUBE_MAP_POSITIVE_X) : 0;
            if (a->dsa) {
                if (!t || t->target != GL_TEXTURE_2D) { gl_error(GL_INVALID_OPERATION); return; }   /* r132: a->dims no existia en teximg_args (no compilaba); esta via es 2D */
                if (alevel < 0 || alevel >= MAXLV || a->x < 0 || a->y < 0 || a->w < 0 || a->h < 0) { gl_error(GL_INVALID_VALUE); return; }
                level_t *l = &t->pend[0][alevel];
                int have = t->slevels ? alevel < t->slevels : (t->defined >> alevel & 1) || l->w || (t->made && alevel < t->levels);
                if (t->fmt < 0 || !have || g_fmt[t->fmt].kind == K_BLOCK) { gl_error(GL_INVALID_OPERATION); return; }
                uint32_t lw = umax(1, t->w >> alevel), lh = umax(1, t->h >> alevel);
                if ((uint64_t)a->x + (uint64_t)a->w > lw || (uint64_t)a->y + (uint64_t)a->h > lh) { gl_error(GL_INVALID_VALUE); return; }
                if (!a->w || !a->h) return;
            } else {
                /* r41: la entrada solo acotaba x/y >= 0 y w/h; un x cercano a
                 * INT_MAX desbordaba a->x + a->w en int en el parche pendiente
                 * (envolviendo a negativo, pasaba la comparación) y el memcpy
                 * escribía a un offset absurdo, o tex_write recibía un origen
                 * fuera de la textura (excepción Metal). Como la vía DSA:
                 * offset+tamaño en 64 bits contra el nivel. */
                if (!t || t->fmt < 0 || alevel < 0 || alevel >= MAXLV || a->x < 0 || a->y < 0 || a->w <= 0 || a->h <= 0) return;
                if ((uint64_t)a->x + (uint64_t)a->w > umax(1, t->w >> alevel) ||
                    (uint64_t)a->y + (uint64_t)a->h > umax(1, t->h >> alevel)) { gl_error(GL_INVALID_VALUE); return; }
            }
            int f = t->fmt, cv = sub_cv(f, a->format, a->type); const fmt_t *fm = &g_fmt[f];   /* r171 (02-2): g_fmt[f] recalculado en kind/bytes de la subimagen */   // the data is converted to the texture's format
            const void *src = a->pixels;
            size_t need = unpack_layout(a->w, a->h, a->format, a->type, f, cv, NULL, NULL, NULL);
            if (!unpack_resolve(a->pixels, need, &src)) return;
            size_t pitch; void *conv = pixels_convert(src, a->w, a->h, a->format, a->type, f, cv, &pitch); if (src != a->pixels) free((void *)src);   /* r132 */
            if (!conv) return;   /* r263 (03-2) */
            if (!t->made) {   // into a level not made yet: patch the pending copy
                level_t *l = &t->pend[face][alevel < MAXLV ? alevel : 0];
                if (l->data && a->x + a->w <= (GLint)l->w && a->y + a->h <= (GLint)l->h && fm->kind != K_BLOCK)   /* r171 (02-2) */
                    for (GLsizei r = 0; r < a->h; r++) memcpy((uint8_t *)l->data + (a->y + r) * l->pitch + (size_t)a->x * fm->bytes, (uint8_t *)conv + r * pitch, (size_t)a->w * fm->bytes);   /* r171 (02-2) */
                else tex_make(t, 0);
            }
            if (t->made && t->tex && alevel < t->levels) tex_write(t, face, alevel, a->x, a->y, 0, a->w, a->h, conv, pitch);
            free(conv);
            if (t->gen_mip && alevel == 0 && fm->kind == K_COL) tex_generate_mipmap(t);   /* r171 (02-2); r181 (02-9) */
            return;
        }
        int cv, f = fmt_pick(a->ifmt, a->format, a->type, &cv); const fmt_t *fm = f >= 0 ? &g_fmt[f] : NULL;   /* r171 (02-2): idem en la imagen entera (kind/name) */
        if (f < 0) { static GLint seen[16]; static int n; int k = 0; for (int i = 0; i < n; i++) k |= seen[i] == a->ifmt; if (!k && n < 16) { seen[n++] = a->ifmt; GLOG("[RED] texture internal format %#x (format %#x, type %#x) not mapped", a->ifmt, a->format, a->type); } return; }
        const void *src = a->pixels;
        if (a->compressed) {
            size_t need = fmt_pitch(f, a->w) * fmt_rows(f, a->h);
            if (fm->kind != K_BLOCK || (size_t)a->size < need) { RED1("glCompressedTexImage2D: %d bytes for %dx%d %s (%zu expected)", a->size, a->w, a->h, fm->name, need); return; }   /* r171 (02-2) */
            if (!unpack_resolve(a->pixels, need, &src)) return;
        } else if (cv != CV_NONE) {
            size_t need = unpack_layout(a->w, a->h, a->format, a->type, f, cv, NULL, NULL, NULL);
            if (!unpack_resolve(a->pixels, need, &src)) return;
        }
        if (cv == CV_NONE && (src || S.unpack_buf.obj)) { RED1("texture data of format %#x type %#x into %s not converted (zeros)", a->format, a->type, fm->name); }   /* r171 (02-2) */
        if (cv == CV_INDEX && !S.color_table) RED1("colour-index texture data with GL_COLOR_TABLE disabled");
        size_t pitch; void *conv;
        if (a->compressed) conv = pixels_convert(src, a->w, a->h, 0, 0, f, CV_COPY, &pitch);
        else conv = pixels_convert(cv == CV_NONE ? NULL : src, a->w, a->h, a->format, a->type, f, cv, &pitch);
        if (!conv) { if (src != a->pixels) free((void *)src); return; }   /* r263 (03-2): no definir el nivel sin su conversion */
        tex_t *t = a->dsa ? tex_of(a->tex_name) : tex_image_bound(a->target);
        tex_image(t, a->target, a->level, a->ifmt, f, a->w, a->h, 1, src || a->compressed ? conv : (free(conv), (void *)NULL), pitch);
        if (t && t->gen_mip && a->level == 0 && (src || a->compressed) && fm->kind == K_COL) tex_generate_mipmap(t);   /* r171 (02-2) */
        if (src != a->pixels) free((void *)src);   /* r132 */
    }
}
GL_SPLIT_STACK(glTexImage2D, void, 8, GLenum target, GLint level, GLint ifmt, GLsizei w, GLsizei h, GLint border, GLenum format, GLenum type, const void *pixels) {
    // Reject invalid dimensions before converting pixels or reserving storage.
    if (level < 0 || level >= MAXLV || border || w < 0 || h < 0 || (uint32_t)w > (16384u >> level) || (uint32_t)h > (16384u >> level) ||
        (target >= GL_TEXTURE_CUBE_MAP_POSITIVE_X && target <= GL_TEXTURE_CUBE_MAP_NEGATIVE_Z && w != h)) { gl_error(GL_INVALID_VALUE); return; }   /*r71: border/cubo no cuadrado se aceptaban*/
    teximg_args a = {target, level, ifmt, 0, 0, w, h, format, type, pixels, 0, 0, 0, 0, 0}; ((void (*)(const teximg_args *))(const void *)teximg_impl_bs)(&a);
}
// EXT direct state access initializes a texture name for the given target without changing any unit's binding.
// The guest passes type and pixels in separate eight-byte stack slots.
GL_SPLIT_STACK(glTextureImage2DEXT, void, 16, GLuint name, GLenum target, GLint level, GLint ifmt, GLsizei w, GLsizei h, GLint border, GLenum format, uint64_t type, const void *pixels) {
    GLenum object_target = tex_image_cube_face(target) ? GL_TEXTURE_CUBE_MAP : target;
    if (target != GL_TEXTURE_2D && !tex_image_cube_face(target)) { gl_error(GL_INVALID_ENUM); return; }
    if (!name || name > 1u << 20) { gl_error(GL_INVALID_OPERATION); return; }
    tex_t *t = tex_of(name);
    if (!t) t = tex_at(name);
    if (!t) return;   /* r43: tabla llena (name_at ya registró GL_OUT_OF_MEMORY) */
    if (!t->target) tex_init_params(t, object_target);
    if (t->target != object_target || t->slevels) { gl_error(GL_INVALID_OPERATION); return; }
    if (level < 0 || level >= MAXLV || border || w < 0 || h < 0 || (uint32_t)w > (16384u >> level) || (uint32_t)h > (16384u >> level) ||
        (object_target == GL_TEXTURE_CUBE_MAP && w != h)) { gl_error(GL_INVALID_VALUE); return; }
    teximg_args a = {.target = target, .level = level, .ifmt = ifmt, .w = w, .h = h, .format = format, .type = (GLenum)type, .pixels = pixels, .dsa = 1, .tex_name = name};
    ((void (*)(const teximg_args *))(const void *)teximg_impl_bs)(&a);
}
GL_SPLIT_STACK(glTexSubImage2D, void, 8, GLenum target, GLint level, GLint x, GLint y, GLsizei w, GLsizei h, GLenum format, GLenum type, const void *pixels) {
    /* Sin esta cota (glTexImage2D sí la tenía) pixels_convert asignaba dp·rows
     * con w/h guest hasta INT_MAX: el producto envolvía y la conversión
     * escribía fuera del buffer. x/y negativos llegaban a replaceRegion. */
    if (level < 0 || level >= MAXLV || x < 0 || y < 0 || w < 0 || h < 0 || (uint32_t)w > (16384u >> level) || (uint32_t)h > (16384u >> level)) { gl_error(GL_INVALID_VALUE); return; }
    teximg_args a = {target, level, 0, x, y, w, h, format, type, pixels, 0, 1, 0, 0, 0}; ((void (*)(const teximg_args *))(const void *)teximg_impl_bs)(&a);
}
GL_SPLIT_STACK(glTextureSubImage2D, void, 8, GLuint name, GLint level, GLint x, GLint y, GLsizei w, GLsizei h, GLenum format, GLenum type, const void *pixels) {
    /* La DSA no validaba nada (la no-DSA sí desde R3): dimensiones guest
     * absurdas llegaban a pixels_convert/tex_write. */
    if (level < 0 || level >= MAXLV || x < 0 || y < 0 || w < 0 || h < 0 || (uint32_t)w > (16384u >> level) || (uint32_t)h > (16384u >> level)) { gl_error(GL_INVALID_VALUE); return; }
    teximg_args a = {.level = level, .x = x, .y = y, .w = w, .h = h, .format = format, .type = type, .pixels = pixels, .sub = 1, .dsa = 1, .tex_name = name};
    ((void (*)(const teximg_args *))(const void *)teximg_impl_bs)(&a);
}
GL(glCompressedTexImage2D, void, GLenum target, GLint level, GLenum ifmt, GLsizei w, GLsizei h, GLint border, GLsizei size, const void *data) {
    if (level < 0 || level >= MAXLV || border || w < 0 || h < 0 || size < 0 || (uint32_t)w > (16384u >> level) || (uint32_t)h > (16384u >> level)) { gl_error(GL_INVALID_VALUE); return; }
    teximg_args a = {target, level, (GLint)ifmt, 0, 0, w, h, 0, 0, data, size, 0, 1, 0, 0}; ((void (*)(const teximg_args *))(const void *)teximg_impl_bs)(&a);
}
// glTexStorage2D / 3D and glTextureStorage2D: the format, the size and the level count, before any data (LÖVE makes every texture so, the mipmapped ones with all their levels,
// which glGenerateMipmap fills). The Metal texture is made at its first upload, attachment or sampling, as one glTexImage2D gives (tex_make: shared, or private for a render target)
static uint32_t tex_max_levels(uint32_t w, uint32_t h, uint32_t d) {
    uint32_t lv = 1;
    for (uint32_t m = umax(umax(w, h), d); m > 1; m >>= 1) lv++;
    return lv;
}
static int tex_unsized_ifmt(GLenum ifmt) {
    switch (ifmt) {
        case 1: case 2: case 3: case 4:
        case GL_RED: case GL_RG: case GL_RGB: case GL_RGBA: case GL_BGRA:
        case GL_LUMINANCE: case GL_ALPHA: case GL_LUMINANCE_ALPHA:
        case GL_DEPTH_COMPONENT: case GL_DEPTH_STENCIL: return 1;
    }
    return 0;
}
static void tex_storage_set(tex_t *t, GLsizei levels, GLenum ifmt, int f, GLsizei w, GLsizei h, GLsizei d) {
    if (t->made || t->defined) tex_drop(t);
    t->fmt = f; t->ifmt = ifmt; t->w = w; t->h = h; t->d = d; t->slevels = levels; t->ilevels = levels; t->smp_dirty = 1;   /* r201 (02-2) */
}
static void tex_storage(GLenum target, GLsizei levels, GLenum ifmt, GLsizei w, GLsizei h, GLsizei d) {
    tex_t *t = bound_tex(target);
    int cv, f = fmt_pick((GLint)ifmt, 0, 0, &cv);
    if (!t) { gl_error(GL_INVALID_OPERATION); return; }   /*r71*/
    if (t->slevels) { gl_error(GL_INVALID_OPERATION); return; }   /*r71: storage inmutable se redefinia*/
    if (tex_unsized_ifmt(ifmt)) { gl_error(GL_INVALID_ENUM); return; }   /*r71: gemelo DSA si*/
    if (levels <= 0 || w <= 0 || h <= 0 || d <= 0 || w > 16384 || h > 16384 || d > 2048 ||
        (target == GL_TEXTURE_CUBE_MAP && w != h) ||
        (uint32_t)levels > tex_max_levels((uint32_t)w, (uint32_t)h, (uint32_t)d)) { gl_error(GL_INVALID_VALUE); return; }   /*r71*/
    if (f < 0) { RED1("glTexStorage(%#x, %d levels, %#x, %dx%dx%d) not implemented", target, levels, ifmt, w, h, d); return; }
    tex_storage_set(t, levels, ifmt, f, w, h, d);
}
GLB(glTextureStorage2D, void, GLuint name, GLsizei levels, GLenum ifmt, GLsizei w, GLsizei h) {
    tex_t *t = tex_of(name);
    if (!t || (t->target != GL_TEXTURE_2D && t->target != GL_TEXTURE_CUBE_MAP)) { gl_error(GL_INVALID_OPERATION); return; }
    if (levels < 1 || w < 1 || h < 1 || w > 16384 || h > 16384 || (t->target == GL_TEXTURE_CUBE_MAP && w != h)) { gl_error(GL_INVALID_VALUE); return; }
    if (t->slevels || (uint32_t)levels > tex_max_levels((uint32_t)w, (uint32_t)h, 1)) { gl_error(GL_INVALID_OPERATION); return; }
    if (tex_unsized_ifmt(ifmt)) { gl_error(GL_INVALID_ENUM); return; }
    int cv, f = fmt_pick((GLint)ifmt, 0, 0, &cv);
    if (f < 0) { RED1("glTextureStorage2D(%#x, %d levels, %#x, %dx%d) not implemented", t->target, levels, ifmt, w, h); return; }
    tex_storage_set(t, levels, ifmt, f, w, h, 1);
}
// One scalar of pixel-transfer data. Integer colour/depth components are normalized; stencil indices are integers. memcpy permits unaligned guest data.
static double pixel_scalar(const uint8_t *p, GLenum type, int normalized) {
    switch (type) {
        case GL_UNSIGNED_BYTE: return normalized ? *p / 255.0 : *p;
        case GL_BYTE: { int8_t v; memcpy(&v, p, 1); return normalized ? fmax(-1, v / 127.0) : v; }
        case GL_UNSIGNED_SHORT: { uint16_t v; memcpy(&v, p, 2); return normalized ? v / 65535.0 : v; }
        case GL_SHORT: { int16_t v; memcpy(&v, p, 2); return normalized ? fmax(-1, v / 32767.0) : v; }
        case GL_UNSIGNED_INT: { uint32_t v; memcpy(&v, p, 4); return normalized ? v / 4294967295.0 : v; }
        case GL_INT: { int32_t v; memcpy(&v, p, 4); return normalized ? fmax(-1, v / 2147483647.0) : v; }
        case GL_HALF_FLOAT: { _Float16 v; memcpy(&v, p, 2); return (double)v; }
        case GL_FLOAT: { float v; memcpy(&v, p, 4); return v; }
    }
    return 0;
}
/* r191 (02-1): fmin(1, NaN) devuelve 1 en C, asi que un
 * componente NaN subido a unorm salia al maximo (255/65535)
 * en vez de 0, como clamp01 y los clears. */
/* r240 (03-4): clamp01 devuelve float y el producto era float: doble
 * redondeo (el float siguiente a 2^-17 a unorm16 salia 1, exacto 0;
 * 32768 floats asi a 65535 y 127 a 255). Acotar y multiplicar en
 * double, empate a par como pixel_ufloat (llrint). NaN a 0 (r191). */
/* r241 (03-2): lrint y el producto double heredan el modo de
 * redondeo del hilo, y este hilo es del guest (cheats ya fuerza
 * FE_TONEAREST por eso, r81): con FE_DOWNWARD la subida a unorm
 * truncaba en vez de redondear. Conversion entera exacta con
 * empate a par, como el D24 de VK r240, sin tocar el FPCR por
 * pixel; de paso el producto ya no redondea en double cuando v
 * trae mantisa entera de 53 bits (viene de pixel_scalar). */
static uint32_t pixel_unorm(double v, uint32_t max) {
    if (nan_d(v) || v <= 0) return 0;
    if (v >= 1) return max;
    int exp; double frac = frexp(v, &exp);   // v = frac * 2^exp, frac en [0.5,1), exp <= 0
    uint64_t m = (uint64_t)ldexp(frac, 53);   // entero exacto < 2^53
    __uint128_t prod = (__uint128_t)m * max;
    int shift = 53 - exp;
    if (shift >= 70) return 0;   // prod < 2^69 <= mitad de 2^shift
    uint64_t q = (uint64_t)(prod >> shift);
    __uint128_t rem = prod - ((__uint128_t)q << shift), half = (__uint128_t)1 << (shift - 1);
    if (rem > half || (rem == half && (q & 1))) q++;
    return (uint32_t)q;
}
/* r241 (03-2): idem pixel_ufloat: llrint heredaba el redondeo del
 * guest. x >= 0 finito y pequeno: suelo y fraccion exactos. */
static uint32_t round_half_even_pos(double x) {
    double f = floor(x), d = x - f;
    uint64_t q = (uint64_t)f;
    if (d > 0.5 || (d == 0.5 && (q & 1))) q++;
    return (uint32_t)q;
}
// An unsigned floating component (R11F_G11F_B10F): five exponent bits, six or five fraction bits, including subnormal and non-finite values.
static uint32_t pixel_ufloat(double v, int bits) {
    /* r198 (02-4): isnan/isinf por bits, como fin_d. */
    { uint64_t b; memcpy(&b, &v, 8);
      if ((b & 0x7fffffffffffffffULL) > 0x7ff0000000000000ULL) return (31u << bits) | 1;
      if ((b & 0x7fffffffffffffffULL) == 0x7ff0000000000000ULL && !(b >> 63)) return 31u << bits; }
    if (v <= 0) return 0;
    int exp; double frac = frexp(v, &exp); exp += 14;
    if (exp <= 0) return round_half_even_pos(ldexp(v, bits + 14));   /* r241 (03-2) */
    uint32_t m = round_half_even_pos(ldexp(frac, bits + 1));   /* r241 (03-2) */
    if (m == 2u << bits) { m >>= 1; exp++; }
    return exp >= 31 ? 31u << bits : ((uint32_t)exp << bits) | (m - (1u << bits));
}
// Convert one pixel into the actual texture format. The caller handles any unpack state and provides room for a destination texel.
static GLenum convert_pixel(int f, GLenum format, GLenum type, const void *data, uint8_t *out, int guest) {
    int n;
    switch (format) {
        case GL_RED: case GL_GREEN: case GL_BLUE: case GL_ALPHA: case GL_DEPTH_COMPONENT: case GL_STENCIL_INDEX: n = 1; break;
        case GL_RG: case GL_DEPTH_STENCIL: n = 2; break;
        case GL_RGB: case 0x80e0 /* BGR */: n = 3; break;
        case GL_RGBA: case GL_BGRA: n = 4; break;
        default: return GL_INVALID_ENUM;
    }
    const fmt_t *fm = &g_fmt[f];   /* r171 (02-3): g_fmt[f].kind/bytes releidos en la puerta, el memset y cada bucle del switch */
    if ((fm->kind == K_DEPTH) != (format == GL_DEPTH_COMPONENT) || (f == F_D32FS8) != (format == GL_DEPTH_STENCIL) ||   /* r171 (02-3) */
        (f == F_S8) != (format == GL_STENCIL_INDEX)) return GL_INVALID_OPERATION;
    int pk = packed_pixel_index(type), bytes = 0;
    if (pk >= 0) { if (n != packed_pixels[pk].n || format == GL_DEPTH_STENCIL) return GL_INVALID_OPERATION; }
    else {
        switch (type) {
            case GL_BYTE: case GL_UNSIGNED_BYTE: bytes = 1; break;
            case GL_SHORT: case GL_UNSIGNED_SHORT: case GL_HALF_FLOAT: bytes = 2; break;
            case GL_INT: case GL_UNSIGNED_INT: case GL_FLOAT: bytes = 4; break;
            case GL_UNSIGNED_INT_24_8: case 0x8dad /* FLOAT_32_UNSIGNED_INT_24_8_REV */: if (format != GL_DEPTH_STENCIL) return GL_INVALID_OPERATION; break;
            case GL_UNSIGNED_INT_10F_11F_11F_REV: case 0x8c3e /* UNSIGNED_INT_5_9_9_9_REV */: if (n != 3) return GL_INVALID_OPERATION; break;
            default: return GL_INVALID_ENUM;
        }
    }
    if (format == GL_DEPTH_STENCIL && type != GL_UNSIGNED_INT_24_8 && type != 0x8dad) return GL_INVALID_OPERATION;
    int fbytes = fm->bytes;   /* r171 (02-3) */
    memset(out, 0, fbytes); if (!data) return GL_NO_ERROR;   /* r171 (02-3) */
    uint8_t px[16];   /* r132: pixel guest copiado exacto, sin desreferenciar en sitio */
    if (guest) {
        size_t need = format == GL_DEPTH_STENCIL ? (type == GL_UNSIGNED_INT_24_8 ? 4 : 8)
                    : pk >= 0 ? packed_pixels[pk].bytes
                    : type == GL_UNSIGNED_INT_10F_11F_11F_REV || type == 0x8c3e ? 4 : (size_t)n * (size_t)bytes;
        if (need > sizeof px || plat_mem_read((uint64_t)(uintptr_t)data, px, need)) return GL_INVALID_VALUE;
        data = px;
    }
    double c[4] = {0, 0, 0, 1}; uint32_t stencil = 0;
    if (format == GL_DEPTH_STENCIL) {
        uint32_t v; memcpy(&v, data, 4);
        if (type == GL_UNSIGNED_INT_24_8) { c[0] = (v >> 8) / 16777215.0; stencil = v & 255; }
        else { float d; memcpy(&d, data, 4); c[0] = d; memcpy(&stencil, (const uint8_t *)data + 4, 4); stencil &= 255; }
    } else if (pk >= 0) {
        uint32_t v = 0; memcpy(&v, data, packed_pixels[pk].bytes); int off = packed_pixels[pk].rev ? 0 : packed_pixels[pk].bytes * 8;
        for (int i = 0; i < n; i++) { int b = packed_pixels[pk].bits[i]; if (!packed_pixels[pk].rev) off -= b; c[i] = (double)(v >> off & ((1u << b) - 1)) / ((1u << b) - 1); if (packed_pixels[pk].rev) off += b; }
    } else if (type == GL_UNSIGNED_INT_10F_11F_11F_REV || type == 0x8c3e) {
        uint32_t v; memcpy(&v, data, 4);
        if (type == 0x8c3e) for (int i = 0; i < 3; i++) c[i] = ldexp(v >> (i * 9) & 511, (int)(v >> 27) - 24);
        else for (int i = 0; i < 3; i++) { int b = i == 2 ? 10 : 11; uint16_t h = (uint16_t)((v >> (i * 11) & ((1u << b) - 1)) << (15 - b)); _Float16 a; memcpy(&a, &h, 2); c[i] = (double)a; }
    } else for (int i = 0; i < n; i++) c[i] = pixel_scalar((const uint8_t *)data + i * bytes, type, format != GL_STENCIL_INDEX);
    /* r190 (02-7): stencil float NaN/enorme llegaba al cast a
     * int64 (UB). Saturar antes, mismo byte para valores en rango. */
    if (format == GL_STENCIL_INDEX) stencil = (uint32_t)(int64_t)(c[0] != c[0] ? 0 : c[0] > 9e18 ? 9e18 : c[0] < -9e18 ? -9e18 : c[0]) & 255;
    if (format == GL_GREEN) { c[1] = c[0]; c[0] = 0; } else if (format == GL_BLUE) { c[2] = c[0]; c[0] = 0; }
    else if (format == GL_ALPHA) { c[3] = c[0]; c[0] = 0; }
    else if (format == GL_BGRA || format == 0x80e0) { double keep = c[0]; c[0] = c[2]; c[2] = keep; }
    if (f == F_BGRA8) { double keep = c[0]; c[0] = c[2]; c[2] = keep; }
    switch (f) {
        case F_RGBA8: case F_BGRA8: case F_SRGBA8: for (int i = 0; i < 4; i++) out[i] = (uint8_t)pixel_unorm(c[i], 255); break;
        case F_R8: case F_L8: out[0] = (uint8_t)pixel_unorm(c[0], 255); break;
        case F_A8: out[0] = (uint8_t)pixel_unorm(c[3], 255); break;
        case F_RG8: case F_LA8: out[0] = (uint8_t)pixel_unorm(c[0], 255); out[1] = (uint8_t)pixel_unorm(c[f == F_LA8 ? 3 : 1], 255); break;
        case F_RGBA16F: case F_R16F: case F_RG16F:
            for (int i = 0; i < fbytes / 2; i++) { _Float16 v = (_Float16)c[i]; memcpy(out + 2 * i, &v, 2); } break;
        case F_RGBA32F: case F_R32F: case F_RG32F:
            for (int i = 0; i < fbytes / 4; i++) { float v = (float)c[i]; memcpy(out + 4 * i, &v, 4); } break;
        case F_RG16: case F_RGBA16:
            for (int i = 0; i < fbytes / 2; i++) { uint16_t v = (uint16_t)pixel_unorm(c[i], 65535); memcpy(out + 2 * i, &v, 2); } break;
        case F_RGB10A2: { uint32_t v = pixel_unorm(c[0], 1023) | pixel_unorm(c[1], 1023) << 10 | pixel_unorm(c[2], 1023) << 20 | pixel_unorm(c[3], 3) << 30; memcpy(out, &v, 4); break; }
        case F_RG11B10F: { uint32_t v = pixel_ufloat(c[0], 6) | pixel_ufloat(c[1], 6) << 11 | pixel_ufloat(c[2], 5) << 22; memcpy(out, &v, 4); break; }
        case F_D16: { uint16_t v = (uint16_t)pixel_unorm(c[0] != c[0] ? 1 : c[0], 65535); memcpy(out, &v, 2); break; }   /* r191 (02-1): profundidad NaN sigue al fondo (1), como F_D32F y el clear */
        case F_D32F: case F_D32FS8: { float v = (float)fmax(0, fmin(1, c[0])); memcpy(out, &v, 4); if (f == F_D32FS8) memcpy(out + 4, &stencil, 4); break; }
        case F_S8: out[0] = (uint8_t)stencil; break;
        default: return GL_INVALID_OPERATION;
    }
    return GL_NO_ERROR;
}
// glClearTexImage (GL 4.4): convert one value, then fill every face, layer and slice in command order. NULL data means storage zeroes, including alpha.
/* r65: glClearTexSubImage (misma core 4.4) no existía: la región se
 * valida contra el nivel y solo se escribe ella (x/y/z/w/h/d). */
static void clear_tex_region(tex_t *t, GLint level, GLint x, GLint y, GLint z, GLsizei w, GLsizei h, GLsizei d,
                             GLenum format, GLenum type, const void *data) {
    if (!t || level < 0 || level >= MAXLV) { gl_error(GL_INVALID_OPERATION); return; }
    if (t->fmt < 0 || g_fmt[t->fmt].kind == K_BLOCK) { gl_error(GL_INVALID_OPERATION); return; }
    if (x < 0 || y < 0 || z < 0 || w < 0 || h < 0 || d < 0) { gl_error(GL_INVALID_VALUE); return; }
    uint8_t one[16]; GLenum error = convert_pixel(t->fmt, format, type, data, one, 1);
    if (error) { gl_error(error); return; }
    @autoreleasepool {
        if (g_pend_clear.bits) clears_flush();
        if (!t->made) tex_make(t, 0);
        if (!t->tex || level >= t->levels) { gl_error(GL_INVALID_OPERATION); return; }
        int f = t->fmt; size_t bytes = g_fmt[f].bytes;
        uint32_t lw = umax(1, t->w >> level), lh = umax(1, (t->target == GL_TEXTURE_CUBE_MAP ? t->w : t->h) >> level);
        uint32_t slices = t->target == GL_TEXTURE_3D ? umax(1, t->d >> level) : 1, layers = t->target == GL_TEXTURE_2D_ARRAY ? t->d : (uint32_t)tex_faces(t);
        uint32_t depth = t->target == GL_TEXTURE_3D ? slices : layers;
        if ((uint32_t)x > lw || (uint32_t)w > lw - (uint32_t)x || (uint32_t)y > lh || (uint32_t)h > lh - (uint32_t)y ||
            (uint32_t)z > depth || (uint32_t)d > depth - (uint32_t)z) { gl_error(GL_INVALID_VALUE); return; }
        if (!w || !h || !d) return;
        /* r263 (03-2): idem, la imagen de clear entera (16384x16384
         * RGBA32F = 4 GiB) iba a zalloc/die(). Pasada la misma cota se
         * escribe fila a fila con una sola fila de staging. */
        size_t lp = fmt_pitch(f, (uint32_t)w);
        int por_filas = lp > (256u << 20) / (size_t)h;
        uint8_t *img = calloc(1, por_filas ? lp : lp * (size_t)h);
        if (!img) { RED1("out of memory clearing a texture region"); gl_error(GL_OUT_OF_MEMORY); return; }
        for (GLsizei yy = 0; yy < (por_filas ? 1 : h); yy++) for (GLsizei xx = 0; xx < w; xx++) memcpy(img + yy * lp + xx * bytes, one, bytes);
        for (GLsizei k = 0; k < d; k++) {
            uint32_t zz = (uint32_t)z + (uint32_t)k;
            if (!por_filas) {
                if (t->target == GL_TEXTURE_3D) tex_write(t, 0, level, (uint32_t)x, (uint32_t)y, zz, (uint32_t)w, (uint32_t)h, img, lp);
                else tex_write(t, (int)zz, level, (uint32_t)x, (uint32_t)y, 0, (uint32_t)w, (uint32_t)h, img, lp);
            } else for (GLsizei yy = 0; yy < h; yy++) {
                if (t->target == GL_TEXTURE_3D) tex_write(t, 0, level, (uint32_t)x, (uint32_t)(y + yy), zz, (uint32_t)w, 1, img, lp);
                else tex_write(t, (int)zz, level, (uint32_t)x, (uint32_t)(y + yy), 0, (uint32_t)w, 1, img, lp);
            }
        }
        free(img);
    }
}
GLB(glClearTexImage, void, GLuint name, GLint level, GLenum format, GLenum type, const void *data) {
    tex_t *t = tex_of(name);
    if (!t || level < 0 || level >= MAXLV) { gl_error(GL_INVALID_OPERATION); return; }
    uint32_t depth = t->target == GL_TEXTURE_3D ? umax(1, t->d >> level)
                   : t->target == GL_TEXTURE_2D_ARRAY ? t->d : (uint32_t)tex_faces(t);
    clear_tex_region(t, level, 0, 0, 0, (GLsizei)umax(1, t->w >> level),
                     (GLsizei)umax(1, (t->target == GL_TEXTURE_CUBE_MAP ? t->w : t->h) >> level), (GLsizei)depth, format, type, data);
}
typedef struct { GLuint name; GLint level, x, y, z; GLsizei w, h, d; GLenum format, type; const void *data; } clear_sub_args;
static void clear_sub_impl(const clear_sub_args *a) __attribute__((used));
BIGSTUB(clear_sub_impl);
static void clear_sub_impl(const clear_sub_args *a) {
    clear_tex_region(tex_of(a->name), a->level, a->x, a->y, a->z, a->w, a->h, a->d, a->format, a->type, a->data);
}
GL_SPLIT_STACK(glClearTexSubImage, void, 24, GLuint name, GLint level, GLint x, GLint y, GLint z, GLsizei w, GLsizei h, GLsizei d, GLenum format, GLenum type, const void *data) {
    clear_sub_args a = {name, level, x, y, z, w, h, d, format, type, data};
    ((void (*)(const clear_sub_args *))(const void *)clear_sub_impl_bs)(&a);
}
GL(glTexStorage2D, void, GLenum target, GLsizei levels, GLenum ifmt, GLsizei w, GLsizei h) { tex_storage(target, levels, ifmt, w, h, 1); }
GL(glTexStorage3D, void, GLenum target, GLsizei levels, GLenum ifmt, GLsizei w, GLsizei h, GLsizei d) { tex_storage(target, levels, ifmt, w, h, d); }
// 3D and 2D-array textures: level-by-level specification via glTexImage3D (matching glTexImage2D / glCompressedTexImage3D, so mipmapped uncompressed arrays and volumes
// keep every level before the Metal texture is made on first use; Tomb Raider VI: The Angel of Darkness defines mipmapped 2D arrays this way) and partial uploads via glTexSubImage3D.
// Their trailing arguments are on the stack: 64-bit here, so the Apple and AAPCS64 stack layouts agree.
typedef struct { GLenum target; GLint level, ifmt, x, y, z; GLsizei w, h, d; GLenum format, type; const void *pixels; int sub; } tex3d_args;
static void tex3d_impl(const tex3d_args *a) __attribute__((used));
BIGSTUB(tex3d_impl);
static void tex3d_impl(const tex3d_args *a) {
    @autoreleasepool {
        if (!a->sub) {
            if (a->target != GL_TEXTURE_3D && a->target != GL_TEXTURE_2D_ARRAY) { gl_error(GL_INVALID_ENUM); return; }
            tex_t *t = bound_tex(a->target);
            if (!t || t->slevels) { gl_error(GL_INVALID_OPERATION); return; }
            int cv, f = fmt_pick(a->ifmt, a->format, a->type, &cv);
            if (f < 0) { RED1("glTexImage3D internal format %#x (format %#x, type %#x) not mapped", a->ifmt, a->format, a->type); return; }
            if (g_fmt[f].kind == K_BLOCK) { gl_error(GL_INVALID_OPERATION); return; }
            const void *src = a->pixels;
            if (cv != CV_NONE && (a->pixels || S.unpack_buf.obj)) {
                size_t need = unpack_layout(a->w, a->h * a->d, a->format, a->type, f, cv, NULL, NULL, NULL);
                if (!unpack_resolve(a->pixels, need, &src)) return;
            }
            if (cv == CV_NONE && (src || S.unpack_buf.obj)) RED1("texture data of format %#x type %#x into %s not converted (zeros)", a->format, a->type, g_fmt[f].name);
            size_t pitch = fmt_pitch(f, a->w);
            void *conv = NULL;
            if (src && a->w > 0 && a->h > 0 && a->d > 0)
                conv = pixels_convert(cv == CV_NONE ? NULL : src, a->w, a->h * a->d, a->format, a->type, f, cv, &pitch);
            if (src && a->w > 0 && a->h > 0 && a->d > 0 && !conv) { if (src != a->pixels) free((void *)src); return; }   /* r263 (03-2) */
            tex_image(t, a->target, a->level, a->ifmt, f, (uint32_t)a->w, (uint32_t)a->h, (uint32_t)a->d, conv, pitch);
            if (src != a->pixels) free((void *)src);   /* r132 */
            return;
        }
        tex_t *t = bound_tex(a->target);
        if (!t || t->fmt < 0 || a->level < 0 || a->level >= MAXLV || a->x < 0 || a->y < 0 || a->z < 0 || a->w <= 0 || a->h <= 0 || a->d <= 0) return;
        /* r41: igual que la subimagen 2D: x/y/z sin cota superior llegaban a
         * tex_write (origen/slice absurdos, y a->z + k desbordaba en int en
         * arrays); el parche pendiente sí comparaba en 64 bits, la vía con la
         * textura hecha no. Offset+tamaño contra el nivel antes de convertir. */
        if ((uint64_t)a->x + (uint64_t)a->w > umax(1, t->w >> a->level) ||
            (uint64_t)a->y + (uint64_t)a->h > umax(1, t->h >> a->level) ||
            (uint64_t)a->z + (uint64_t)a->d > (t->target == GL_TEXTURE_3D ? umax(1, t->d >> a->level) : t->d)) { gl_error(GL_INVALID_VALUE); return; }
        int f = t->fmt, cv = sub_cv(f, a->format, a->type);
        const void *src = a->pixels;
        size_t need = unpack_layout(a->w, a->h * a->d, a->format, a->type, f, cv, NULL, NULL, NULL);
        if (!unpack_resolve(a->pixels, need, &src) || !src) return;
        size_t pitch; void *conv = pixels_convert(src, a->w, a->h * a->d, a->format, a->type, f, cv, &pitch); if (src != a->pixels) free((void *)src);   /* r132: the layers one after the other */
        if (!conv) return;   /* r263 (03-2) */
        size_t layer = pitch * fmt_rows(f, a->h);
        // Before the Metal texture is made, patch the pending level in place so levels defined afterwards (allocate + fill level 0, then level 1, ...) are kept
        if (!t->made && !t->slevels) {
            level_t *l = &t->pend[0][a->level];
            uint32_t lw = umax(1, t->w >> a->level), lh = umax(1, t->h >> a->level);
            uint32_t ld = t->target == GL_TEXTURE_3D ? umax(1, t->d >> a->level) : t->d;
            if (l->w == lw && l->h == lh && l->d == ld && g_fmt[f].kind != K_BLOCK && l->size <= (256u << 20) &&   /* r263 (03-2): nivel definido sin datos enorme: parchear lo asignaba entero a zalloc/die(); se hace la textura y se escribe en ella */
                (uint64_t)a->x + (uint64_t)a->w <= lw && (uint64_t)a->y + (uint64_t)a->h <= lh && (uint64_t)a->z + (uint64_t)a->d <= ld) {
                if (!l->data) l->data = zalloc(l->size);
                size_t ll = l->pitch * fmt_rows(f, lh), off = (size_t)a->y * l->pitch + (size_t)a->x * g_fmt[f].bytes;
                size_t row_bytes = (size_t)a->w * g_fmt[f].bytes;
                for (GLsizei k = 0; k < a->d; k++) for (GLsizei r = 0; r < a->h; r++)
                    memcpy((uint8_t *)l->data + (size_t)(a->z + k) * ll + off + (size_t)r * l->pitch,
                           (const uint8_t *)conv + (size_t)k * layer + (size_t)r * pitch, row_bytes);
                free(conv); return;
            }
        }
        if (!t->made) tex_make(t, 0);
        if (!t->tex || a->level >= t->levels) { free(conv); return; }
        for (GLsizei k = 0; k < a->d; k++) {
            if (t->target == GL_TEXTURE_3D) tex_write(t, 0, a->level, a->x, a->y, a->z + k, a->w, a->h, (uint8_t *)conv + k * layer, pitch);
            else tex_write(t, a->z + k, a->level, a->x, a->y, 0, a->w, a->h, (uint8_t *)conv + k * layer, pitch);
        }
        free(conv);
    }
}
GL_SPLIT_STACK(glTexSubImage3D, void, 24, GLenum target, GLint level, GLint x, GLint y, GLint z, GLsizei w, GLsizei h, GLsizei d, uint64_t format, uint64_t type, const void *pixels) {
    /* Como glTexSubImage2D, y h·d en int desbordaba antes de convertir. */
    if (level < 0 || level >= MAXLV || x < 0 || y < 0 || z < 0 || w < 0 || h < 0 || d < 0 ||
        (uint32_t)w > (16384u >> level) || (uint32_t)h > (16384u >> level) || d > 2048) { gl_error(GL_INVALID_VALUE); return; }
    tex3d_args a = {target, level, 0, x, y, z, w, h, d, (GLenum)format, (GLenum)type, pixels, 1}; ((void (*)(const tex3d_args *))(const void *)tex3d_impl_bs)(&a);
}
GL_SPLIT_STACK(glTexImage3D, void, 16, GLenum target, GLint level, GLint ifmt, GLsizei w, GLsizei h, GLsizei d, GLint border, GLenum format, uint64_t type, const void *pixels) {
    if (level < 0 || level >= MAXLV || border || w < 0 || h < 0 || d < 0 ||
        (uint32_t)w > (16384u >> level) || (uint32_t)h > (16384u >> level) || d > 2048) { gl_error(GL_INVALID_VALUE); return; }
    tex3d_args a = {target, level, ifmt, 0, 0, 0, w, h, d, format, (GLenum)type, pixels, 0}; ((void (*)(const tex3d_args *))(const void *)tex3d_impl_bs)(&a);
}
// glCompressedTexImage3D / glCompressedTexSubImage3D into 2D arrays, and glCompressedTexSubImage2D into a 2D texture or a cube face (its image calls go through teximg_impl):
// each layer has its own rounded block rows, even when a mip is smaller than one block. Their last argument(s) are on the stack (64-bit here, as glTexSubImage3D's), so they pack
// them before the big-stack entry. Other 3D targets (3D, cube-map arrays) and compressed formats the layer does not map are the host's gaps: a red line, no GL error (see g_gl_error)
typedef struct { GLenum target, format; GLint level, x, y, z, border; GLsizei w, h, d, size; const void *data; int sub, dims, dsa; GLuint tex_name; } compressed_args;
static void compressed_impl(const compressed_args *a) __attribute__((used));
BIGSTUB(compressed_impl);
static void compressed_impl(const compressed_args *a) {
    @autoreleasepool {
        const char *sub = a->sub ? "Sub" : "";
        tex_t *t = NULL;
        GLenum target = a->target;
        if (a->dsa) {
            t = tex_of(a->tex_name);
            if (!t || t->target != GL_TEXTURE_2D) { gl_error(GL_INVALID_OPERATION); return; }
            target = t->target;
        }
        int arr = target == GL_TEXTURE_2D_ARRAY, cube = target >= GL_TEXTURE_CUBE_MAP_POSITIVE_X && target <= GL_TEXTURE_CUBE_MAP_NEGATIVE_Z;
        if (a->dims == 3 && !arr) { RED1("glCompressedTex%sImage3D target %#x not implemented (2D arrays only)", sub, target); return; }
        if (a->dims == 2 && target != GL_TEXTURE_2D && !cube) { gl_error(GL_INVALID_ENUM); return; }
        int face = cube ? (int)(target - GL_TEXTURE_CUBE_MAP_POSITIVE_X) : 0;   // the pending level's face (an array keeps all its layers in face 0)
        if (a->level < 0 || a->level >= MAXLV || a->w < 0 || a->h < 0 || a->d < 0 || a->size < 0 || a->border ||
            (uint32_t)a->w > (16384u >> a->level) || (uint32_t)a->h > (16384u >> a->level) || a->d > 2048) { gl_error(GL_INVALID_VALUE); return; }
        int cv, f = fmt_pick(a->format, 0, 0, &cv);
        if (f < 0) { RED1("glCompressedTex%sImage%dD format %#x not mapped", sub, a->dims, a->format); return; }
        if (g_fmt[f].kind != K_BLOCK) { gl_error(GL_INVALID_ENUM); return; }   // not a compressed format
        size_t pitch = fmt_pitch(f, a->w), rows = fmt_rows(f, a->h);
        if (rows && pitch > SIZE_MAX / rows) { gl_error(GL_INVALID_VALUE); return; }
        size_t layer = pitch * rows;
        if (a->d && layer > SIZE_MAX / (uint32_t)a->d) { gl_error(GL_INVALID_VALUE); return; }
        // the byte count must match the data given; an allocation with no data has no bytes to count, whatever size it names
        if ((a->data || S.unpack_buf.obj) && layer * a->d != (size_t)a->size) { gl_error(GL_INVALID_VALUE); return; }
        const void *data = a->data;
        r132_snap_t r132_data __attribute__((cleanup(r132_snap_done))) = {0};   /* r132: comprimido guest copiado; con buffer es offset */
        if (!S.unpack_buf.obj && a->data && !r132_snap_in(&r132_data, a->data, a->size > 0 ? (size_t)a->size : 0)) { gl_error(GL_INVALID_VALUE); return; }
        if (!S.unpack_buf.obj && a->data) data = r132_data.host;
        if (S.unpack_buf.obj && !unpack_resolve(a->data, (size_t)a->size, &data)) return;
        if (!a->dsa) t = bound_tex(target);
        if (!t) { gl_error(GL_INVALID_OPERATION); return; }
        if (!a->sub) {
            if (t->slevels) { gl_error(GL_INVALID_OPERATION); return; }
            // All levels in a complete array have the same layer count.
            if (a->level && (t->made || t->defined) && (t->d != (uint32_t)a->d || t->fmt != f ||
                umax(1, t->w >> a->level) != (uint32_t)a->w || umax(1, t->h >> a->level) != (uint32_t)a->h)) { gl_error(GL_INVALID_OPERATION); return; }
            void *copy = NULL;
            if (data && a->size) { copy = zalloc((size_t)a->size); memcpy(copy, data, (size_t)a->size); }
            tex_image(t, target, a->level, a->format, f, a->w, a->h, a->d, copy, pitch);
            return;
        }
        level_t *l = &t->pend[face][a->level];
        int have = t->slevels ? a->level < t->slevels : (t->defined >> a->level & 1) || l->w || (t->made && a->level < t->levels);   // a cube face may be given before the others
        if (t->fmt != f || !have) { gl_error(GL_INVALID_OPERATION); return; }
        uint32_t w = umax(1, t->w >> a->level), h = umax(1, t->h >> a->level);
        if (a->x < 0 || a->y < 0 || a->z < 0 || (uint64_t)a->x + a->w > w || (uint64_t)a->y + a->h > h || (uint64_t)a->z + a->d > (arr ? t->d : 1)) { gl_error(GL_INVALID_VALUE); return; }
        const fmt_t *m = &g_fmt[f];
        if (a->x % m->bw || a->y % m->bh || (a->w % m->bw && a->x + a->w != w) || (a->h % m->bh && a->y + a->h != h)) { gl_error(GL_INVALID_OPERATION); return; }
        if (!a->w || !a->h || !a->d) return;
        if (!data) { gl_error(GL_INVALID_VALUE); return; }
        // Before the Metal texture is made, the bytes go into the level's pending copy: making it here would fix its level count at the levels given so far, and a
        // level given afterwards (allocate and fill level 0, then level 1, ...) would be dropped. glTexStorage storage has all its levels: made now
        if (!t->made && !t->slevels && l->w == w && l->h == h && l->size <= (256u << 20)) {   /* r263 (03-2): idem */
            if (!l->data) l->data = zalloc(l->size);
            size_t ll = l->pitch * fmt_rows(f, h), off = (size_t)(a->y / m->bh) * l->pitch + (size_t)(a->x / m->bw) * m->bytes;
            for (GLsizei k = 0; k < a->d; k++) for (size_t r = 0; r < rows; r++)
                memcpy((uint8_t *)l->data + (size_t)(a->z + k) * ll + off + r * l->pitch, (const uint8_t *)data + k * layer + r * pitch, pitch);
            return;
        }
        if (!t->made && !tex_make(t, 0)) return;
        if (!t->tex || a->level >= t->levels) { gl_error(GL_INVALID_OPERATION); return; }
        for (GLsizei k = 0; k < a->d; k++)
            tex_write(t, arr ? a->z + k : face, a->level, a->x, a->y, 0, a->w, a->h, (const uint8_t *)data + k * layer, pitch);
    }
}
static void compressed_call(compressed_args a) { ((void (*)(const compressed_args *))(const void *)compressed_impl_bs)(&a); }
GL_SPLIT_STACK(glCompressedTexImage3D, void, 8, GLenum target, GLint level, GLenum format, GLsizei w, GLsizei h, GLsizei d, GLint border, GLsizei size, const void *data) {
    compressed_call((compressed_args){target, format, level, 0, 0, 0, border, w, h, d, size, data, 0, 3, 0, 0});
}
GL_SPLIT_STACK(glCompressedTexSubImage3D, void, 24, GLenum target, GLint level, GLint x, GLint y, GLint z, GLsizei w, GLsizei h, GLsizei d, uint64_t format, uint64_t size, const void *data) {
    compressed_call((compressed_args){target, (GLenum)format, level, x, y, z, 0, w, h, d, (GLsizei)size, data, 1, 3, 0, 0});
}
// DOOM 3 streams its DXT images a part at a time (glCompressedTexSubImage2DARB)
GL_SPLIT_STACK(glCompressedTexSubImage2D, void, 8, GLenum target, GLint level, GLint x, GLint y, GLsizei w, GLsizei h, GLenum format, GLsizei size, const void *data) {
    compressed_call((compressed_args){target, format, level, x, y, 0, 0, w, h, 1, size, data, 1, 2, 0, 0});
}
GL_SPLIT_STACK(glCompressedTextureSubImage2D, void, 8, GLuint name, GLint level, GLint x, GLint y, GLsizei w, GLsizei h, GLenum format, GLsizei size, const void *data) {
    compressed_call((compressed_args){.format = format, .level = level, .x = x, .y = y, .w = w, .h = h, .d = 1, .size = size, .data = data, .sub = 1, .dims = 2, .dsa = 1, .tex_name = name});
}
// Mipmaps from level 0, in command order (after the draws that rendered level 0 this frame): a texture of one level gets its full chain first, level 0 copied over
static void tex_generate_mipmap(tex_t *t) {
    if (!t || (!t->made && !tex_make(t, 0)) || !t->tex) return;
    if (g_fmt[t->fmt].kind != K_COL) { RED1("glGenerateMipmap of a %s texture not implemented", g_fmt[t->fmt].name); return; }
    id<MTLCommandBuffer> cb;
    if (t->use >= g_serial) { pass_end(); cb = cb_get(); } else { cb = [g_q commandBuffer]; cb.label = @"gl mipmaps"; }
    id<MTLBlitCommandEncoder> b = [cb blitCommandEncoder];
    /* r244 (02-1): idem mipmaps; sin cb no se toca la textura
     * (con un nivel, abajo se sustituye por una vacia). */
    if (!cb || !b) { RED1("glGenerateMipmap dropped: no Metal command buffer or blit encoder"); return; }
    if (t->levels == 1 && umax(t->w, t->h) > 1) {
        id<MTLTexture> old = t->tex; t->made = 0; t->tex = nil; t->defined = 0; t->slevels = MAXLV;
        tex_make(t, old.storageMode == MTLStorageModePrivate);
        if (!t->tex) { [b endEncoding]; return; }
        for (int f = 0; f < tex_faces(t); f++) [b copyFromTexture:old sourceSlice:f sourceLevel:0 toTexture:t->tex destinationSlice:f destinationLevel:0 sliceCount:1 levelCount:1];
        t->gen++;
    }
    if (t->levels > 1) [b generateMipmapsForTexture:t->tex];
    [b endEncoding]; g_n_blit++; t->use = g_serial;
    if (cb != g_cb) { dm_gfx_enter(); cb_commit_one(cb); dm_gfx_leave(); }
}
static void mip_impl(GLenum target) __attribute__((used));
BIGSTUB(mip_impl);
static void mip_impl(GLenum target) { @autoreleasepool { tex_generate_mipmap(bound_tex(target)); } }
static void mip_dsa_impl(GLuint name) __attribute__((used));
BIGSTUB(mip_dsa_impl);
static void mip_dsa_impl(GLuint name) {
    @autoreleasepool {
        tex_t *t = tex_of(name);
        if (!t || !t->target || t->target == GL_TEXTURE_BUFFER) { gl_error(GL_INVALID_OPERATION); return; }
        tex_generate_mipmap(t);
    }
}
GL(glGenerateMipmap, void, GLenum target) { ((void (*)(GLenum))(const void *)mip_impl_bs)(target); }
GL(glGenerateTextureMipmap, void, GLuint name) { ((void (*)(GLuint))(const void *)mip_dsa_impl_bs)(name); }

// ---------- Framebuffers and renderbuffers ----------
static void fb_init(GLuint name) { fb_t *f = fb_of(name); f->draw[0] = f->read = 1; }
GL(glGenFramebuffers, void, GLsizei n, GLuint *out) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(r132_bytes(n,sizeof *out,1<<20)); if (r132_n0 < 0 || !r132_snap_outz(&r132_s0, out, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 out = (__typeof__(out))r132_s0.host;

    if (!GEN_OK(n,out)) return;
    for (GLsizei i = 0; i < n; i++) { out[i] = name_new(NAME_TAB(g_fbs, g_nfbs, g_capfbs), sizeof(fb_t)); if (out[i]) fb_init(out[i]); }
}
GL(glCreateFramebuffers, void, GLsizei n, GLuint *out) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(r132_bytes(n,sizeof *out,1<<20)); if (r132_n0 < 0 || !r132_snap_outz(&r132_s0, out, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 out = (__typeof__(out))r132_s0.host;

    if (!GEN_OK(n,out)) return;
    for (GLsizei i = 0; i < n; i++) {
        out[i] = name_new(NAME_TAB(g_fbs, g_nfbs, g_capfbs), sizeof(fb_t));
        if (out[i]) { fb_init(out[i]); fb_of(out[i])->bound = 1; }   // created: glIsFramebuffer and DSA calls accept it immediately
    }
}
GLB(glDeleteFramebuffers, void, GLsizei n, const GLuint *f) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(r132_bytes(n,sizeof *f,1<<20)); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, f, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 f = (__typeof__(f))r132_s0.host;

    if (!DEL_OK(n,f)) return;
    for (GLsizei i = 0; i < n; i++) {
        fb_t *x = fb_of(f[i]); if (!x) continue;
        if (g_pend_clear.bits && g_pend_clear.fb == f[i]) clears_flush();
        if (P.open && P.fb == f[i]) pass_end();
        fb_release_attachments(x);
        free(x); g_fbs[f[i]] = NULL; name_release(NAME_TAB(g_fbs, g_nfbs, g_capfbs), f[i]);
        if (S.fb == f[i]) S.fb = 0;
        if (S.read_fb == f[i]) S.read_fb = 0;
    }
}
static int fb_target_valid(GLenum target);   /*r71*/
GLB(glBindFramebuffer, void, GLenum target, GLuint f) {
    if (!fb_target_valid(target)) { gl_error(GL_INVALID_ENUM); return; }   /*r71: target invalido ligaba draw+read*/
    if (f && !fb_of(f)) {   // a name glGenFramebuffers never gave: made at its first bind, as GL ES and the compatibility profile do (EXT_framebuffer_object, OES_framebuffer_object)
        if (f > 1u << 20) { RED1("glBindFramebuffer of name %u", f); return; }
        if (name_at(NAME_TAB(g_fbs, g_nfbs, g_capfbs), f, sizeof(fb_t))) fb_init(f);
        else return;   /* r254 (03-3): idem glBindTexture, no ligar el nombre sin objeto */
    }
    if (f && fb_of(f)) fb_of(f)->bound = 1;
    if (target != GL_DRAW_FRAMEBUFFER) S.read_fb = f;   // GL_FRAMEBUFFER binds both
    if (target == GL_READ_FRAMEBUFFER || f == S.fb) return;
    { static int on = -1; if (on < 0) on = gl_env_bool("DM_GL_FBLOG");   /* r138 (03-6) */ if (on) { uint32_t bw, bh; fb_size(f, &bw, &bh); GLOG("bind framebuffer %u %ux%u (was %u) after %llu draws", f, bw, bh, S.fb, (unsigned long long)g_n_draw); } }
    if (g_pend_clear.bits && g_pend_clear.fb == S.fb) clears_flush();
    S.fb = f;   // the pass ends at the next draw or clear into another framebuffer (pass_ensure)
}
GL(glIsFramebuffer, uint32_t, GLuint f) { fb_t *fb = fb_of(f); return fb && fb->bound; }
static int att_same(att_t a, att_t b);
static int fb_target_valid(GLenum target) {
    return target == GL_FRAMEBUFFER || target == GL_DRAW_FRAMEBUFFER || target == GL_READ_FRAMEBUFFER;
}
// Validate one framebuffer attachment purely from metadata (OpenGL 4.5 §9.4.1).
// role: 0 = color, 1 = depth, 2 = stencil. Returns 1 on complete attachment (filling *fmt_out and *samples_out), 0 on incomplete.
static int fb_check_att(const att_t *a, int role, int *fmt_out, uint32_t *samples_out) {
    int fmt = -1;
    uint32_t samples = 1;
    if (a->kind == 1) {
        const tex_t *t = a->tex;
        if (!t || t->fmt < 0 || !t->w || !t->h) return 0;
        if (t->made && !t->tex) return 0;
        if (a->level < 0 || a->level >= MAXLV || a->face < 0) return 0;
        int vol = t->target == GL_TEXTURE_3D, arr = t->target == GL_TEXTURE_2D_ARRAY, cube = t->target == GL_TEXTURE_CUBE_MAP;
        if (t->target != GL_TEXTURE_2D && !cube && !arr && !vol) return 0;
        if ((arr || vol) && !t->d) return 0;
        uint32_t h0 = cube ? t->w : t->h;
        uint32_t full = 1;
        for (uint32_t m = umax(umax(t->w, h0), vol ? t->d : 1); m > 1; m >>= 1) full++;
        if (t->slevels) {
            if ((uint32_t)a->level >= umin(umin((uint32_t)t->slevels, full), (uint32_t)MAXLV)) return 0;
        } else if (t->made) {
            if (a->level >= t->levels) return 0;
        } else {
            if ((uint32_t)a->level >= full) return 0;
            if (a->level == 0) {
                if (!(t->defined & 1) && (!cube || a->face >= 6 || !t->pend[a->face][0].w)) return 0;
            } else {
                uint32_t need = (1u << (a->level + 1)) - 1u;
                if ((t->defined & need) != need) return 0;
            }
        }
        if (t->target == GL_TEXTURE_2D && a->face != 0) return 0;
        if (cube && a->face >= 6) return 0;
        if (arr && (uint32_t)a->face >= t->d) return 0;
        if (vol && (uint32_t)a->face >= umax(1u, t->d >> a->level)) return 0;
        fmt = t->fmt;
        if (t->tex) samples = (uint32_t)t->tex.sampleCount;
    } else if (a->kind == 2) {
        const rb_t *r = a->rb;
        if (!r || !r->tex || !r->w || !r->h) return 0;
        fmt = r->fmt;
        samples = (uint32_t)r->tex.sampleCount;
    } else {
        return 0;
    }
    int ok = role == 0 ? (g_fmt[fmt].kind == K_COL && fmt != F_L8 && fmt != F_A8 && fmt != F_LA8)
           : role == 1 ? (fmt == F_D16 || fmt == F_D32F || fmt == F_D32FS8)
           : (fmt == F_D32FS8 || fmt == F_S8);
    if (!ok) return 0;
    if (fmt_out) *fmt_out = fmt;
    if (samples_out) *samples_out = samples;
    return 1;
}
static GLenum fb_check_status(GLuint fb) {
    if (!fb) return GL_FRAMEBUFFER_COMPLETE;
    const fb_t *f = fb_of(fb);
    if (!f) return GL_FRAMEBUFFER_INCOMPLETE_MISSING_ATTACHMENT;
    int any = 0, depth_fmt = -1, stencil_fmt = -1;
    uint32_t samples = 0;
    for (int i = 0; i < NGL_COLORS; i++) {
        if (!f->col[i].kind) continue;
        any = 1;
        uint32_t s = 0;
        if (!fb_check_att(&f->col[i], 0, NULL, &s)) return GL_FRAMEBUFFER_INCOMPLETE_ATTACHMENT;
        if (samples && s != samples) return GL_FRAMEBUFFER_INCOMPLETE_MULTISAMPLE;
        samples = s;
    }
    if (f->depth.kind) {
        any = 1;
        uint32_t s = 0;
        if (!fb_check_att(&f->depth, 1, &depth_fmt, &s)) return GL_FRAMEBUFFER_INCOMPLETE_ATTACHMENT;
        if (samples && s != samples) return GL_FRAMEBUFFER_INCOMPLETE_MULTISAMPLE;
        samples = s;
    }
    if (f->stencil.kind) {
        any = 1;
        uint32_t s = 0;
        if (!fb_check_att(&f->stencil, 2, &stencil_fmt, &s)) return GL_FRAMEBUFFER_INCOMPLETE_ATTACHMENT;
        if (samples && s != samples) return GL_FRAMEBUFFER_INCOMPLETE_MULTISAMPLE;
        samples = s;
    }
    if (!any) return GL_FRAMEBUFFER_INCOMPLETE_MISSING_ATTACHMENT;
    if (f->depth.kind && f->stencil.kind && (depth_fmt == F_D32FS8 || stencil_fmt == F_D32FS8) && !att_same(f->depth, f->stencil))
        return GL_FRAMEBUFFER_UNSUPPORTED;
    return GL_FRAMEBUFFER_COMPLETE;
}
GL(glCheckFramebufferStatus, GLenum, GLenum target) {
    if (!fb_target_valid(target)) { gl_error(GL_INVALID_ENUM); return 0; }
    return fb_check_status(target == GL_READ_FRAMEBUFFER ? S.read_fb : S.fb);
}
GL(glCheckNamedFramebufferStatus, GLenum, GLuint fb, GLenum target) {
    if (!fb_target_valid(target)) { gl_error(GL_INVALID_ENUM); return 0; }
    if (fb) {
        fb_t *f = fb_of(fb);
        if (!f || !f->bound) { gl_error(GL_INVALID_OPERATION); return 0; }
    }
    return fb_check_status(fb);
}
static int color_index(GLuint fb, GLenum buffer) {
    if (!buffer) return 0;   // GL_NONE
    if (fb) return buffer >= GL_COLOR_ATTACHMENT0 && buffer < GL_COLOR_ATTACHMENT0 + NGL_COLORS ? (int)(buffer - GL_COLOR_ATTACHMENT0 + 1) : -1;
    return buffer == GL_BACK || buffer == GL_FRONT || (buffer >= 0x400 && buffer <= 0x403) ? 1 : -1;   /*r70*/
}
GLB(glDrawBuffers, void, GLsizei n, const GLenum *b) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(r132_bytes(n,sizeof *b,1<<20)); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, b, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 b = (__typeof__(b))r132_s0.host;

    if (n < 0 || n > NGL_COLORS || (n && !b)) { gl_error(GL_INVALID_VALUE); return; }   /*r71*/
    uint8_t draw[NGL_COLORS] = {0}; unsigned used = 0;
    for (GLsizei i = 0; i < n; i++) {
        GLenum buf = b[i] == 0x406 || b[i] == 0x407 ? GL_BACK : b[i];   /*r70*/
        int index = !S.fb && buf == GL_FRONT_AND_BACK ? 1 : color_index(S.fb, buf);
        if (index < 0 || (index && ((!S.fb && i) || (used & (1u << index))))) { gl_error(GL_INVALID_OPERATION); return; }
        draw[i] = (uint8_t)index; used |= 1u << index;
    }
    fb_t *f = fb_of(S.fb);
    GLenum window_draw = n ? b[0] : 0;
    if (f ? !memcmp(f->draw, draw, sizeof draw) : S.default_draw == window_draw) return;
    if (g_pend_clear.fb == S.fb) clears_flush();
    if (P.open && P.fb == S.fb) pass_end();
    if (f) { memcpy(f->draw, draw, sizeof draw); f->gen++; }
    else S.default_draw = window_draw;
}
GLB(glDrawBuffer, void, GLenum b) { h_glDrawBuffers(1, &b); }
GL(glReadBuffer, void, GLenum b) {
    if (b == 0x406) b = 0x400; else if (b == 0x407) b = 0x401;   /*r70*/
    int index = color_index(S.read_fb, b);
    if (index < 0) { gl_error(GL_INVALID_OPERATION); return; }
    fb_t *f = fb_of(S.read_fb);
    if (f) f->read = (uint8_t)index;
    else { S.default_read = (uint8_t)index; S.default_read_e = b; }   /* r70 */
}
static int inval_ok(GLenum target, GLsizei n, const GLenum *att) {   /*r71*/
    if (!fb_target_valid(target)) { gl_error(GL_INVALID_ENUM); return 0; }
    if (n < 0 || (n && !att)) { gl_error(GL_INVALID_VALUE); return 0; }
    GLuint fb = target == GL_READ_FRAMEBUFFER ? S.read_fb : S.fb;
    for (GLsizei i = 0; i < n; i++) if (color_index(fb, att[i]) <= 0 && att[i] != GL_DEPTH_ATTACHMENT && att[i] != GL_STENCIL_ATTACHMENT && att[i] != GL_DEPTH_STENCIL_ATTACHMENT && att[i] != GL_DEPTH && att[i] != GL_STENCIL) { gl_error(GL_INVALID_ENUM); return 0; }
    return 1;
}
GL(glInvalidateFramebuffer, void, GLenum target, GLsizei n, const GLenum *att) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(r132_bytes(n,sizeof *att,1<<20)); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, att, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 att = (__typeof__(att))r132_s0.host;
 (void)inval_ok(target, n, att); }   /*r71: contents kept*/
GL(glInvalidateSubFramebuffer, void, GLenum target, GLsizei n, const GLenum *att, GLint x, GLint y, GLsizei w, GLsizei h) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(r132_bytes(n,sizeof *att,1<<20)); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, att, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 att = (__typeof__(att))r132_s0.host;
 (void)x; (void)y; if (w < 0 || h < 0) { gl_error(GL_INVALID_VALUE); return; } (void)inval_ok(target, n, att); }   /*r71*/
GL(glInvalidateTexImage, void, GLuint texture, GLint level) { tex_t *t = tex_of(texture); if (!t || !t->target) { gl_error(GL_INVALID_OPERATION); return; } if (level < 0 || level >= MAXLV) gl_error(GL_INVALID_VALUE); }   /*r71*/
GL_SPLIT_STACK(glInvalidateTexSubImage, void, 0, /* r207 (02-3): 8 args sin pila */ GLuint texture, GLint level, GLint x, GLint y, GLint z, GLsizei w, GLsizei h, GLsizei d) { tex_t *t = tex_of(texture); if (!t || !t->target) { gl_error(GL_INVALID_OPERATION); return; } if (level < 0 || level >= MAXLV || x < 0 || y < 0 || z < 0 || w < 0 || h < 0 || d < 0) gl_error(GL_INVALID_VALUE); }   /*r73*/
GL(glInvalidateBufferData, void, GLuint buffer) { buf_t *b = buf_of(buffer); if (!b || !b->created) gl_error(GL_INVALID_OPERATION); }   /*r71*/
GL(glInvalidateBufferSubData, void, GLuint buffer, GLintptr off, GLsizeiptr len) { buf_t *b = buf_of(buffer); if (!b || !b->created) { gl_error(GL_INVALID_OPERATION); return; } if (off < 0 || len < 0 || (size_t)off > b->size || (size_t)len > b->size - (size_t)off) gl_error(GL_INVALID_VALUE); }   /*r71*/
GL(glDiscardFramebufferEXT, void, GLenum target, GLsizei n, const GLenum *att) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(r132_bytes(n,sizeof *att,1<<20)); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, att, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 att = (__typeof__(att))r132_s0.host;
 (void)inval_ok(target, n, att); }   /*r73*/
GL(glGenRenderbuffers, void, GLsizei n, GLuint *out) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(r132_bytes(n,sizeof *out,1<<20)); if (r132_n0 < 0 || !r132_snap_outz(&r132_s0, out, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 out = (__typeof__(out))r132_s0.host;
 if (!GEN_OK(n,out)) return; for (GLsizei i = 0; i < n; i++) out[i] = rb_new(); }
GL(glCreateRenderbuffers, void, GLsizei n, GLuint *out) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(r132_bytes(n,sizeof *out,1<<20)); if (r132_n0 < 0 || !r132_snap_outz(&r132_s0, out, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 out = (__typeof__(out))r132_s0.host;
   /* r64 */
    if (!GEN_OK(n,out)) return;
    for (GLsizei i = 0; i < n; i++) { out[i] = rb_new(); if (out[i]) rb_of(out[i])->bound = 1; }
}
GLB(glDeleteRenderbuffers, void, GLsizei n, const GLuint *r) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(r132_bytes(n,sizeof *r,1<<20)); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, r, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 r = (__typeof__(r))r132_s0.host;

    if (!DEL_OK(n,r)) return;
    // OpenGL §5.1.2–3 / §9.2.3–4: unbind from GL_RENDERBUFFER and detach from currently bound draw/read FBOs;
    // other shared contexts and unbound FBOs retain the renderbuffer until replaced or destroyed.
    for (GLsizei i = 0; i < n; i++) {
        rb_t *x = rb_of(r[i]); if (!x) continue;
        g_rbs[r[i]] = NULL; name_release(NAME_TAB(g_rbs, g_nrbs, g_caprbs), r[i]);
        if (S.rb.obj == x) rb_bind_set(&S.rb, 0, NULL);
        if (S.fb) fb_detach_obj(S.fb, 2, x);
        if (S.read_fb && S.read_fb != S.fb) fb_detach_obj(S.read_fb, 2, x);
        rb_release(x);
    }
}
GL(glBindRenderbuffer, void, GLenum target, GLuint r) {   // a name glGenRenderbuffers never gave is made at its first bind, as glBindFramebuffer's
    if (target != GL_RENDERBUFFER) { gl_error(GL_INVALID_ENUM); return; }   /* r70 */
    rb_t *x = rb_of(r);
    if (r && !x) { if (r > 1u << 20) { RED1("glBindRenderbuffer of name %u", r); return; } x = rb_at(r); if (!x) return; }   /* r254 (03-3): idem glBindTexture */
    if (x) x->bound = 1;
    rb_bind_set(&S.rb, r, x);
}
GL(glIsRenderbuffer, uint32_t, GLuint r) { rb_t *rb = rb_of(r); return rb && rb->bound; }
static void rb_storage(GLenum ifmt, GLsizei w, GLsizei h, GLsizei samples);
GLB(glRenderbufferStorageMultisample, void, GLenum target, GLsizei samples, GLenum ifmt, GLsizei w, GLsizei h) {
    if (target != GL_RENDERBUFFER) { gl_error(GL_INVALID_ENUM); return; }   /*r71*/
    if (samples < 0) { gl_error(GL_INVALID_VALUE); return; }
    rb_storage(ifmt, w, h, samples);   /* r60: antes nacía con 1 muestra y MAX_SAMPLES decía 8 */
}
GL(glGetRenderbufferParameteriv, void, GLenum target, GLenum p, GLint *v) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *v); if (r132_n0 < 0 || !r132_snap_outz(&r132_s0, v, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 v = (__typeof__(v))r132_s0.host;

    if (!OUT_OK(v)) return;   /*r72*/
    if (target != GL_RENDERBUFFER) { gl_error(GL_INVALID_ENUM); return; }
    rb_t *r = S.rb.obj;
    if (!r) { gl_error(GL_INVALID_OPERATION); return; }
    switch (p) {
        case GL_RENDERBUFFER_SAMPLES: { id<MTLTexture> tex = r->tex; NSUInteger sc = tex ? tex.sampleCount : 0; *v = sc > 1 ? (GLint)sc : 0; return; }   /* r60; r170 (02-6): r->tex/sampleCount dos veces (r ya validado arriba) */
        case GL_RENDERBUFFER_WIDTH: *v = r ? (GLint)r->w : 0; return;
        case GL_RENDERBUFFER_HEIGHT: *v = r ? (GLint)r->h : 0; return;
        case GL_RENDERBUFFER_INTERNAL_FORMAT: *v = r && r->ifmt ? r->ifmt : g_ctx_es ? GL_RGBA4 : GL_RGBA; return;
        case 0x8d50: case 0x8d51: case 0x8d52: case 0x8d53: case 0x8d54: case 0x8d55:
            *v = r && r->w ? g_format_bits[r->fmt][p - 0x8d50] : 0; return;   // RED_SIZE through STENCIL_SIZE
    }
    gl_error(GL_INVALID_ENUM); RED1("glGetRenderbufferParameteriv(%#x) not implemented", p); *v = 0;   /*r71*/
}
/* r60: glGetInternalformativ es core desde GL 4.2 y la versión anunciada
 * es 4.5, pero no existía: eglGetProcAddress devolvía nulo y el guest que
 * pregunta las muestras de un formato (sin comprobar nulo, es core)
 * saltaba a la dirección 0. Igual los demás core sin implementar de abajo:
 * RED y error en vez de un salto a 0. */
/* r203 (02-1..02-10): ARB_internalformat_query2 entero
 * (core 4.3, la version anunciada es 4.5). Antes solo
 * RENDERBUFFER y una docena de pnames; el resto caia a
 * INVALID_ENUM y dos familias devolvian el tipo de valor
 * equivocado (booleano donde va FULL_SUPPORT/NONE,
 * conteo donde va TRUE/FALSE). FULL=0x82b7, NONE=0. */
static int ifmt_is_uint(int f) {
    return f == F_R16UI || f == F_RG32UI || f == F_RGBA32UI;
}
static int ifmt_is_float(int f) {
    return (f >= F_RGBA16F && f <= F_RG11B10F) || f == F_BC6S ||
           f == F_BC6U;
}
static int ifmt_is_srgb(int f) {
    return f == F_SRGBA8 || f == F_BC1_SRGB || f == F_BC2_SRGB ||
           f == F_BC3_SRGB || f == F_BC7_SRGB || f == F_ETC2_SRGB8 ||
           f == F_ETC2_SRGB8A1 || f == F_EAC_SRGBA8 ||
           f == F_ASTC4_SRGB;
}
static GLint ifmt_comp_type(int f, int comp) {
    if (!g_format_bits[f][comp]) return 0;   // NONE
    if (comp == 5 || ifmt_is_uint(f)) return GL_UNSIGNED_INT;
    if (comp == 4)
        return f == F_D32F || f == F_D32FS8 ? GL_FLOAT : 0x8c17;
    if (ifmt_is_float(f)) return GL_FLOAT;
    if (f == F_BC4S || f == F_BC5S || f == F_EAC_R11S ||
        f == F_EAC_RG11S)
        return 0x8f9c;   // SIGNED_NORMALIZED
    return 0x8c17;       // UNSIGNED_NORMALIZED
}
static void ifmt_pixel(int f, GLint *format, GLint *type) {
    *format = 0; *type = 0;
    switch (f) {
        case F_RGBA8: case F_SRGBA8:
            *format = GL_RGBA; *type = GL_UNSIGNED_BYTE; return;
        case F_BGRA8:
            *format = GL_BGRA; *type = GL_UNSIGNED_BYTE; return;
        case F_R8: *format = GL_RED; *type = GL_UNSIGNED_BYTE; return;
        case F_RG8: *format = GL_RG; *type = GL_UNSIGNED_BYTE; return;
        case F_L8:
            *format = GL_LUMINANCE; *type = GL_UNSIGNED_BYTE; return;
        case F_A8:
            *format = GL_ALPHA; *type = GL_UNSIGNED_BYTE; return;
        case F_LA8:
            *format = GL_LUMINANCE_ALPHA;
            *type = GL_UNSIGNED_BYTE; return;
        case F_RGBA16F:
            *format = GL_RGBA; *type = GL_HALF_FLOAT; return;
        case F_RGBA32F: *format = GL_RGBA; *type = GL_FLOAT; return;
        case F_R16F: *format = GL_RED; *type = GL_HALF_FLOAT; return;
        case F_RG16F: *format = GL_RG; *type = GL_HALF_FLOAT; return;
        case F_R32F: *format = GL_RED; *type = GL_FLOAT; return;
        case F_RG32F: *format = GL_RG; *type = GL_FLOAT; return;
        case F_RG11B10F:
            *format = GL_RGB; *type = 0x8c3b; return;
        case F_RGB10A2:
            *format = GL_RGBA; *type = 0x8368; return;
        case F_RGBA16:
            *format = GL_RGBA; *type = GL_UNSIGNED_SHORT; return;
        case F_RG16:
            *format = GL_RG; *type = GL_UNSIGNED_SHORT; return;
        case F_D16:
            *format = GL_DEPTH_COMPONENT;
            *type = GL_UNSIGNED_SHORT; return;
        case F_D32F:
            *format = GL_DEPTH_COMPONENT; *type = GL_FLOAT; return;
        case F_D32FS8:
            *format = GL_DEPTH_STENCIL; *type = 0x84fa; return;
        case F_S8:
            *format = 0x1901; *type = GL_UNSIGNED_BYTE; return;
        case F_R16UI:
            *format = GL_RED_INTEGER;
            *type = GL_UNSIGNED_SHORT; return;
        case F_RG32UI:
            *format = GL_RG_INTEGER;
            *type = GL_UNSIGNED_INT; return;
        case F_RGBA32UI:
            *format = GL_RGBA_INTEGER;
            *type = GL_UNSIGNED_INT; return;
        default: return;   // comprimido: NONE
    }
}
/* Dimensiones maximas por target, las anunciadas en
 * glGetIntegerv (16384 2D/cube/RB, 2048 3D/capas). */
static void ifmt_dims(GLenum target, int64_t d[4]) {
    d[0] = d[1] = d[2] = d[3] = 0;
    switch (target) {
        case GL_RENDERBUFFER: case GL_TEXTURE_2D:
        case GL_TEXTURE_CUBE_MAP: case 0x9100:
            d[0] = d[1] = 16384; return;
        case GL_TEXTURE_2D_ARRAY: case 0x9102:
            d[0] = d[1] = 16384; d[2] = d[3] = 2048; return;
        case GL_TEXTURE_3D:
            d[0] = d[1] = d[2] = 2048; return;
        case GL_TEXTURE_BUFFER:
            d[0] = (int64_t)texture_buffer_limit(); return;
        default: return;
    }
}
static int64_t ifmt_combined(GLenum target, int supported) {
    if (!supported) return 0;
    int64_t d[4]; ifmt_dims(target, d);
    int64_t n = d[0];
    if (d[1]) n *= d[1];
    if (target == GL_TEXTURE_CUBE_MAP) n *= 6;
    if (d[2] && target != GL_TEXTURE_CUBE_MAP) n *= d[2];
    if (target == 0x9100 || target == 0x9102)
        n *= gl_max_samples();
    return n;
}
GL(glGetInternalformativ, void, GLenum target, GLenum ifmt, GLenum p, GLsizei buf_size, GLint *params) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(r132_bytes(buf_size,sizeof *params,1<<20)); if (r132_n0 < 0 || !r132_snap_outz(&r132_s0, params, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 params = (__typeof__(params))r132_s0.host;

    if (buf_size < 0 || (buf_size && !params)) { gl_error(GL_INVALID_VALUE); return; }   /*r73*/
    /* r203 (02-1): los targets de textura de query2
     * daban INVALID_ENUM; solo RENDERBUFFER valia. Los
     * no implementados (1D, rectangle, cube array,
     * multisample) responden no soportado, sin error. */
    int tex_target = target == GL_TEXTURE_2D ||
                     target == GL_TEXTURE_2D_ARRAY ||
                     target == GL_TEXTURE_3D ||
                     target == GL_TEXTURE_CUBE_MAP ||
                     target == GL_TEXTURE_BUFFER;
    int known_target = tex_target || target == GL_RENDERBUFFER ||
                       target == 0xde0 || target == 0x8c18 ||
                       target == 0x84f5 || target == 0x9009 ||
                       target == 0x9100 || target == 0x9102;
    if (!known_target) { gl_error(GL_INVALID_ENUM); return; }
    if (!buf_size) return;
    int cv, f = fmt_pick((GLint)ifmt, GL_RGBA, GL_UNSIGNED_BYTE, &cv);
    int block = f >= 0 && g_fmt[f].kind == K_BLOCK;
    /* Comprimido solo como textura (no RB/buffer); el
     * resto de formatos en todo target implementado. */
    int supported = f >= 0 && (tex_target
        ? (!block || target != GL_TEXTURE_BUFFER)
        : target == GL_RENDERBUFFER && !block);
    int color = supported && g_fmt[f].kind == K_COL;
    int depth = supported && g_format_bits[f][4] > 0;
    int stencil = supported && g_format_bits[f][5] > 0;
    int renderable = supported && !block;
    const GLint FULL = 0x82b7;
    switch (p) {
        case 0x826f:   // INTERNALFORMAT_SUPPORTED
            params[0] = supported; return;
        case 0x8270:   // INTERNALFORMAT_PREFERRED (r200 02-4)
            params[0] = supported ? (GLint)ifmt : 0; return;
        case 0x8271: case 0x8272: case 0x8273:
        case 0x8274: case 0x8275: case 0x8276:
            params[0] = supported ? g_format_bits[f][p - 0x8271] : 0;
            return;
        case 0x8277:   // INTERNALFORMAT_SHARED_SIZE (02-2)
            params[0] = 0; return;   // sin canal compartido servido
        case 0x8278: case 0x8279: case 0x827a:
        case 0x827b: case 0x827c: case 0x827d:
            /* r203 (02-2): *_TYPE caian a INVALID_ENUM. */
            params[0] = supported
                ? ifmt_comp_type(f, (int)(p - 0x8278)) : 0;
            return;
        case 0x827e: case 0x827f: case 0x8280: case 0x8281: {
            /* r203 (02-3): MAX_WIDTH/HEIGHT/DEPTH/LAYERS. */
            int64_t d[4]; ifmt_dims(target, d);
            params[0] = supported ? (GLint)d[p - 0x827e] : 0;
            return;
        }
        case 0x8282: {   // MAX_COMBINED_DIMENSIONS (02-4)
            int64_t n = ifmt_combined(target, supported);
            params[0] = n > INT_MAX ? INT_MAX : (GLint)n;
            return;
        }
        case 0x8283: case 0x8284: case 0x8285:
            /* r203 (02-5): es TRUE/FALSE, no el conteo de
             * componentes que r201 devolvia (RGBA daba 4). */
            params[0] = p == 0x8283 ? color
                        : p == 0x8284 ? depth : stencil;
            return;
        case 0x8286: case 0x8287: case 0x8288:
            params[0] = p == 0x8286 ? color && !block
                        : p == 0x8287 ? depth : stencil;
            return;
        case 0x8289: case 0x828a:
            /* r203 (02-5): FRAMEBUFFER_RENDERABLE es
             * FULL_SUPPORT/NONE (r202 daba 1) y _LAYERED
             * caia a INVALID_ENUM; capas solo 2D array/3D. */
            params[0] = renderable && (p == 0x8289 ||
                target == GL_TEXTURE_2D_ARRAY ||
                target == GL_TEXTURE_3D) ? FULL : 0;
            return;
        case 0x828b: case 0x828c:
            /* r203 (02-6): FULL_SUPPORT/NONE, no booleano. */
            params[0] = (p == 0x828c ? renderable
                         : color && !block && !ifmt_is_uint(f))
                        ? FULL : 0;
            return;
        case 0x828d: case 0x828e: case 0x828f: case 0x8290:
        case 0x8291: case 0x8292: {
            /* r203 (02-6/02-7): READ_PIXELS_/TEXTURE_IMAGE_/
             * GET_TEXTURE_IMAGE_ FORMAT/TYPE. */
            GLint fmt = 0, ty = 0;
            int ok = (p <= 0x828e) ? renderable
                     : supported && !block &&
                       target != GL_RENDERBUFFER;
            if (ok) ifmt_pixel(f, &fmt, &ty);
            params[0] = (p & 1) ? fmt : ty;
            return;
        }
        case 0x8293:   // MIPMAP (02-8)
            params[0] = supported && tex_target &&
                        target != GL_TEXTURE_BUFFER;
            return;
        case 0x8294:   // MANUAL_GENERATE_MIPMAP
            params[0] = color && !block && tex_target &&
                        target != GL_TEXTURE_BUFFER ? FULL : 0;
            return;
        case 0x8295:   // AUTO_GENERATE_MIPMAP: core, no
            params[0] = 0; return;
        case 0x8296:   // COLOR_ENCODING
            /* r203 (02-8): sin color o no soportado es
             * NONE, no LINEAR como daba r202. */
            params[0] = !color ? 0
                        : ifmt_is_srgb(f) ? 0x8c40 : 0x2601;
            return;
        case 0x8297: case 0x8298:
            /* SRGB_READ/WRITE: FULL/NONE (r202 booleano). */
            params[0] = color && ifmt_is_srgb(f) ? FULL : 0;
            return;
        case 0x829a:   // FILTER (02-9)
            params[0] = supported && tex_target &&
                        !ifmt_is_uint(f) &&
                        f != F_RGBA32F && f != F_R32F &&
                        f != F_RG32F ? FULL : 0;
            return;
        case 0x829b: case 0x829f:   // VERTEX/FRAGMENT_TEXTURE
            params[0] = supported && tex_target ? FULL : 0;
            return;
        case 0x829c: case 0x829d: case 0x829e: case 0x82a0:
            params[0] = 0; return;   // tess/geometry/compute: no hay
        case 0x82a1:   // TEXTURE_SHADOW
            params[0] = depth && tex_target ? FULL : 0; return;
        case 0x82a2:   // TEXTURE_GATHER
            params[0] = supported && tex_target &&
                        !ifmt_is_uint(f) && !stencil ? FULL : 0;
            return;
        case 0x82a3:   // TEXTURE_GATHER_SHADOW
            params[0] = depth && tex_target ? FULL : 0; return;
        case 0x82a4: case 0x82a5: case 0x82a6:
        case 0x82a7: case 0x82a8: case 0x82a9: case 0x82aa:
        case 0x90c7:
            /* r203 (02-10): image load/store no esta
             * implementado (glBindImageTexture lo dice). */
            params[0] = 0; return;
        case 0x82ac: case 0x82ad: case 0x82ae: case 0x82af:
            params[0] = 0; return;   // SIMULTANEOUS_*: no se declara
        case 0x86a1:   // TEXTURE_COMPRESSED
            params[0] = supported && block; return;
        case 0x82b1: case 0x82b2: case 0x82b3:
            /* BLOCK_WIDTH/HEIGHT/SIZE del formato. */
            params[0] = supported && block
                ? (p == 0x82b1 ? g_fmt[f].bw
                   : p == 0x82b2 ? g_fmt[f].bh : g_fmt[f].bytes)
                : 0;
            return;
        case 0x82b4:   // CLEAR_BUFFER
            params[0] = supported && !block ? FULL : 0; return;
        case 0x82b5: case 0x82b6:
            params[0] = 0; return;   // TEXTURE_VIEW: no implementado
        case 0x9380: {   // NUM_SAMPLE_COUNTS
            int n = 0;
            if (renderable && target == GL_RENDERBUFFER)
                for (int s = gl_max_samples(); s >= 1; s /= 2) n++;
            params[0] = n; return;
        }
        case 0x80a9: {   // SAMPLES, de mayor a menor
            int n = 0;
            if (renderable && target == GL_RENDERBUFFER)
                for (int s = gl_max_samples(); s >= 1 && n < buf_size; s /= 2) params[n++] = s == 1 ? 0 : s;
            return;
        }
    }
    RED1("glGetInternalformativ(%#x, %#x) not implemented", ifmt, p); gl_error(GL_INVALID_ENUM);
}
GL(glDispatchCompute, void, GLuint x, GLuint y, GLuint z) {
    if (x > 65535 || y > 65535 || z > 65535) { gl_error(GL_INVALID_VALUE); return; }   /*r72: MAX_COMPUTE_WORK_GROUP_COUNT*/
    RED1("glDispatchCompute(%u, %u, %u): compute shaders are not implemented", x, y, z); gl_error(GL_INVALID_OPERATION);
}
GL(glDispatchComputeIndirect, void, GLintptr off) {
    if (off < 0 || off % 4) { gl_error(GL_INVALID_VALUE); return; }   /*r72*/
    RED1("glDispatchComputeIndirect: compute shaders are not implemented"); gl_error(GL_INVALID_OPERATION);
}
GL(glBindImageTexture, void, GLuint unit, GLuint tex, GLint level, uint32_t layered, GLint layer, GLenum access, GLenum format) {
    (void)tex; (void)format;
    if (unit >= 8 || level < 0 || (!layered && layer < 0)) { gl_error(GL_INVALID_VALUE); return; }   /*r72: MAX_IMAGE_UNITS=8*/
    if (access != GL_READ_ONLY && access != GL_WRITE_ONLY && access != GL_READ_WRITE) { gl_error(GL_INVALID_ENUM); return; }
    RED1("glBindImageTexture: image load/store is not implemented"); gl_error(GL_INVALID_OPERATION);
}
/* r65: core ausentes de la clase 40: RED+error (o no-op exacto en
 * barreras que Metal ya ordena) en vez de salto a nulo. */
GL(glGetInternalformati64v, void, GLenum target, GLenum ifmt, GLenum p, GLsizei buf, int64_t *params) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(r132_bytes(buf,sizeof *params,1<<20)); if (r132_n0 < 0 || !r132_snap_outz(&r132_s0, params, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }   /* r192 (02-1): el generador dejo buf_size (el parametro es buf): no compilaba */
 params = (__typeof__(params))r132_s0.host;

    if (buf < 0) { gl_error(GL_INVALID_VALUE); return; }
    if (!buf || !params) return;
    /* r203 (02-4): MAX_COMBINED_DIMENSIONS pasa de 2^31
     * (2D array) y la via de 32 bits lo truncaba antes
     * de ensanchar; aqui se calcula en 64 bits. */
    if (p == 0x8282) {
        GLint sup = 0;
        h_glGetInternalformativ(target, ifmt, 0x826f, 1, &sup);
        params[0] = ifmt_combined(target, sup);
        return;
    }
    GLint tmp[64] = {0};
    GLsizei n = buf > 64 ? 64 : buf;
    h_glGetInternalformativ(target, ifmt, p, n, tmp);
    for (GLsizei i = 0; i < n; i++) params[i] = tmp[i];
}
GL(glFramebufferParameteri, void, GLenum target, GLenum p, GLint v) {
    if (target != GL_FRAMEBUFFER && target != GL_DRAW_FRAMEBUFFER && target != GL_READ_FRAMEBUFFER) { gl_error(GL_INVALID_ENUM); return; }   /*r72: target ignorado*/
    /* r199 (02-1): los defaults no se guardaban y el getter
     * devolvia siempre 0; un valor pasado de lo anunciado
     * (o FIXED_SAMPLE_LOCATIONS distinto de 0/1) se
     * aceptaba. Se guardan por framebuffer, como manda GL;
     * el framebuffer por defecto no tiene defaults. */
    if (p < 0x9314 || p > 0x9318) { RED1("glFramebufferParameteri(%#x) not implemented", p); gl_error(GL_INVALID_ENUM); return; }
    fb_t *f = fb_of(target == GL_READ_FRAMEBUFFER ? S.read_fb : S.fb);
    if (!f) { gl_error(GL_INVALID_OPERATION); return; }
    GLint lim = p <= 0x9315 ? 16384 : p == 0x9316 ? 2048 : p == 0x9317 ? gl_max_samples() : 1;
    if (v < 0 || v > lim) { gl_error(GL_INVALID_VALUE); return; }
    f->def[p - 0x9314] = v;
}
GL(glGetFramebufferParameteriv, void, GLenum target, GLenum p, GLint *v) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *v); if (r132_n0 < 0 || !r132_snap_outz(&r132_s0, v, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 v = (__typeof__(v))r132_s0.host;

    if (!OUT_OK(v)) return;   /*r72*/
    if (target != GL_FRAMEBUFFER && target != GL_DRAW_FRAMEBUFFER && target != GL_READ_FRAMEBUFFER) { gl_error(GL_INVALID_ENUM); return; }
    if (p >= 0x9314 && p <= 0x9318) {   /* r199 (02-1) */
        fb_t *f = fb_of(target == GL_READ_FRAMEBUFFER ? S.read_fb : S.fb);
        if (!f) { gl_error(GL_INVALID_OPERATION); return; }
        *v = f->def[p - 0x9314]; return;
    }
    /* r202 (02-6): SAMPLE_BUFFERS/SAMPLES/DOUBLEBUFFER/
     * STEREO/IMPLEMENTATION_COLOR_READ_* caian a
     * INVALID_ENUM pese a que glGetIntegerv los sirve para
     * la ventana; aqui salen de los attachments reales. */
    {
        GLuint fbn = target == GL_READ_FRAMEBUFFER ? S.read_fb : S.fb;
        fb_t *f = fb_of(fbn);
        if (fbn && !f) { gl_error(GL_INVALID_OPERATION); return; }
        int muestras = 0;
        if (f) {
            const att_t *atts[NGL_COLORS + 2];
            for (int i = 0; i < NGL_COLORS; i++) atts[i] = &f->col[i];
            atts[NGL_COLORS] = &f->depth; atts[NGL_COLORS + 1] = &f->stencil;
            for (int i = 0; i < NGL_COLORS + 2 && !muestras; i++) {
                id<MTLTexture> t = atts[i]->kind == 1 && atts[i]->tex
                    ? atts[i]->tex->tex
                    : atts[i]->kind == 2 && atts[i]->rb ? atts[i]->rb->tex : nil;
                if (t && t.sampleCount > 1) muestras = (int)t.sampleCount;
            }
        }
        switch (p) {
            case GL_SAMPLE_BUFFERS: *v = muestras > 0; return;
            case GL_SAMPLES: *v = muestras; return;
            case 0x0c32: *v = fbn == 0; return;   // DOUBLEBUFFER
            case 0x0c33: *v = 0; return;          // STEREO
            case 0x8b9b: *v = GL_RGBA; return;    // IMPLEMENTATION_COLOR_READ_FORMAT
            case 0x8b9a: *v = GL_UNSIGNED_BYTE; return;   // ..._TYPE
        }
    }
    RED1("glGetFramebufferParameteriv(%#x) not implemented", p); gl_error(GL_INVALID_ENUM);
}
GL(glNamedFramebufferParameteri, void, GLuint fb, GLenum p, GLint v) {
    if (fb && (!fb_of(fb) || !fb_of(fb)->bound)) { gl_error(GL_INVALID_OPERATION); return; }   /*r73*/
    { GLuint sv = S.fb; S.fb = fb; h_glFramebufferParameteri(GL_FRAMEBUFFER, p, v); S.fb = sv; }   /*r72*/
}
GL(glGetNamedFramebufferParameteriv, void, GLuint fb, GLenum p, GLint *v) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *v); if (r132_n0 < 0 || !r132_snap_outz(&r132_s0, v, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 v = (__typeof__(v))r132_s0.host;

    if (fb && (!fb_of(fb) || !fb_of(fb)->bound)) { gl_error(GL_INVALID_OPERATION); return; }   /*r73*/
    { GLuint sv = S.fb; S.fb = fb; h_glGetFramebufferParameteriv(GL_FRAMEBUFFER, p, v); S.fb = sv; }   /*r72*/
}
GL(glTexImage3DMultisample, void, GLenum target, GLsizei samples, GLenum ifmt, GLsizei w, GLsizei h, GLsizei d, uint32_t fixed) {
    (void)ifmt; (void)fixed;
    if (target != 0x9102) { gl_error(GL_INVALID_ENUM); return; }   /*r72: TEXTURE_2D_MULTISAMPLE_ARRAY*/
    if (samples < 0 || w < 0 || h < 0 || d < 0 || w > 16384 || h > 16384) { gl_error(GL_INVALID_VALUE); return; }
    RED1("glTexImage3DMultisample: multisampled textures are not implemented (renderbuffers are)"); gl_error(GL_INVALID_OPERATION);
}
GL(glTexStorage3DMultisample, void, GLenum target, GLsizei samples, GLenum ifmt, GLsizei w, GLsizei h, GLsizei d, uint32_t fixed) {
    (void)ifmt; (void)fixed;
    if (target != 0x9102) { gl_error(GL_INVALID_ENUM); return; }   /*r72: TEXTURE_2D_MULTISAMPLE_ARRAY*/
    if (samples < 0 || w < 0 || h < 0 || d < 0 || w > 16384 || h > 16384) { gl_error(GL_INVALID_VALUE); return; }
    RED1("glTexStorage3DMultisample: multisampled textures are not implemented (renderbuffers are)"); gl_error(GL_INVALID_OPERATION);
}
GL(glPatchParameteri, void, GLenum p, GLint v) {
    if (p != 0x8e72) { gl_error(GL_INVALID_ENUM); return; }   /*r72: PATCH_VERTICES*/
    if (v < 1 || v > 32) { gl_error(GL_INVALID_VALUE); return; }
    RED1("glPatchParameteri(%#x): tessellation is not implemented", p); gl_error(GL_INVALID_OPERATION);
}
GL(glPatchParameterfv, void, GLenum p, const GLfloat *v) {
    if (p != 0x8e73 && p != 0x8e74) { gl_error(GL_INVALID_ENUM); return; }   /*r72*/
    if (!OUT_OK(v)) return;
    RED1("glPatchParameterfv(%#x): tessellation is not implemented", p); gl_error(GL_INVALID_OPERATION);
}
GL(glProvokingVertex, void, GLenum mode) {
    if (mode == 0x8e4d) return;   // FIRST_VERTEX_CONVENTION: el que Metal usa
    if (mode != 0x8e4e) { gl_error(GL_INVALID_ENUM); return; }   /*r72: invalido era INVALID_OPERATION*/
    RED1("glProvokingVertex(LAST): Metal uses the first vertex"); gl_error(GL_INVALID_OPERATION);
}
GL(glTextureBarrier, void, void) {}   // Metal ordena el pass siguiente tras el anterior
GL(glBlendBarrier, void, void) {}
GL(glPrimitiveBoundingBox, void, GLfloat x0, GLfloat y0, GLfloat z0, GLfloat w0, GLfloat x1, GLfloat y1, GLfloat z1, GLfloat w1) {
    (void)x0; (void)y0; (void)z0; (void)w0; (void)x1; (void)y1; (void)z1; (void)w1;   // solo culling de teselación
}
GL(glTexImage2DMultisample, void, GLenum target, GLsizei samples, GLenum ifmt, GLsizei w, GLsizei h, uint32_t fixed) {
    (void)ifmt; (void)fixed;
    if (target != 0x9100) { gl_error(GL_INVALID_ENUM); return; }   /*r72*/
    if (samples < 0 || w < 0 || h < 0 || w > 16384 || h > 16384) { gl_error(GL_INVALID_VALUE); return; }
    RED1("glTexImage2DMultisample: multisampled textures are not implemented (renderbuffers are)"); gl_error(GL_INVALID_OPERATION);
}
GL(glTexStorage2DMultisample, void, GLenum target, GLsizei samples, GLenum ifmt, GLsizei w, GLsizei h, uint32_t fixed) {
    (void)ifmt; (void)fixed;
    if (target != 0x9100) { gl_error(GL_INVALID_ENUM); return; }   /*r72*/
    if (samples < 0 || w < 0 || h < 0 || w > 16384 || h > 16384) { gl_error(GL_INVALID_VALUE); return; }
    RED1("glTexStorage2DMultisample: multisampled textures are not implemented (renderbuffers are)"); gl_error(GL_INVALID_OPERATION);
}
static void rb_storage(GLenum ifmt, GLsizei w, GLsizei h, GLsizei samples) {
    rb_t *r = S.rb.obj;
    int cv, f = fmt_pick((GLint)ifmt, GL_RGBA, GL_UNSIGNED_BYTE, &cv);
    if (!r) { gl_error(GL_INVALID_OPERATION); return; }   /*r71*/
    if (w <= 0 || h <= 0 || w > 16384 || h > 16384) { gl_error(GL_INVALID_VALUE); return; }   /*r71*/
    if (f < 0) { RED1("glRenderbufferStorage(%#x, %dx%d) not implemented", ifmt, w, h); return; }   /* r47: dims sin cota al descriptor (tex_storage sí capaba a 16384) */
    /* r60: muestras pedidas, bajadas a lo que el device tiene (gemelo VK
     * r58); un formato bloque no puede ser multisample ni render target. */
    int ms = samples > 1 && g_fmt[f].kind != K_BLOCK ? samples : 1;
    { int mx = gl_max_samples(); if (ms > mx) ms = mx; }   /* r183 (02-6) */
    while (ms > 1 && ![g_dev supportsTextureSampleCount:(NSUInteger)ms]) ms--;
    @autoreleasepool {
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:g_fmt[f].pf width:w height:h mipmapped:NO];
        td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead; td.storageMode = MTLStorageModePrivate;
        if (ms > 1) { td.textureType = MTLTextureType2DMultisample; td.sampleCount = (NSUInteger)ms; }
        r->linear_rt = nil; r->tex = [g_dev newTextureWithDescriptor:td]; r->fmt = f; r->ifmt = (GLint)ifmt; r->w = w; r->h = h; r->gen++;
    }
    /* r230 (02-1): textura nil (OOM) se anunciaba como creada y
     * sin GL error: el guest dibujaba a un attachment incompleto
     * creyendo que el storage existia, al reves que tex_make. */
    if (!r->tex) { RED1("renderbuffer %dx%d %s could not be made", w, h, g_fmt[f].name); gl_error(GL_OUT_OF_MEMORY); return; }
    OLOG("renderbuffer %u: %dx%d %s samples %d", S.rb.name, w, h, g_fmt[f].name, ms);
}
GLB(glRenderbufferStorage, void, GLenum target, GLenum ifmt, GLsizei w, GLsizei h) {
    if (target != GL_RENDERBUFFER) { gl_error(GL_INVALID_ENUM); return; } rb_storage(ifmt, w, h, 0);   /*r71*/
}
static int att_same(att_t a, att_t b) { return a.kind == b.kind && a.name == b.name && a.level == b.level && a.face == b.face && a.tex == b.tex && a.rb == b.rb; }
static void fb_attach_obj(GLuint fb, GLenum attachment, int kind, GLuint name, int level, int face, int dsa) {
    fb_t *f = fb_of(fb);
    if (!f || (dsa && !f->bound)) {
        gl_error(GL_INVALID_OPERATION);   /*r73*/
        return;
    }
    int both = attachment == GL_DEPTH_STENCIL_ATTACHMENT;
    int col = color_index(fb, attachment);
    att_t *slot = col > 0 ? &f->col[col - 1] : attachment == GL_STENCIL_ATTACHMENT ? &f->stencil :
                  attachment == GL_DEPTH_ATTACHMENT || both ? &f->depth : NULL;
    if (!slot) {
        gl_error(GL_INVALID_ENUM);   /*r73*/
        return;
    }
    att_t a = {0};
    if (name) {
        tex_t *t = kind == 1 ? tex_of(name) : NULL;
        rb_t *r = kind == 2 ? rb_of(name) : NULL;
        if ((kind == 1 && !t) || (kind == 2 && !r)) {
            gl_error(GL_INVALID_OPERATION);
            return;
        }
        /* r44: las vías no-DSA guardaban nivel/cara sin validar (la DSA sí); shift UB / descriptor
         * Metal enorme al usarlos. GL: INVALID_VALUE y el attachment queda como estaba. */
        if (kind == 1 && (level < 0 || level >= MAXLV || face < 0 || face >= 2048)) {
            gl_error(GL_INVALID_VALUE);
            return;
        }
        a = (att_t){kind, name, level, face, t, r};
    }
    if (att_same(*slot, a) && (!both || att_same(f->stencil, a))) return;
    // A pending clear addresses the images that were attached at glClear, even when the framebuffer name stays bound.
    if (g_pend_clear.bits && g_pend_clear.fb == fb) clears_flush();
    att_set(slot, a);
    if (both) att_set(&f->stencil, a);
    f->gen++;
}
static void fb_attach(GLenum target, GLenum attachment, int kind, GLuint name, int level, int face) {
    if (!fb_target_valid(target)) { gl_error(GL_INVALID_ENUM); return; }   /*r71*/
    fb_attach_obj(target == GL_READ_FRAMEBUFFER ? S.read_fb : S.fb, attachment, kind, name, level, face, 0);
}
GLB(glFramebufferTexture1D, void, GLenum target, GLenum att, GLenum textarget, GLuint t, GLint level) {
    if (textarget != 0xde0) { gl_error(GL_INVALID_ENUM); return; }   /*r73*/
    if (t && level < 0) { gl_error(GL_INVALID_VALUE); return; }   /*r73*/
    if (!t) { fb_attach(target, att, 1, 0, 0, 0); return; }
    RED1("glFramebufferTexture1D(%#x, %#x, %u, %d) not implemented", target, att, t, level);
    gl_error(GL_INVALID_OPERATION);
}
GLB(glFramebufferTexture2D, void, GLenum target, GLenum att, GLenum textarget, GLuint t, GLint level) {
    if (textarget != GL_TEXTURE_2D && !(textarget >= GL_TEXTURE_CUBE_MAP_POSITIVE_X && textarget <= GL_TEXTURE_CUBE_MAP_NEGATIVE_Z)) { gl_error(GL_INVALID_ENUM); return; }   /*r71: textarget invalido = cubo*/
    int face = textarget >= GL_TEXTURE_CUBE_MAP_POSITIVE_X && textarget <= GL_TEXTURE_CUBE_MAP_NEGATIVE_Z ? (int)(textarget - GL_TEXTURE_CUBE_MAP_POSITIVE_X) : 0;
    tex_t *x = tex_of(t); if (x && !x->target) tex_init_params(x, textarget == GL_TEXTURE_2D ? GL_TEXTURE_2D : GL_TEXTURE_CUBE_MAP);
    fb_attach(target, att, 1, t, level, face);
}
// A layer of an array texture or a slice of a 3D one
GLB(glFramebufferTextureLayer, void, GLenum target, GLenum att, GLuint t, GLint level, GLint layer) { fb_attach(target, att, 1, t, level, layer); }
GLB(glFramebufferTexture3D, void, GLenum target, GLenum att, GLenum textarget, GLuint t, GLint level, GLint z) { if (textarget != GL_TEXTURE_3D) { gl_error(GL_INVALID_ENUM); return; } fb_attach(target, att, 1, t, level, z); }   /*r73*/
GLB(glFramebufferRenderbuffer, void, GLenum target, GLenum att, GLenum rbt, GLuint r) { if (rbt != GL_RENDERBUFFER) { gl_error(GL_INVALID_ENUM); return; } fb_attach(target, att, 2, r, 0, 0); }   /*r71*/
GLB(glNamedFramebufferTexture, void, GLuint fb, GLenum att, GLuint t, GLint level) {
    fb_t *f = fb_of(fb);
    if (!f || !f->bound) { gl_error(GL_INVALID_OPERATION); return; }
    if (t) {
        tex_t *x = tex_of(t);
        if (!x || !x->target) { gl_error(GL_INVALID_VALUE); return; }
        if (x->target == GL_TEXTURE_BUFFER) { gl_error(GL_INVALID_OPERATION); return; }
        if (level < 0 || level >= MAXLV) { gl_error(GL_INVALID_VALUE); return; }
    }
    fb_attach_obj(fb, att, 1, t, t ? level : 0, 0, 1);
}

GL(glGetFramebufferAttachmentParameteriv, void, GLenum target, GLenum attachment, GLenum p, GLint *v) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *v); if (r132_n0 < 0 || !r132_snap_outz(&r132_s0, v, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 v = (__typeof__(v))r132_s0.host;

    if (!OUT_OK(v)) return;   /*r72*/
    if (target != GL_FRAMEBUFFER && target != GL_DRAW_FRAMEBUFFER && target != GL_READ_FRAMEBUFFER) { gl_error(GL_INVALID_ENUM); return; }
    GLuint fb = target == GL_READ_FRAMEBUFFER ? S.read_fb : S.fb;
    int format = -1, kind = 0, stencil = attachment == GL_STENCIL || attachment == GL_STENCIL_ATTACHMENT;
    const att_t *a = NULL;
    if (!fb) {
        kind = 0x8218;   // FRAMEBUFFER_DEFAULT
        if (attachment == GL_DEPTH || attachment == GL_STENCIL) format = F_D32FS8;
        else if (attachment == GL_FRONT || attachment == GL_BACK || attachment == 0x400 || attachment == 0x402) format = F_SRGBA8;
        else { gl_error(GL_INVALID_ENUM); return; }
    } else {
        fb_t *f = fb_of(fb);
        if (!f) { gl_error(GL_INVALID_OPERATION); return; }
        int col = color_index(fb, attachment);
        if (col > 0) a = &f->col[col - 1];
        else if (attachment == GL_DEPTH_ATTACHMENT) a = &f->depth;
        else if (attachment == GL_STENCIL_ATTACHMENT) a = &f->stencil;
        else if (attachment == GL_DEPTH_STENCIL_ATTACHMENT && att_same(f->depth, f->stencil)) a = &f->depth;
        else { gl_error(attachment == GL_DEPTH_STENCIL_ATTACHMENT ? GL_INVALID_OPERATION : GL_INVALID_ENUM); return; }
        if (a->kind == 1) { tex_t *t = a->tex; if (t) { kind = 0x1702; format = t->fmt; } }   // TEXTURE
        else if (a->kind == 2) { rb_t *r = a->rb; if (r) { kind = GL_RENDERBUFFER; format = r->fmt; } }
    }
    if (p == 0x8cd0) { *v = kind; return; }   // OBJECT_TYPE
    /* r202 (02-1): en el framebuffer por defecto (a nulo)
     * OBJECT_NAME/LAYERED caian a INVALID_ENUM en vez de
     * 0, y TEXTURE_LEVEL/FACE/LAYER sobre renderbuffer o
     * defecto daban INVALID_ENUM en vez de
     * INVALID_OPERATION. */
    if (p == 0x8cd1) { *v = a && kind ? (GLint)a->name : 0; return; }   // OBJECT_NAME
    if (p == 0x8cd2) {
        if (kind != 0x1702) { gl_error(GL_INVALID_OPERATION); return; }
        *v = a->level; return;
    }   // TEXTURE_LEVEL
    /* r200 (02-8): TEXTURE_CUBE_MAP_FACE/TEXTURE_LAYER/
     * LAYERED caian a INVALID_ENUM con OBJECT_TYPE/NAME/
     * LEVEL servidos; la cara/capa ya vive en att_t.face.
     * LAYERED es 0: glFramebufferTexture adjunta la capa 0
     * (no hay adjunto por capas en esta capa). */
    if (p == 0x8cd3) {
        if (kind != 0x1702) { gl_error(GL_INVALID_OPERATION); return; }
        *v = a->tex && a->tex->target == GL_TEXTURE_CUBE_MAP
            ? GL_TEXTURE_CUBE_MAP_POSITIVE_X + a->face : 0;
        return;
    }
    if (p == 0x8cd4) {
        if (kind != 0x1702) { gl_error(GL_INVALID_OPERATION); return; }
        *v = a->tex && (a->tex->target == GL_TEXTURE_2D_ARRAY ||
                        a->tex->target == GL_TEXTURE_3D)
            ? a->face : 0;
        return;
    }
    if (p == 0x8da7) { *v = 0; return; }   // LAYERED
    if (format < 0) { gl_error(GL_INVALID_OPERATION); return; }
    if (p >= 0x8212 && p <= 0x8217) {   // RED_SIZE through STENCIL_SIZE
        *v = !fb && p == 0x8216 && attachment == GL_DEPTH ? WIN_DEPTH_BITS : g_format_bits[format][p - 0x8212];
        return;
    }
    if (p == 0x8210) { *v = format == F_SRGBA8 ? 0x8c40 : GL_LINEAR; return; }   // COLOR_ENCODING, SRGB
    if (p == 0x8211) {   // COMPONENT_TYPE
        int floating = (format >= F_RGBA16F && format <= F_RG11B10F) || format == F_D32F || (fb && format == F_D32FS8);
        *v = stencil || color_is_uint(g_fmt[format].pf) ? GL_UNSIGNED_INT : floating ? GL_FLOAT : 0x8c17;   // UNSIGNED_NORMALIZED
        return;
    }
    gl_error(GL_INVALID_ENUM);
}
// A framebuffer's colour image: the texture, its level and its slice (a cube face or an array layer) or 3D slice
static id<MTLTexture> fb_color(GLuint fb, int draw, int *level, int *slice) {
    *level = *slice = 0;
    if (!fb) {
        if (draw < 0 ? !S.default_read : draw || !S.default_draw) return nil;
        if (!g_win.made) { int w, h; dm_vi_layer_size(&w, &h); win_make(w > 0 ? w : 1280, h > 0 ? h : 720); }
        return g_win.col[g_win.cur];
    }
    fb_t *f = fb_of(fb); uint64_t g = 0;
    if (!f) return nil;
    int index = draw < 0 ? f->read : f->draw[draw];
    if (!index) return nil;
    const att_t *a = &f->col[index - 1];
    *level = a->level; *slice = a->face;
    return att_tex(a, &g);
}
// glBlitFramebuffer of colour without scaling, flipping or a format change (LÖVE resolves multisampled canvases so); its last two arguments are on the stack, 64-bit here
/* r252 (03-4): copia dentro de la misma MTLTexture (blit con
 * read==draw, CopyTexSubImage sobre la textura del framebuffer,
 * CopyImageSubData sobre si misma): el blit directo de Metal con
 * origen y destino en la misma textura embarra el solape (y la
 * validacion puede rechazarlo), mientras GL al menos sirve el
 * caso sin solape y el guest que desplaza un rectangulo espera
 * la foto del origen. Textura temporal del rectangulo y dos
 * blits en el mismo encoder, como el through_buffer de
 * copy_image. Solo rectangulos de profundidad 1. */
static id<MTLTexture> stage_tex(id<MTLTexture> src, NSUInteger w, NSUInteger h, NSUInteger layers) {   /* r255 (03-1): array si layers > 1, foto de todas las capas antes de escribir ninguna */
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:src.pixelFormat width:w height:h mipmapped:NO];
    if (layers > 1) { td.textureType = MTLTextureType2DArray; td.arrayLength = layers; }
    /* r270 (03-2): idem VK: la foto de una imagen MSAA salia de una
     * muestra y el blit MSAA->foto abortaba en validacion. */
    if (src.sampleCount > 1) { td.textureType = layers > 1 ? MTLTextureType2DMultisampleArray : MTLTextureType2DMultisample; td.sampleCount = src.sampleCount; }
    td.storageMode = MTLStorageModePrivate; td.usage = MTLTextureUsageRenderTarget;
    return [g_dev newTextureWithDescriptor:td];
}
typedef struct { GLint s[4], d[4]; GLbitfield mask; } blit_args;
static void blit_impl(const blit_args *a) __attribute__((used));
BIGSTUB(blit_impl);
static void blit_impl(const blit_args *a) {
    @autoreleasepool {
        if (a->mask & ~GL_COLOR_BUFFER_BIT) RED1("glBlitFramebuffer of depth or stencil not implemented");
        if (!(a->mask & GL_COLOR_BUFFER_BIT)) return;
        if (g_pend_clear.bits) clears_flush();
        int sl, ss; id<MTLTexture> src = fb_color(S.read_fb, -1, &sl, &ss);
        /* En 64 bits: s[2]-s[0] desbordaba en int; y sin clampar, un
         * rectángulo fuera de la imagen llegaba a copyFromTexture. */
        int64_t w = (int64_t)a->s[2] - a->s[0], h = (int64_t)a->s[3] - a->s[1];
        if (!src || w <= 0 || h <= 0 || w != (int64_t)a->d[2] - a->d[0] || h != (int64_t)a->d[3] - a->d[1]) {
            RED1("glBlitFramebuffer with scaling, flipping or a format change not implemented"); return;
        }
        id<MTLTexture> dst[NGL_COLORS]; int dl[NGL_COLORS], ds[NGL_COLORS];
        int64_t sx = a->s[0], sy = a->s[1], dx = a->d[0], dy = a->d[1];
        if (!att_tex_ok(src, sl, ss)) return;   /* r44: nivel/cara origen y destino sin revalidar */
        MTLPixelFormat spf = src.pixelFormat; NSUInteger ssc = src.sampleCount;   /* r168 (02-8): src.pixelFormat/sampleCount por destino, otra vez en el resolve y su textura temporal */
        int64_t sw = umax(1, (uint32_t)src.width >> sl), sh = umax(1, (uint32_t)src.height >> sl);
        for (int i = 0; i < NGL_COLORS; i++) {
            dst[i] = fb_color(S.fb, i, &dl[i], &ds[i]);
            if (dst[i] && !att_tex_ok(dst[i], dl[i], ds[i])) return;
            /* r60: MSAA -> 1 muestra es el resolve que GL manda hacer con
             * este blit (antes el renderbuffer ni era MSAA); el resto de
             * cambios de muestras sigue sin implementarse. */
            if (dst[i] && (spf != dst[i].pixelFormat ||
                           (ssc != dst[i].sampleCount && !(ssc > 1 && dst[i].sampleCount == 1)))) {
                RED1("glBlitFramebuffer with a format or sample count change not implemented"); return;
            }
            /* r268 (03-2): MSAA -> MSAA con las mismas muestras
             * pasaba la guarda de arriba y la rama ssc > 1 lo
             * servia como resolve con resolveTexture multisample
             * (la misma textura si read == draw): Metal solo
             * resuelve a una muestra y la validacion aborta.
             * Sin implementar, como el cambio de muestras. */
            if (dst[i] && ssc > 1 && dst[i].sampleCount > 1) {
                RED1("glBlitFramebuffer from a multisampled image to a multisampled image not implemented"); return;
            }
        }
        /* Clamp común a origen y a cada destino (GL recorta; Metal no). */
        int64_t ox = 0, oy = 0;
        if (sx < 0) ox = -sx; if (dx < 0 && -dx > ox) ox = -dx;
        if (sy < 0) oy = -sy; if (dy < 0 && -dy > oy) oy = -dy;
        sx += ox; dx += ox; w -= ox; sy += oy; dy += oy; h -= oy;
        if (w > sw - sx) w = sw - sx;
        if (h > sh - sy) h = sh - sy;
        for (int i = 0; i < NGL_COLORS; i++) if (dst[i]) {
            int64_t dw = umax(1, (uint32_t)dst[i].width >> dl[i]), dh = umax(1, (uint32_t)dst[i].height >> dl[i]);
            if (w > dw - dx) w = dw - dx;
            if (h > dh - dy) h = dh - dy;
        }
        if (w <= 0 || h <= 0) return;
        pass_end();
        if (ssc > 1) {   /* r60: resolve, como el gemelo VK (resolve_image) */
            for (int i = 0; i < NGL_COLORS; i++) if (dst[i]) {
                int64_t dw = umax(1, (uint32_t)dst[i].width >> dl[i]), dh = umax(1, (uint32_t)dst[i].height >> dl[i]);
                int full = !sx && !sy && !dx && !dy && w == sw && h == sh && sw == dw && sh == dh;
                id<MTLTexture> target = dst[i];
                if (!full) {   // Metal resuelve la imagen entera; el rectángulo pedido se copia después
                    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:spf width:(NSUInteger)sw height:(NSUInteger)sh mipmapped:NO];
                    td.storageMode = MTLStorageModePrivate; td.usage = MTLTextureUsageRenderTarget;
                    target = [g_dev newTextureWithDescriptor:td];
                    if (!target) { RED1("cannot allocate partial resolve texture"); continue; }
                }
                MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
                MTLRenderPassColorAttachmentDescriptor *ca = rp.colorAttachments[0];
                ca.texture = src; ca.level = sl; ca.slice = ss;
                ca.resolveTexture = target; ca.resolveLevel = full ? dl[i] : 0; ca.resolveSlice = full ? ds[i] : 0;
                ca.loadAction = MTLLoadActionLoad; ca.storeAction = MTLStoreActionStoreAndMultisampleResolve;
                [[cb_get() renderCommandEncoderWithDescriptor:rp] endEncoding];
                if (!full) {
                    id<MTLBlitCommandEncoder> b = [cb_get() blitCommandEncoder];
                    int dvol = dst[i].textureType == MTLTextureType3D;   /* r168 (02-8): dst[i].textureType dos veces en la copia del resolve, como dvol en la rama sin MSAA */
                    [b copyFromTexture:target sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake((NSUInteger)sx, (NSUInteger)sy, 0) sourceSize:MTLSizeMake((NSUInteger)w, (NSUInteger)h, 1)
                             toTexture:dst[i] destinationSlice:dvol ? 0 : ds[i] destinationLevel:dl[i]
                     destinationOrigin:MTLOriginMake((NSUInteger)dx, (NSUInteger)dy, dvol ? ds[i] : 0)];
                    [b endEncoding];
                }
                g_n_blit++;
            }
            return;
        }
        id<MTLBlitCommandEncoder> b = [cb_get() blitCommandEncoder];
        int svol = src.textureType == MTLTextureType3D;
        id<MTLTexture> from = src; NSUInteger fx = (NSUInteger)sx, fy = (NSUInteger)sy; int fsl = sl, fss = ss;
        for (int i = 0; i < NGL_COLORS; i++) if (dst[i] == src && w > 0 && h > 0) {   /* r252 (03-4): foto del rectangulo antes de pisarlo */
            from = stage_tex(src, (NSUInteger)w, (NSUInteger)h, 1);
            if (!from) { RED1("cannot allocate staging texture for a same-texture blit"); [b endEncoding]; return; }
            [b copyFromTexture:src sourceSlice:svol ? 0 : ss sourceLevel:sl sourceOrigin:MTLOriginMake((NSUInteger)sx, (NSUInteger)sy, svol ? ss : 0) sourceSize:MTLSizeMake((NSUInteger)w, (NSUInteger)h, 1)
                     toTexture:from destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
            fx = fy = 0; fsl = fss = 0;
            break;
        }
        for (int i = 0; i < NGL_COLORS; i++) if (dst[i]) {
            /* r45: en 3D la cara guardada es el plano (origin.z, slice 0),
             * como ya hacía tex_copy; como slice era inválido/otra capa. */
            int dvol = dst[i].textureType == MTLTextureType3D;
            [b copyFromTexture:from sourceSlice:from == src && !svol ? fss : 0 sourceLevel:fsl sourceOrigin:MTLOriginMake(fx, fy, from == src && svol ? ss : 0) sourceSize:MTLSizeMake((NSUInteger)w, (NSUInteger)h, 1)
                     toTexture:dst[i] destinationSlice:dvol ? 0 : ds[i] destinationLevel:dl[i] destinationOrigin:MTLOriginMake((NSUInteger)dx, (NSUInteger)dy, dvol ? ds[i] : 0)];
        }
        [b endEncoding]; g_n_blit++;
    }
}
GL_SPLIT_STACK(glBlitFramebuffer, void, 16, GLint sx0, GLint sy0, GLint sx1, GLint sy1, GLint dx0, GLint dy0, GLint dx1, GLint dy1, uint64_t mask, uint64_t filter) {
    /* r205 (02-1): mask/filter son de 32 bits en el guest pero el
     * slot de pila es de 8 bytes; validar los 64 rechazaba por
     * basura en la mitad alta. Truncar antes de validar. */
    mask = (uint32_t)mask; filter = (uint32_t)filter;
    if (mask & ~0x4500u) { gl_error(GL_INVALID_VALUE); return; }   /*r71: bits fuera de COLOR|DEPTH|STENCIL*/
    if (filter != GL_NEAREST && filter != GL_LINEAR) { gl_error(GL_INVALID_ENUM); return; }   /*r71*/
    if ((mask & 0x500u) && filter == GL_LINEAR) { gl_error(GL_INVALID_OPERATION); return; }   /*r71: depth/stencil con LINEAR*/
    blit_args a = {{sx0, sy0, sx1, sy1}, {dx0, dy0, dx1, dy1}, (GLbitfield)mask}; ((void (*)(const blit_args *))(const void *)blit_impl_bs)(&a);
}
GL(glResolveMultisampleFramebufferAPPLE, void, void) { RED1("glResolveMultisampleFramebufferAPPLE not implemented"); }

// Image copies name the source and destination directly, with no framebuffer or texture binding.
typedef struct { GLuint name; GLenum target; GLint level, x, y, z; } copy_image_t;
typedef struct { copy_image_t src, dst; GLsizei w, h, d; } copy_image_args;
static id<MTLTexture> copy_image_tex(const copy_image_t *a, const fmt_t **fmt) {
    id<MTLTexture> image;
    if (a->target == GL_RENDERBUFFER) {
        rb_t *rb = rb_of(a->name);
        if (rb) *fmt = &g_fmt[rb->fmt];
        image = rb ? rb->tex : nil;
    } else {
        tex_t *t = tex_of(a->name);
        if (!t || t->target != a->target || (!t->made && !tex_make(t, 0))) return nil;
        t->use = g_serial;
        *fmt = &g_fmt[t->fmt];
        image = t->tex;
    }
    if (!image || a->level < 0 || (NSUInteger)a->level >= image.mipmapLevelCount ||
        a->x < 0 || a->y < 0 || a->z < 0) return nil;
    return image;
}
static MTLSize copy_image_extent(const copy_image_t *a, id<MTLTexture> t, uint64_t w, uint64_t h, unsigned d, const fmt_t *f) {
    uint32_t tw = umax(1, (uint32_t)t.width >> a->level), th = umax(1, (uint32_t)t.height >> a->level);
    uint64_t depth = a->target == GL_TEXTURE_3D ? umax(1, (uint32_t)t.depth >> a->level) :
                     a->target == GL_TEXTURE_CUBE_MAP ? 6 : t.arrayLength;
    uint32_t bw = f->bw, bh = f->bh; GLint ax = a->x, ay = a->y;   /* r172 (02-5): f->bw/f->bh y a->x/a->y releidos en cada cota del extent */
    if (ax % bw || ay % bh || ax >= tw || ay >= th || (uint64_t)a->z + d > depth) return MTLSizeMake(0, 0, 0);
    uint32_t rw = tw - (uint32_t)ax, rh = th - (uint32_t)ay;
    // The last compressed block can cover the edge padding outside the logical level.
    if (w > rw + (bw - rw % bw) % bw || h > rh + (bh - rh % bh) % bh) return MTLSizeMake(0, 0, 0);
    w = w > rw ? rw : w; h = h > rh ? rh : h;
    if ((w % bw && w != rw) || (h % bh && h != rh)) return MTLSizeMake(0, 0, 0);
    return MTLSizeMake(w, h, 1);
}
static void copy_image_impl(const copy_image_args *a) __attribute__((used));
BIGSTUB(copy_image_impl);
static void copy_image_impl(const copy_image_args *a) {
    @autoreleasepool {
        if (a->w < 0 || a->h < 0 || a->d < 0) { gl_error_at(GL_INVALID_VALUE, "glCopyImageSubData"); return; }
        if (!a->w || !a->h || !a->d) return;
        if (g_pend_clear.bits) clears_flush();
        const fmt_t *sf = NULL, *df = NULL;
        id<MTLTexture> src = copy_image_tex(&a->src, &sf), dst = copy_image_tex(&a->dst, &df);
        if (!src || !dst) { gl_error_at(GL_INVALID_VALUE, "glCopyImageSubData"); return; }
        int through_buffer = src.pixelFormat != dst.pixelFormat;
        int block_copy = (sf->kind == K_BLOCK && df->kind == K_COL) || (sf->kind == K_COL && df->kind == K_BLOCK);
        if ((through_buffer && (!block_copy || sf->bytes != df->bytes || src.sampleCount > 1)) || src.sampleCount != dst.sampleCount) {   /* r270 (03-2): MSAA->buffer->MSAA abortaba en el blit, como glReadPixels ya rechazaba */
            RED1("glCopyImageSubData between Metal formats %lu and %lu not implemented", (unsigned long)src.pixelFormat, (unsigned long)dst.pixelFormat);
            gl_error_at(GL_INVALID_OPERATION, "glCopyImageSubData"); return;
        }
        uint64_t bw = ((uint64_t)a->w + sf->bw - 1) / sf->bw, bh = ((uint64_t)a->h + sf->bh - 1) / sf->bh;
        MTLSize ss = copy_image_extent(&a->src, src, a->w, a->h, a->d, sf);
        MTLSize ds = copy_image_extent(&a->dst, dst, block_copy ? bw * df->bw : a->w, block_copy ? bh * df->bh : a->h, a->d, df);
        if (!ss.width || !ds.width || (!through_buffer && (ss.width != ds.width || ss.height != ds.height))) {
            gl_error_at(GL_INVALID_VALUE, "glCopyImageSubData"); return;
        }
        int svol = a->src.target == GL_TEXTURE_3D, dvol = a->dst.target == GL_TEXTURE_3D;
        int layers = !through_buffer && svol && dvol ? 1 : a->d;
        ss.depth = a->d / layers;
        size_t pitch = bw * sf->bytes, image_bytes = pitch * bh, off = 0;
        id<MTLBuffer> staging = through_buffer ? arena_alloc(image_bytes, &off) : nil;
        if (through_buffer && !staging) { gl_error_at(GL_OUT_OF_MEMORY, "glCopyImageSubData"); return; }
        pass_end();
        id<MTLBlitCommandEncoder> b = [cb_get() blitCommandEncoder];
        /* r255 (03-1): la foto por capa de r252 era secuencial: copiar
         * las capas 0..n-1 sobre 1..n de la misma textura releia una
         * capa fuente ya pisada por la escritura anterior, igual que
         * el mirror NVN antes de r252. Foto array de todas las capas
         * primero, escritura despues. Volumen 3D con profundidad > 1
         * sigue directo (residual r252, sin recontar). */
        if (!staging && src == dst && ss.depth == 1 && ss.width && ss.height) {
            id<MTLTexture> stage = stage_tex(src, ss.width, ss.height, (NSUInteger)layers);
            if (!stage) { RED1("cannot allocate staging texture for a same-image copy"); gl_error_at(GL_OUT_OF_MEMORY, "glCopyImageSubData"); [b endEncoding]; return; }
            for (int i = 0; i < layers; i++) {
                int sz = a->src.z + i;
                [b copyFromTexture:src sourceSlice:svol ? 0 : sz sourceLevel:a->src.level sourceOrigin:MTLOriginMake(a->src.x, a->src.y, svol ? sz : 0) sourceSize:ss
                         toTexture:stage destinationSlice:layers > 1 ? i : 0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
            }
            for (int i = 0; i < layers; i++) {
                int dz = a->dst.z + i;
                [b copyFromTexture:stage sourceSlice:layers > 1 ? i : 0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:ss
                         toTexture:dst destinationSlice:dvol ? 0 : dz destinationLevel:a->dst.level destinationOrigin:MTLOriginMake(a->dst.x, a->dst.y, dvol ? dz : 0)];
            }
            [b endEncoding]; g_n_blit++;
            return;
        }
        for (int i = 0; i < layers; i++) {
            int sz = a->src.z + i, dz = a->dst.z + i;
            MTLOrigin so = MTLOriginMake(a->src.x, a->src.y, svol ? sz : 0), dest = MTLOriginMake(a->dst.x, a->dst.y, dvol ? dz : 0);
            if (staging) {
                // A GL texel in the uncompressed image stores the bytes of one compressed block.
                [b copyFromTexture:src sourceSlice:svol ? 0 : sz sourceLevel:a->src.level sourceOrigin:so sourceSize:ss
                          toBuffer:staging destinationOffset:off destinationBytesPerRow:pitch destinationBytesPerImage:image_bytes];
                [b copyFromBuffer:staging sourceOffset:off sourceBytesPerRow:pitch sourceBytesPerImage:image_bytes sourceSize:ds
                         toTexture:dst destinationSlice:dvol ? 0 : dz destinationLevel:a->dst.level destinationOrigin:dest];
            } else {
                [b copyFromTexture:src sourceSlice:svol ? 0 : sz sourceLevel:a->src.level sourceOrigin:so sourceSize:ss
                         toTexture:dst destinationSlice:dvol ? 0 : dz destinationLevel:a->dst.level destinationOrigin:dest];
            }
        }
        [b endEncoding]; g_n_blit++;
    }
}
GL_SPLIT_STACK(glCopyImageSubData, void, 56, GLuint sn, GLenum st, GLint sl, GLint sx, GLint sy, GLint sz, GLuint dn, GLenum dt,
   int64_t dl, int64_t dx, int64_t dy, int64_t dz, int64_t w, int64_t h, int64_t d) {
    // The guest ABI uses 8-byte slots for integer arguments on the stack.
    copy_image_args a = {{sn, st, sl, sx, sy, sz}, {dn, dt, (GLint)dl, (GLint)dx, (GLint)dy, (GLint)dz}, (GLsizei)w, (GLsizei)h, (GLsizei)d};
    ((void (*)(const copy_image_args *))(const void *)copy_image_impl_bs)(&a);
}
// glCopyTexSubImage2D: a rectangle of the read framebuffer's colour image into a texture level, in command order (a blit after the draws so far). Both are stored bottom row
// first, so the rows go across as they are; the part outside the framebuffer is left as it was (GL leaves it undefined). DOOM 3 copies each frame's lit picture into its
// _currentRender texture this way and draws it back for the post effects, which cover the screen in black without the copy
static void tex_copy(GLenum target, GLint level, GLint xo, GLint yo, GLint zo, GLint x, GLint y, GLsizei w, GLsizei h) {
    tex_t *t = bound_tex(target);
    int face = target >= GL_TEXTURE_CUBE_MAP_POSITIVE_X && target <= GL_TEXTURE_CUBE_MAP_NEGATIVE_Z ? (int)(target - GL_TEXTURE_CUBE_MAP_POSITIVE_X) :
               target == GL_TEXTURE_2D_ARRAY ? zo : 0;
    const char *name = target == GL_TEXTURE_3D || target == GL_TEXTURE_2D_ARRAY ? "glCopyTexSubImage3D" : "glCopyTexSubImage2D";
    if (!t || level < 0 || level >= MAXLV || xo < 0 || yo < 0 || zo < 0 || w < 0 || h < 0) { gl_error_at(GL_INVALID_VALUE, name); return; }
    if (g_pend_clear.bits) clears_flush();
    int sl, ss; id<MTLTexture> src = fb_color(S.read_fb, -1, &sl, &ss);
    if (!t->made && !tex_make(t, 0)) return;
    if (!src || !t->tex || level >= t->levels) { RED1("%s with no colour image to read or no texture level to write", name); return; }
    uint32_t d = target == GL_TEXTURE_3D ? umax(1, t->d >> level) : target == GL_TEXTURE_2D_ARRAY ? t->d : 1;
    if ((uint32_t)zo >= d) { gl_error_at(GL_INVALID_VALUE, name); return; }
    uint32_t sw = umax(1, (uint32_t)src.width >> sl), sh = umax(1, (uint32_t)src.height >> sl), tw = umax(1, t->w >> level), th = umax(1, t->h >> level);
    if (x < 0) { int64_t nxo = (int64_t)xo - x, nw = (int64_t)w + x; if (nw <= 0) return; xo = nxo > INT32_MAX ? INT32_MAX : (GLint)nxo; w = (GLsizei)nw; x = 0; }   /* xo-x desbordaba en int */
    if (y < 0) { int64_t nyo = (int64_t)yo - y, nh = (int64_t)h + y; if (nh <= 0) return; yo = nyo > INT32_MAX ? INT32_MAX : (GLint)nyo; h = (GLsizei)nh; y = 0; }
    if (w <= 0 || h <= 0) return;
    w = (GLsizei)umin((uint32_t)w, umin(sw - umin((uint32_t)x, sw), tw - umin((uint32_t)xo, tw))); h = (GLsizei)umin((uint32_t)h, umin(sh - umin((uint32_t)y, sh), th - umin((uint32_t)yo, th)));
    if (w <= 0 || h <= 0) return;
    if (src.pixelFormat != t->tex.pixelFormat || src.sampleCount != t->tex.sampleCount) {
        RED1("%s from a %lu image into a %lu texture: only the same format is copied", name, (unsigned long)src.pixelFormat, (unsigned long)t->tex.pixelFormat); return;
    }
    pass_end();
    id<MTLBlitCommandEncoder> b = [cb_get() blitCommandEncoder];
    int volume = src.textureType == MTLTextureType3D;
    if (src == t->tex && w && h) {   /* r252 (03-4): la textura destino es la del framebuffer leido */
        id<MTLTexture> stage = stage_tex(src, (NSUInteger)w, (NSUInteger)h, 1);
        if (!stage) { RED1("cannot allocate staging texture for a same-texture copy"); [b endEncoding]; return; }
        [b copyFromTexture:src sourceSlice:volume ? 0 : ss sourceLevel:sl sourceOrigin:MTLOriginMake(x, y, volume ? ss : 0) sourceSize:MTLSizeMake(w, h, 1)
                 toTexture:stage destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
        [b copyFromTexture:stage sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(w, h, 1)
                 toTexture:t->tex destinationSlice:face destinationLevel:level destinationOrigin:MTLOriginMake(xo, yo, target == GL_TEXTURE_3D ? zo : 0)];
    } else
    [b copyFromTexture:src sourceSlice:volume ? 0 : ss sourceLevel:sl sourceOrigin:MTLOriginMake(x, y, volume ? ss : 0) sourceSize:MTLSizeMake(w, h, 1)
             toTexture:t->tex destinationSlice:face destinationLevel:level destinationOrigin:MTLOriginMake(xo, yo, target == GL_TEXTURE_3D ? zo : 0)];
    [b endEncoding]; g_n_blit++; t->use = g_serial;
}
GLB(glCopyTexSubImage2D, void, GLenum target, GLint level, GLint xo, GLint yo, GLint x, GLint y, GLsizei w, GLsizei h) {
    @autoreleasepool { tex_copy(target, level, xo, yo, 0, x, y, w, h); }
}
typedef struct { GLenum target; GLint lv, xo, yo, zo, x, y; GLsizei w, h; } copy_slice_args;
static void copy_slice_impl(const copy_slice_args *a) __attribute__((used));
BIGSTUB(copy_slice_impl);
static void copy_slice_impl(const copy_slice_args *a) {
    @autoreleasepool { tex_copy(a->target, a->lv, a->xo, a->yo, a->zo, a->x, a->y, a->w, a->h); }
}
GL_SPLIT_STACK(glCopyTexSubImage3D, void, 8, GLenum target, GLint lv, GLint xo, GLint yo, GLint zo, GLint x, GLint y, GLsizei w, GLsizei h) {
    if (target != GL_TEXTURE_3D && target != GL_TEXTURE_2D_ARRAY) { gl_error(GL_INVALID_ENUM); return; }
    copy_slice_args a = {target, lv, xo, yo, zo, x, y, w, h};
    ((void (*)(const copy_slice_args *))(const void *)copy_slice_impl_bs)(&a);
}
// glCopyTexImage2D: the level (re)defined at the copy's size, in the read image's format when the internal format names the same one (a texture the copy keeps
// remaking at one size keeps its Metal texture, tex_image), then filled as glCopyTexSubImage2D does
GLB(glCopyTexImage2D, void, GLenum target, GLint level, GLenum ifmt, GLint x, GLint y, GLsizei w, GLsizei h, GLint border) {
    @autoreleasepool {
        int cv, f = fmt_pick((GLint)ifmt, GL_RGBA, GL_UNSIGNED_BYTE, &cv);
        if (f < 0 || g_fmt[f].kind == K_BLOCK) { RED1("glCopyTexImage2D into internal format %#x not implemented", ifmt); return; }
        /* r38: sin la cota de sus hermanas, w/h guest enormes fijaban t->w/t->h y el descriptor Metal recibía un tamaño imposible (excepción) */
        if (level < 0 || level >= MAXLV || w <= 0 || h <= 0 || border || (uint32_t)w > (16384u >> level) || (uint32_t)h > (16384u >> level)) { gl_error(GL_INVALID_VALUE); return; }
        tex_image(tex_image_bound(target), target, level, ifmt, f, (uint32_t)w, (uint32_t)h, 1, NULL, fmt_pitch(f, (uint32_t)w));
        tex_copy(target, level, 0, 0, 0, x, y, w, h);
    }
}
// glReadPixels: everything recorded so far runs first (the frame's command buffer is committed and waited for), then the rows are copied out as GL lays them, bottom row first,
// which is how this layer stores them. RGBA / unsigned byte from an RGBA8 or BGRA8 image (LÖVE's Canvas:newImageData and screenshots)
typedef struct { GLint x, y; GLsizei w, h; GLenum format, type; void *data; GLenum target; GLint level; } readpix_args;
static void readpix_impl(const readpix_args *a) __attribute__((used));
BIGSTUB(readpix_impl);
static void readpix_impl(const readpix_args *a) {
    @autoreleasepool {
        buf_t *pb = S.pack_buf.obj;
        GLenum atarget = a->target;   /* r180 (02-5): a->target releido en cada guarda y rama */
        const char *fn = atarget ? "glGetTexImage" : "glReadPixels";   /* r180 (02-5) */
        if (!atarget && (a->w < 0 || a->h < 0)) { gl_error_at(GL_INVALID_VALUE, fn); return; }   /*r71*/   /* r180 (02-5) */
        if ((!pb && !a->data) || (!atarget && (!a->w || !a->h))) { if (!pb && !a->data && (atarget || (a->w && a->h))) gl_error_at(GL_INVALID_VALUE, fn); return; }   /*r73*/   /* r180 (02-5) */
        int lv, sl;
        id<MTLTexture> src;
        readpix_args tex = *a;
        if (!atarget) src = fb_color(S.read_fb, -1, &lv, &sl);   /* r180 (02-5) */
        else {
            int cube = atarget >= GL_TEXTURE_CUBE_MAP_POSITIVE_X && atarget <= GL_TEXTURE_CUBE_MAP_NEGATIVE_Z;   /* r180 (02-5) */
            if (atarget != GL_TEXTURE_2D && !cube) { if (!tex_tgt_unimpl(atarget) && atarget != GL_TEXTURE_3D && atarget != GL_TEXTURE_2D_ARRAY && atarget != GL_TEXTURE_CUBE_MAP && atarget != GL_TEXTURE_BUFFER) gl_error(GL_INVALID_ENUM); RED1("glGetTexImage target %#x not implemented", atarget); return; }   /*r73*/   /* r180 (02-5) */
            if (g_pend_clear.bits) clears_flush();
            tex_t *t = bound_tex(atarget);   /* r180 (02-5) */
            if (!t || (!t->made && !tex_make(t, 0))) return;
            lv = a->level; sl = cube ? (int)(atarget - GL_TEXTURE_CUBE_MAP_POSITIVE_X) : 0;   /* r180 (02-5) */
            if (lv < 0 || lv >= t->levels) { gl_error(GL_INVALID_VALUE); return; }
            src = t->tex;
            tex.w = (GLsizei)umax(1, t->w >> lv); tex.h = (GLsizei)umax(1, t->h >> lv);
            a = &tex;
        }
        /* r60: leer píxeles de un framebuffer MSAA es INVALID_OPERATION en
         * GL (primero resolve con blit) y copyFromTexture sobre una textura
         * multisample aborta en Metal. */
        if (src && src.sampleCount > 1) { RED1("%s from a multisampled framebuffer: resolve it with glBlitFramebuffer first", fn); gl_error_at(GL_INVALID_OPERATION, fn); return; }
        MTLPixelFormat pf = src.pixelFormat;
        int bgra = pf == MTLPixelFormatBGRA8Unorm, bytes = 0;
        int decompress = src.textureType == MTLTextureType2D &&
            (pf == MTLPixelFormatBC1_RGBA || pf == MTLPixelFormatBC2_RGBA || pf == MTLPixelFormatBC3_RGBA || pf == MTLPixelFormatBC4_RUnorm);
        GLenum aformat = a->format, atype = a->type;   /* r180 (02-5): a->format/a->type releidos en cada rama de bytes (a ya es la copia tex si hubo target) */
        decompress &= aformat == GL_RGBA && atype == GL_UNSIGNED_BYTE;   /* r180 (02-5) */
        if (aformat == GL_RGBA && atype == GL_UNSIGNED_BYTE && (pf == MTLPixelFormatRGBA8Unorm || pf == MTLPixelFormatRGBA8Unorm_sRGB || bgra)) bytes = 4;   /* r180 (02-5) */
        if (aformat == GL_RGBA && atype == GL_HALF_FLOAT && pf == MTLPixelFormatRGBA16Float) bytes = 8;   /* r180 (02-5) */
        if (aformat == GL_RGBA && atype == GL_FLOAT && pf == MTLPixelFormatRGBA32Float) bytes = 16;   /* r180 (02-5) */
        if (decompress) bytes = 4;
        if (aformat == GL_RED_INTEGER && atype == GL_UNSIGNED_SHORT && pf == MTLPixelFormatR16Uint) bytes = 2;   /* r180 (02-5) */
        if (atype == GL_UNSIGNED_INT) {   /* r180 (02-5) */
            if (aformat == GL_RG_INTEGER && pf == MTLPixelFormatRG32Uint) bytes = 8;   /* r180 (02-5) */
            if (aformat == GL_RGBA_INTEGER && pf == MTLPixelFormatRGBA32Uint) bytes = 16;   /* r180 (02-5) */
        }
        if (!bytes) {
            { GLenum f = aformat, t = atype;   /* r180 (02-5) */ int fok = (f >= 0x1900 && f <= 0x1908) || f == 0x80e0 || f == 0x80e1 || (f >= 0x8d94 && f <= 0x8d9b) || f == GL_DEPTH_STENCIL;
              int tok = (t >= 0x1400 && t <= 0x1406) || t == GL_HALF_FLOAT || (t >= 0x8033 && t <= 0x8038) || (t >= 0x8363 && t <= 0x8368) || t == GL_UNSIGNED_INT_24_8 || t == 0x8c3b || t == 0x8dad;
              if (!fok || !tok) gl_error_at(GL_INVALID_ENUM, fn); }   /*r73*/
            RED1("%s(%#x, %#x) of a %lu image not implemented", fn,
                 aformat, atype, src ? (unsigned long)src.pixelFormat : 0ul); return;   /* r180 (02-5) */
        }
        /* Clamp a la imagen: GL permite leer parcialmente fuera, Metal
         * no (excepción). Lo de fuera queda sin tocar en el destino.
         * r45: nivel/cara guardados del attachment sin revalidar contra
         * la textura real (redefinida tras el attach): copyFromTexture
         * recibía level/slice fuera de la textura. */
        if (!att_tex_ok(src, lv, sl)) return;
        int64_t iw = umax(1, (uint32_t)src.width >> lv), ih = umax(1, (uint32_t)src.height >> lv);
        int64_t cx = a->x < 0 ? 0 : a->x, cy = a->y < 0 ? 0 : a->y;
        int64_t cw = (int64_t)a->x + a->w > iw ? iw - cx : (int64_t)a->x + a->w - cx;
        int64_t ch = (int64_t)a->y + a->h > ih ? ih - cy : (int64_t)a->y + a->h - cy;
        if (cw <= 0 || ch <= 0) return;
        int clipped = cx != a->x || cy != a->y || cw != a->w || ch != a->h;
        size_t pitch = (size_t)a->w * bytes;
        size_t dp = (size_t)(S.px[2] ? S.px[2] : a->w) * bytes;   /*r70*/
        { int al = S.pack_align; dp = (dp + (size_t)al - 1) & ~(size_t)(al - 1); }   /* r178 (02-5): idem pack */
        size_t cpitch = (size_t)cw * bytes;
        size_t pbo_off = pb ? (size_t)(uintptr_t)a->data : 0;
        if (pb) {
            /* r46: w/h guest sin clamp dimensionaban need: (h-1)*dp
             * envolvía size_t (p. ej. w=h=2^30, 16 B/px: need=0) y el
             * bucle de filas escribía a dst+r*dp fuera del PBO host. */
            size_t need = 0;
            /* r253 (03-1): h-1+px[3] en int desbordaba (UB) con
             * h y PACK_SKIP_ROWS grandes; filas en 64 bits. */
            if (__builtin_mul_overflow((size_t)((uint64_t)(uint32_t)(a->h - 1) + (uint32_t)S.px[3]), dp, &need) ||   /*r70*/
                __builtin_add_overflow(need, pitch + (size_t)S.px[4] * bytes, &need) ||
                !pb->mb || pbo_off > pb->size || need > pb->size - pbo_off) { gl_error_at(GL_INVALID_OPERATION, fn); return; }
        }
        if (g_pend_clear.bits) clears_flush();
        // Direct GPU blit into GL_PIXEL_PACK_BUFFER avoids stalling the frame on double-buffered async readbacks (Barony's HDR exposure PBOs);
        // glMapBuffer / glMapBufferRange / glGetBufferSubData synchronize on pb->write_use when the CPU reads the buffer.
        if (pb && !bgra && !decompress && dp == pitch && !clipped && !S.px[3] && !S.px[4] && !S.px[9]) {   /* r70 */
            dm_gfx_enter();
            pass_end();
            id<MTLCommandBuffer> cb = cb_get();
            id<MTLBlitCommandEncoder> b = [cb blitCommandEncoder];
            int vol = src.textureType == MTLTextureType3D;   /* r45: plano 3D en origin.z */
            [b copyFromTexture:src sourceSlice:vol ? 0 : sl sourceLevel:lv sourceOrigin:MTLOriginMake(a->x, a->y, vol ? sl : 0) sourceSize:MTLSizeMake(a->w, a->h, 1) toBuffer:pb->mb destinationOffset:pbo_off
                destinationBytesPerRow:pitch destinationBytesPerImage:pitch * a->h];
            [b endEncoding];
            pb->use = pb->write_use = g_serial;
            dm_gfx_leave();
            return;
        }
        id<MTLBuffer> out = [g_dev newBufferWithLength:cpitch * (size_t)ch options:MTLResourceStorageModeShared];
        if (!out) { gl_error_at(GL_OUT_OF_MEMORY, fn); return; }
        static id<MTLComputePipelineState> decode;
        static int decode_failed;   /* r151 (02-3): sin marca, el kernel se reintentaba en cada readback comprimido */
        if (decompress && decode_failed) { gl_error_at(GL_OUT_OF_MEMORY, fn); return; }   /* r261 (03-3): sin kernel de descompresion el destino quedaba intacto con NO_ERROR */
        if (decompress && !decode) {
            id<MTLFunction> fn_dec = [util_lib() newFunctionWithName:@"read_bc_rgba8"];   /* r228 (02-1) */
            if (!fn_dec && !g_util) { gl_error_at(GL_OUT_OF_MEMORY, fn); return; }   /* r228 (02-1): sin libreria aun, reintentar; no es el kernel ausente. r261 (03-3): pero esta llamada no entrego pixeles */
            if (!fn_dec) { decode_failed = 1; RED1("compressed texture readback kernel is missing"); gl_error_at(GL_OUT_OF_MEMORY, fn); return; }   /* r261 (03-3) */
            NSError *error = nil;
            decode = [g_dev newComputePipelineStateWithFunction:fn_dec error:&error];
            if (!decode) { decode_failed = 1; RED1("compressed texture readback: %s", (error ? error.localizedDescription.UTF8String : NULL) ?: "no error given"); gl_error_at(GL_OUT_OF_MEMORY, fn); return; }   /* r261 (03-3) */
        }
        dm_gfx_enter();
        pass_end();
        id<MTLCommandBuffer> cb = cb_get();
        if (decompress) {
            id<MTLComputeCommandEncoder> c = [cb computeCommandEncoder];
            uint32_t region[] = {(uint32_t)cx, (uint32_t)cy, (uint32_t)cw, (uint32_t)ch}, level = (uint32_t)lv;
            [c setComputePipelineState:decode]; [c setTexture:src atIndex:0]; [c setBuffer:out offset:0 atIndex:0];
            [c setBytes:region length:sizeof region atIndex:1]; [c setBytes:&level length:sizeof level atIndex:2];
            [c dispatchThreads:MTLSizeMake((NSUInteger)cw, (NSUInteger)ch, 1) threadsPerThreadgroup:MTLSizeMake(16, 8, 1)];
            [c endEncoding];
        } else {
            id<MTLBlitCommandEncoder> b = [cb blitCommandEncoder];
            int vol = src.textureType == MTLTextureType3D;   /* r45 */
            [b copyFromTexture:src sourceSlice:vol ? 0 : sl sourceLevel:lv sourceOrigin:MTLOriginMake((NSUInteger)cx, (NSUInteger)cy, vol ? sl : 0) sourceSize:MTLSizeMake((NSUInteger)cw, (NSUInteger)ch, 1) toBuffer:out destinationOffset:0
                destinationBytesPerRow:cpitch destinationBytesPerImage:cpitch * (size_t)ch];
            [b endEncoding];
        }
        cb_commit(); [cb waitUntilCompleted];
        dm_gfx_leave();
        if (cb.status != MTLCommandBufferStatusCompleted) { gl_error_at(GL_OUT_OF_MEMORY, fn); return; }   /* r261 (03-3): cb fallido/nil: destino intacto con NO_ERROR (el handler ya lo dice en rojo) */
        if (pb) pb->write_use = 0;
        uint8_t *row = malloc(cpitch ? cpitch : 1);   /* r132: fila host; al guest solo plat_mem_write */
        if (!row) { gl_error_at(GL_OUT_OF_MEMORY, fn); return; }
        for (int64_t r = 0; r < ch; r++) {
            const uint8_t *s = (const uint8_t *)out.contents + r * (int64_t)cpitch;
            if (!bgra) memcpy(row, s, cpitch);
            else for (int64_t x = 0; x < cw; x++) { row[4 * x] = s[4 * x + 2]; row[4 * x + 1] = s[4 * x + 1]; row[4 * x + 2] = s[4 * x]; row[4 * x + 3] = s[4 * x + 3]; }
            if (S.px[9]) { int tb = a->type == GL_UNSIGNED_BYTE ? 1 : a->type == GL_HALF_FLOAT || a->type == GL_UNSIGNED_SHORT ? 2 : 4;   /*r70*/
                for (size_t i = 0; i + tb <= cpitch; i += tb) for (int b = 0; b < tb / 2; b++) { uint8_t t = row[i + b]; row[i + b] = row[i + tb - 1 - b]; row[i + tb - 1 - b] = t; } }
            /* r253 (03-1): px[3]*dp desbordaba int64 con
             * SKIP_ROWS/ROW_LENGTH extremos y el offset envuelto
             * escribia en otra direccion guest (o fuera del PBO).
             * Offset en 128 bits y fuera de rango = error, sin
             * escribir la fila. */
            __int128 off128 = ((__int128)S.px[3] + cy - a->y + r) * (__int128)dp + ((__int128)S.px[4] + cx - a->x) * bytes;
            if (off128 < 0 || off128 > INT64_MAX) { RED1("%s: guest destination unwritable", fn); gl_error_at(GL_INVALID_VALUE, fn); break; }
            int64_t off = (int64_t)off128;
            if (pb) memcpy((uint8_t *)pb->mb.contents + pbo_off + off, row, cpitch);
            else if (plat_mem_write((uint64_t)(uintptr_t)a->data + (uint64_t)off, row, cpitch)) { RED1("%s: guest destination unwritable", fn); gl_error_at(GL_INVALID_VALUE, fn); break; }
        }
        free(row);
    }
}
GL(glReadPixels, void, GLint x, GLint y, GLsizei w, GLsizei h, GLenum format, GLenum type, void *data) {
    readpix_args a = {x, y, w, h, format, type, data, 0, 0}; ((void (*)(const readpix_args *))(const void *)readpix_impl_bs)(&a);
}
GL(glGetTexLevelParameteriv, void, GLenum target, GLint level, GLenum p, GLint *value) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *value); if (r132_n0 < 0 || !r132_snap_outz(&r132_s0, value, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 value = (__typeof__(value))r132_s0.host;

    if (!OUT_OK(value)) return;   /*r72*/
    tex_t *t = bound_tex(target);
    if (!t && !unit_slot(S.unit, target) && !tex_tgt_unimpl(target)) return;   /*r73*/
    if (level < 0 || level >= MAXLV) { gl_error(GL_INVALID_VALUE); return; }
    int defined = t && t->fmt >= 0 && (level < t->levels || level < t->slevels || (t->defined & (1u << level)));
    uint32_t w = defined ? umax(1, t->w >> level) : 0, h = defined ? umax(1, t->h >> level) : 0;
    uint32_t d = !defined ? 0 : target == GL_TEXTURE_3D ? umax(1, t->d >> level) : target == GL_TEXTURE_2D_ARRAY ? t->d : 1;
    int compressed = defined && g_fmt[t->fmt].kind == K_BLOCK;
    switch (p) {
        case 0x1000: *value = (GLint)w; return;   // TEXTURE_WIDTH
        case 0x1001: *value = (GLint)h; return;   // TEXTURE_HEIGHT
        case 0x8071: *value = (GLint)d; return;   // TEXTURE_DEPTH
        case 0x1003: *value = defined ? t->ifmt : GL_RGBA; return;   // TEXTURE_INTERNAL_FORMAT
        /* r202 (02-2): TEXTURE_BORDER caia a INVALID_ENUM;
         * no hay borde en esta capa, es 0. */
        case 0x1005: *value = 0; return;   // TEXTURE_BORDER
        case 0x86a1: *value = compressed; return;   // TEXTURE_COMPRESSED
        case 0x805c: case 0x805d: case 0x805e: case 0x805f:
            /* r200 (02-7): TEXTURE_RED_SIZE..ALPHA_SIZE
             * caian a INVALID_ENUM; los bits salen de
             * g_format_bits como en renderbuffer/attachment
             * (nivel sin definir: 0, como ancho/alto). */
            *value = defined ? g_format_bits[t->fmt][p - 0x805c] : 0;
            return;
        case 0x884a: case 0x88f1:
            /* r201 (02-3): TEXTURE_DEPTH_SIZE/STENCIL_SIZE de
             * nivel (residual de r200 02-7) caian a INVALID_ENUM;
             * bits 4/5 de g_format_bits, como en attachment. */
            *value = defined ? g_format_bits[t->fmt][p == 0x884a ? 4 : 5] : 0;
            return;
        case 0x86a0:   // TEXTURE_COMPRESSED_IMAGE_SIZE
            if (!compressed) { gl_error(GL_INVALID_OPERATION); return; }
            /* r253 (03-2): el cast a GLint truncaba tamanos que las
             * cotas de creacion permiten (p. ej. ASTC 16384x16384
             * x2048) y podia salir negativo; glGetnCompressedTexImage
             * saltaba entonces su cota buf. Satura a INT_MAX. */
            { size_t csz = fmt_pitch(t->fmt, w) * fmt_rows(t->fmt, h) * d;
              *value = csz > (size_t)INT_MAX ? INT_MAX : (GLint)csz; }
            return;
    }
    gl_error(GL_INVALID_ENUM);
}
GLB(glGetCompressedTexImage, void, GLenum target, GLint level, void *data) {
    tex_t *t = bound_tex(target);
    if (!t || (!t->made && !tex_make(t, 0)) || !t->tex || g_fmt[t->fmt].kind != K_BLOCK) { gl_error(GL_INVALID_OPERATION); return; }
    if (level < 0 || level >= t->levels) { gl_error(GL_INVALID_VALUE); return; }
    buf_t *pb = S.pack_buf.obj;
    if (!pb && !data) { gl_error(GL_INVALID_VALUE); return; }   /*r73*/
    @autoreleasepool {
        uint32_t w = umax(1, t->w >> level), h = umax(1, t->h >> level);
        size_t pitch = fmt_pitch(t->fmt, w), image = pitch * fmt_rows(t->fmt, h);
        int cube = target >= GL_TEXTURE_CUBE_MAP_POSITIVE_X && target <= GL_TEXTURE_CUBE_MAP_NEGATIVE_Z;
        NSUInteger face = cube ? target - GL_TEXTURE_CUBE_MAP_POSITIVE_X : 0;
        NSUInteger layers = target == GL_TEXTURE_2D_ARRAY ? t->d : 1;
        /* r47: con PIXEL_PACK_BUFFER ligado, data es un offset en el buffer,
         * no un puntero: el memcpy final escribía en esa dirección baja
         * (readpix_impl sí lo resolvía). */
        size_t pbo_off = pb ? (size_t)(uintptr_t)data : 0;
        if (pb && (!pb->mb || pbo_off > pb->size || image * layers > pb->size - pbo_off)) { gl_error(GL_INVALID_OPERATION); return; }
        id<MTLBuffer> out = [g_dev newBufferWithLength:image * layers options:MTLResourceStorageModeShared];
        if (!out) { gl_error(GL_OUT_OF_MEMORY); return; }
        if (g_pend_clear.bits) clears_flush();
        dm_gfx_enter();
        pass_end();
        id<MTLCommandBuffer> cb = cb_get();
        id<MTLBlitCommandEncoder> b = [cb blitCommandEncoder];
        for (NSUInteger i = 0; i < layers; i++) {
            [b copyFromTexture:t->tex sourceSlice:face + i sourceLevel:level sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(w, h, 1)
                      toBuffer:out destinationOffset:i * image destinationBytesPerRow:pitch destinationBytesPerImage:image];
        }
        [b endEncoding];
        cb_commit(); [cb waitUntilCompleted];
        dm_gfx_leave();
        if (cb.status == MTLCommandBufferStatusCompleted) {   /* r132 */
            if (pb) memcpy((uint8_t *)pb->mb.contents + pbo_off, out.contents, image * layers);
            else if (plat_mem_write((uint64_t)(uintptr_t)data, out.contents, image * layers)) gl_error(GL_INVALID_VALUE);
        } else gl_error(GL_OUT_OF_MEMORY);   /* r261 (03-3): gemelo del readpix: cb fallido/nil sin entregar y con NO_ERROR */
    }
}
GLB(glGetTexImage, void, GLenum target, GLint level, GLenum format, GLenum type, void *data) {
    if (!target) { gl_error(GL_INVALID_ENUM); return; }
    readpix_args a = {.format = format, .type = type, .data = data, .target = target, .level = level};
    readpix_impl(&a);
}
/* r65: readback acotado (core 4.5, KHR_robustness) ausente: si el
 * destino declarado no cabe, INVALID_OPERATION sin escribir nada,
 * en vez de saltar a nulo o desbordar el buffer del guest. */
static size_t pix_need(GLsizei w, GLsizei h, GLenum format, GLenum type) {
    int comps = format == GL_RGBA || format == GL_BGRA || format == GL_RGBA_INTEGER ? 4
              : format == GL_RGB || format == 0x80e0 /* GL_BGR: no esta en el enum de arriba */ ? 3
              : format == GL_RG || format == GL_RG_INTEGER ? 2 : 1;
    int tb = type == GL_UNSIGNED_BYTE || type == GL_BYTE ? 1
           : type == GL_UNSIGNED_SHORT || type == GL_SHORT || type == GL_HALF_FLOAT ? 2
           : type == GL_DOUBLE ? 8 : 4;
    if (w <= 0 || h <= 0) return 0;
    size_t row = (size_t)w * comps * tb;
    size_t dp = (size_t)(S.px[2] ? S.px[2] : w) * comps * tb;   /* r70 */
    { int al = S.pack_align; dp = (dp + (size_t)al - 1) & ~(size_t)(al - 1); }   /* r178 (02-5): idem pack */
    size_t need;
    /* r253 (03-1): idem readpix_impl, h-1+px[3] en 64 bits. */
    if (__builtin_mul_overflow((size_t)((uint64_t)(uint32_t)(h - 1) + (uint32_t)S.px[3]), dp, &need) ||
        __builtin_add_overflow(need, row + (size_t)S.px[4] * comps * tb, &need)) return SIZE_MAX;
    return need;
}
GL(glReadnPixels, void, GLint x, GLint y, GLsizei w, GLsizei h, GLenum format, GLenum type, GLsizei buf, void *data) {
    if (buf < 0) { gl_error(GL_INVALID_VALUE); return; }
    if (!S.pack_buf.obj && pix_need(w, h, format, type) > (size_t)buf) { gl_error(GL_INVALID_OPERATION); return; }
    h_glReadPixels(x, y, w, h, format, type, data);
}
GLB(glGetnTexImage, void, GLenum target, GLint level, GLenum format, GLenum type, GLsizei buf, void *data) {
    if (buf < 0) { gl_error(GL_INVALID_VALUE); return; }
    tex_t *t = bound_tex(target);
    if (!S.pack_buf.obj && t && level >= 0 && level < MAXLV &&
        pix_need((GLsizei)umax(1, t->w >> level), (GLsizei)umax(1, t->h >> level), format, type) > (size_t)buf) {
        gl_error(GL_INVALID_OPERATION); return;
    }
    h_glGetTexImage(target, level, format, type, data);
}
GLB(glGetnCompressedTexImage, void, GLenum target, GLint level, GLsizei buf, void *data) {
    if (buf < 0) { gl_error(GL_INVALID_VALUE); return; }
    GLint size = 0;
    h_glGetTexLevelParameteriv(target, level, 0x86a0, &size);   // TEXTURE_COMPRESSED_IMAGE_SIZE
    if (!S.pack_buf.obj && size > 0 && (size_t)size > (size_t)buf) { gl_error(GL_INVALID_OPERATION); return; }
    /* r253 (03-2): con buf=INT_MAX el tamano saturado no basta:
     * la imagen exacta (la que glGetCompressedTexImage escribe,
     * capas incluidas) puede pasar de INT_MAX. */
    tex_t *t = bound_tex(target);
    if (!S.pack_buf.obj && t && t->fmt >= 0 && g_fmt[t->fmt].kind == K_BLOCK && level >= 0 && level < MAXLV) {
        size_t exact = fmt_pitch(t->fmt, umax(1, t->w >> level)) * fmt_rows(t->fmt, umax(1, t->h >> level)) *
                       (target == GL_TEXTURE_2D_ARRAY ? t->d : 1);
        if (exact > (size_t)buf) { gl_error(GL_INVALID_OPERATION); return; }
    }
    h_glGetCompressedTexImage(target, level, data);
}

// ---------- Shaders and programs ----------
static int g_compiles;   // glCompileShader calls so far (renderprogs_job runs after the game's first)
#if TARGET_OS_OSX
// A program holds its stage's reflection pointer after the shader is deleted or recompiled.
// Each captured stage has a stable address and is shared by every later use of the same key and stage.
typedef struct capture_stage {
    shinfo info;
    __strong id<MTLFunction> fn, no_depth;
    struct capture_stage *next;
} capture_stage;
static capture_stage *g_capture_stages;

static int sh_run_compiler(const char *stage, const char *src, const char *out) {
    char python_buf[1024];
    const char *python = gl_env_path("DM_GL_CAPTURE_PYTHON", python_buf, sizeof python_buf);
    if (!python) python = "python3";   /* r138 (03-8): vacio = sin poner; r142 (03-9): recorte */
    char *argv[] = {(char *)python, (char *)g_capture_compiler, "--capture-shader", (char *)stage, (char *)src, (char *)out, NULL};
    // The host handles SIGTERM through GCD and ignores its ordinary disposition. The compiler needs the default to stop with the capture.
    sigset_t defaults;
    sigemptyset(&defaults); sigaddset(&defaults, SIGTERM);
    posix_spawnattr_t attr;
    int error = posix_spawnattr_init(&attr);
    pid_t child;
    if (!error) {
        error = posix_spawnattr_setsigdefault(&attr, &defaults);
        if (!error) error = posix_spawnattr_setflags(&attr, POSIX_SPAWN_SETSIGDEF);
        if (!error) error = posix_spawnp(&child, argv[0], NULL, &attr, argv, *_NSGetEnviron());
        posix_spawnattr_destroy(&attr);
    }
    if (error) { GLOG("[RED] cannot start the GL capture compiler: %s", strerror(error)); return 0; }
    int status;
    pid_t waited;
    do { waited = waitpid(child, &status, 0); } while (waited < 0 && errno == EINTR);
    return waited == child && WIFEXITED(status) && WEXITSTATUS(status) == 0;
}

static void sh_compile_capture(shader_t *s, const char *stage, const char *source) {
    int frag = s->type == GL_FRAGMENT_SHADER;
    for (capture_stage *c = g_capture_stages; c; c = c->next) {
        if (c->info.frag == frag && !strcmp(c->info.key, s->key)) { s->si = &c->info; s->fn = c->fn; s->no_depth = c->no_depth; return; }
    }
    char tmp_buf[1024];
    const char *tmp = gl_env_path("DM_TEMP", tmp_buf, sizeof tmp_buf);   /* r142 (03-9) */
    if (!tmp) tmp = NSTemporaryDirectory().fileSystemRepresentation;
    char work[PATH_MAX];
    if (snprintf(work, sizeof work, "%s/gl-shader.XXXXXX", tmp) >= (int)sizeof work || !mkdtemp(work)) {
        GLOG("[RED] cannot create GL capture compiler directory");   /* r138 (03-8): sin ecoar la ruta */
        return;
    }
    char table[sizeof work + 32], library[sizeof work + 32];
    snprintf(table, sizeof table, "%s/gl_shaders.tsv", work);
    snprintf(library, sizeof library, "%s/gl_shaders.metallib", work);
    if (sh_run_compiler(stage, source, work)) {
        /* r199 (03-9): la fila del compilador se leia con fgets: una
         * de mas de 64 KiB o con NUL embebido se fiaba truncada.
         * Fila acotada entera, como la tabla principal (03-2). */
        int tfd = open(table, O_RDONLY | O_NONBLOCK | O_CLOEXEC);
        struct stat tst; FILE *f = tfd >= 0 && !fstat(tfd, &tst) && S_ISREG(tst.st_mode) ? fdopen(tfd, "r") : NULL;
        if (!f && tfd >= 0) close(tfd);
        static char line[65536];
        shinfo info;
        int row_bad = 0;
        if (f && sh_read_abi(f) && pn_bounded_row(f, line, sizeof line, NULL, &row_bad) == 1 && !row_bad && sh_read_row(line, &info)) {
            id<MTLFunction> no_depth = nil;
            id<MTLFunction> fn = info.frag == frag && !strcmp(info.key, s->key) ? sh_function(sh_library(library), &info, &no_depth) : nil;
            if (fn) {
                capture_stage *c = zalloc(sizeof *c);
                c->info = info; c->fn = fn; c->no_depth = no_depth; c->next = g_capture_stages; g_capture_stages = c;
                s->si = &c->info; s->fn = c->fn; s->no_depth = c->no_depth;
                GLOG("compiled capture shader %s.%s", s->key, stage);
            } else sh_free(&info);
        }
        if (f) fclose(f);
    }
    if (!s->fn) GLOG("[RED] failed to compile capture shader %s.%s", s->key, stage);
    /* r200 (03-3): unlink/rmdir sin comprobar: un compilador que deja
     * ficheros extra en su directorio temporal lo fugaba en silencio
     * en cada compilacion de captura. */
    unlink(table); unlink(library);
    if (rmdir(work)) RED1("GL capture compiler directory could not be removed (left behind)");
}
#endif

static void sh_capture(shader_t *s) {
    const char *stage = s->type == GL_VERTEX_SHADER ? "vert" : "frag";
    char path[PATH_MAX], temp[sizeof path + 32];
    if (snprintf(path, sizeof path, "%s/%s.%s", g_capture_dir, s->key, stage) >= (int)sizeof path) {
        RED1("shader capture path too long");   /* r138 (03-8) */
        return;
    }
    struct stat pst; int fresh = stat(path, &pst) != 0;   /* r227 (03-2): un directorio/FIFO plantado en el destino contaba como captura ya hecha (access F_OK) y no se escribia ni se decia */
    if (!fresh && !S_ISREG(pst.st_mode)) { RED1("shader capture destination exists and is not a regular file; not captured"); return; }
    if (fresh) {
        snprintf(temp, sizeof temp, "%s.%d.%lu.tmp", path, getpid(), (unsigned long)(uintptr_t)pthread_self());   /* r227 (03-1): tmp solo por proceso: dos hilos con el mismo shader se lo unlinkeaban/recreaban (el gemelo VK lo cerro en r126) */
        /* r199 (03-5): fopen("wb") seguia un symlink plantado en el
         * tmp predecible (truncaba su destino) y un FIFO colgaba la
         * captura sin lector. Sin seguir enlaces ni bloquear. */
        unlink(temp);
        int cfd = open(temp, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0644);
        FILE *f = cfd >= 0 ? fdopen(cfd, "wb") : NULL;
        if (!f && cfd >= 0) close(cfd);
        if (!f) { RED1("shader capture cannot write");   /* r138 (03-8) */ return; }
        int ok = fwrite(s->src, 1, s->len, f) == s->len;
        if (fclose(f) != 0 || !ok) { unlink(temp); RED1("shader capture cannot write");   /* r138 (03-8) */ return; }
    }
#if TARGET_OS_OSX
    if (!s->fn && g_capture_compiler) sh_compile_capture(s, stage, fresh ? temp : path);
#endif
    // The packer can stop the run once it sees the last complete file.
    if (fresh && rename(temp, path) != 0) { unlink(temp); RED1("shader capture cannot rename");   /* r138 (03-8) */ }
}
GL(glCreateShader, GLuint, GLenum type) {
    if (type != GL_VERTEX_SHADER && type != GL_FRAGMENT_SHADER && type != 0x8dd9 && type != 0x8e88 && type != 0x8e89 && type != 0x91b9) { gl_error(GL_INVALID_ENUM); return 0; }   /*r71: tipo invalido creaba shader*/
    GLuint n = name_new(NAME_TAB(g_sps, g_nsps, g_capsps), sizeof(sp_t)); if (n) g_sps[n]->s.type = type; return n;
}
GL(glCreateProgram, GLuint, void) {
    GLuint n = name_new(NAME_TAB(g_sps, g_nsps, g_capsps), sizeof(sp_t)); if (n) g_sps[n]->is_prog = 1; return n;
}
GL(glIsProgram, uint32_t, GLuint pr) { return prog_of(pr) != NULL; }
GL(glShaderSource, void, GLuint sh, GLsizei count, const GLchar *const *str, const GLint *len) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_snap_t r132_s1 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(r132_bytes(count,sizeof *str,65536)); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, str, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 { int64_t r132_n1 = (int64_t)(r132_bytes(count,sizeof *len,1<<20)); if (r132_n1 < 0 || !r132_snap_in(&r132_s1, len, (size_t)r132_n1)) { gl_error(GL_INVALID_VALUE); return; } }
 str = (__typeof__(str))r132_s0.host;
 len = (__typeof__(len))r132_s1.host;

    if (!SP_CHECK(sh, 0)) return;
    if (!ARR_OK(count) || (count && !str)) { if (count && !str) gl_error(GL_INVALID_VALUE); return; }  /* r42: count de piezas sin cota */
    shader_t *s = shader_of(sh);
    /* r40: a null piece (or a count/len sum no allocation can hold) reached
     * strlen/memcpy, and zalloc dies on the sum: a lying guest killed the
     * host instead of getting GL_INVALID_VALUE with its old source kept.
     * Validate and total first; 64 MiB is far past any real shader. */
    /* r132: cada pieza guest se copia acotada (len exacto o hasta NUL con
     * la cota total de 64 MiB); si una es ilegible, la fuente vieja queda. */
    r132_list_t r132_pieces __attribute__((cleanup(r132_list_done))) = {0};
    size_t n = 0;
    for (GLsizei i = 0; i < count; i++) {
        const GLchar *si = str[i]; GLint li = len ? len[i] : -1;   /* r172 (02-7): str[i]/len[i] releidos en la cota, la copia y el largo de cada pieza */
        if (!si) { gl_error(GL_INVALID_VALUE); return; }
        r132_snap_t piece;
        if (li >= 0) {
            if ((size_t)li > (64u << 20) - n || !r132_snap_in(&piece, si, (size_t)li)) { gl_error(GL_INVALID_VALUE); return; }
        } else if (!r132_snap_str(&piece, si, (64u << 20) - n + 1)) { gl_error(GL_INVALID_VALUE); return; }
        size_t k = li >= 0 ? (size_t)li : piece.n - 1;
        if (!r132_list_push(&r132_pieces, &piece)) { gl_error(GL_OUT_OF_MEMORY); return; }
        n += k;
    }
    free(s->src); s->src = zalloc(n + 1); s->len = 0;
    for (GLsizei i = 0; i < count; i++) { GLint li = len ? len[i] : -1; r132_snap_t *pc = &r132_pieces.v[i]; size_t k = li >= 0 ? (size_t)li : pc->n - 1; memcpy(s->src + s->len, pc->host, k); s->len += k; }   /* r172 (02-7) */
    s->len = strnlen(s->src, s->len);   // the source ends at its first NUL (gl_shaders.py hashes the same text)
    // r104: la fuente nueva invalida lo compilado de la anterior; sin
    // esto un link sin glCompileShader enlazaba el shader viejo.
    s->compiled = 0; s->info_log[0] = 0; s->si = NULL; s->fn = nil; s->no_depth = nil; s->key[0] = 0;
}
// OpenGL ES 2.0 §2.10.2: the entry point exists even with no supported binary formats.
GL(glShaderBinary, void, GLsizei count, const GLuint *shaders, GLenum format, const void *binary, GLsizei length) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(r132_bytes(count,sizeof *shaders,1<<20)); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, shaders, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 shaders = (__typeof__(shaders))r132_s0.host;

    (void)format;
    if (count < 0 || length < 0 || (count && !shaders) || (length && !binary)) { gl_error(GL_INVALID_VALUE); return; }   /*r73*/
    for (GLsizei i = 0; i < count; i++) if (!SP_CHECK(shaders[i], 0)) return;   /*r73*/
    gl_error(GL_INVALID_ENUM);
}
// The game can release the GL compiler after linking. The host owns no persistent GLSL compiler.
GL(glReleaseShaderCompiler, void, void) {}
GLB(glCompileShader, void, GLuint sh) {
    if (!SP_CHECK(sh, 0)) return;
    shader_t *s = shader_of(sh);
    /* r105: compilar sin fuente retornaba en silencio con el info log
     * vacio; el juego no tenia diagnostico de por que no enlazaba. */
    if (!s->src) { s->compiled = 0; snprintf(s->info_log, sizeof s->info_log, "shader has no source (glShaderSource was never called)"); return; }
    g_compiles++;
    uint8_t h[CC_SHA256_DIGEST_LENGTH]; CC_SHA256(s->src, (CC_LONG)s->len, h);
    for (int i = 0; i < 8; i++) snprintf(s->key + 2 * i, 3, "%02x", h[i]);
    if (s->type != GL_VERTEX_SHADER && s->type != GL_FRAGMENT_SHADER) {
        s->si = NULL; s->fn = nil; s->no_depth = nil; s->compiled = 0;
        snprintf(s->info_log, sizeof s->info_log, "shader stage %#x is not implemented in this port", s->type);
        RED1("shader stage %#x (%s) is not implemented", s->type, s->key);
        return;
    }
    int frag = s->type == GL_FRAGMENT_SHADER;
    s->si = sh_find(s->key, frag);
    @autoreleasepool {
        s->no_depth = nil;
        s->fn = s->si && g_lib ? sh_function(g_lib, s->si, &s->no_depth) : nil;
        if (g_capture_dir) sh_capture(s);
    }
    s->compiled = s->fn != nil;
    /* r102: el info log dice la verdad aunque GL_COMPILE_STATUS siga
     * reportando éxito fuera de captura (ver glGetShaderiv): un shader
     * generado en runtime que no está en la librería offline ya no
     * «compila» sin diagnóstico; el juego puede leer por qué su draw se
     * salta. La compilación GLSL en dispositivo sigue abierta. */
    if (s->fn) s->info_log[0] = 0;
    /* r246 (03-2): con fila en la tabla pero sin libreria cargada o
     * sin funcion en ella, el info log decia «no esta en la libreria»
     * igual que un shader ausente: el fallo de carga quedaba
     * disfrazado de shader no traducido y se buscaba en el sitio
     * equivocado. */
    else if (s->si && !g_lib) snprintf(s->info_log, sizeof s->info_log,
                  "%s shader %s is in the table but the shader library failed to load",
                  s->type == GL_VERTEX_SHADER ? "vertex" : "fragment", s->key);
    else if (s->si) snprintf(s->info_log, sizeof s->info_log,
                  "%s shader %s is in the table but its function is missing from the shader library",
                  s->type == GL_VERTEX_SHADER ? "vertex" : "fragment", s->key);
    else snprintf(s->info_log, sizeof s->info_log,
                  "%s shader %s is not in the prebuilt library (no on-device GLSL compiler in this port)",
                  s->type == GL_VERTEX_SHADER ? "vertex" : "fragment", s->key);
    if (s->fn) OLOG("CompileShader %s", s->key);
    else if (!g_capture_compiler) { static _Atomic int n; if (atomic_load(&n) < 50 && atomic_fetch_add(&n, 1) < 50)   /* r162 (02-3) */ GLOG("[RED] %s shader %s (%zu bytes of GLSL) is not in the library (DM_GL_CAPTURE collects it)", s->type == GL_VERTEX_SHADER ? "vertex" : "fragment", s->key, s->len); }
}
GL(glGetShaderiv, void, GLuint sh, GLenum p, GLint *v) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *v); if (r132_n0 < 0 || !r132_snap_outz(&r132_s0, v, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 v = (__typeof__(v))r132_s0.host;

    if (!OUT_OK(v)) return;   /*r72: *v=0 sobre NULL en el error*/
    if (!SP_CHECK(sh, 0)) { *v = 0; return; }
    shader_t *s = shader_of(sh);
    switch (p) {
        case GL_COMPILE_STATUS: *v = g_capture_compiler ? s->compiled : 1; return;   // normal runs report missing library entries without aborting the game (r102: el porqué va en el info log; reportar 0 sin traductor runtime abortaría juegos que hoy siguen)
        case GL_INFO_LOG_LENGTH: *v = s->info_log[0] ? (GLint)strlen(s->info_log) + 1 : 0; return;
        case GL_SHADER_TYPE: *v = s->type; return;
        case GL_SHADER_SOURCE_LENGTH: *v = s->len ? (GLint)s->len + 1 : 0; return;
        case GL_DELETE_STATUS: *v = s->deleted; return;
        case 0x91b1: *v = 1; return;   /* r201 (02-10): COMPLETION_STATUS_KHR; la traduccion es sincrona */
    }
    gl_error(GL_INVALID_ENUM); RED1("glGetShaderiv(%#x) not implemented", p); *v = 0;   /*r71*/
}
GL(glGetShaderInfoLog, void, GLuint sh, GLsizei size, GLsizei *len, GLchar *log) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_snap_t r132_s1 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *len); if (r132_n0 < 0 || !r132_snap_outz(&r132_s0, len, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 { int64_t r132_n1 = (int64_t)(r132_bytes(size,sizeof *log,1<<20)); if (r132_n1 < 0 || !r132_snap_outz(&r132_s1, log, (size_t)r132_n1)) { gl_error(GL_INVALID_VALUE); return; } }
 len = (__typeof__(len))r132_s0.host;
 log = (__typeof__(log))r132_s1.host;

    if (!SP_CHECK(sh, 0)) return;
    if (size < 0) { gl_error(GL_INVALID_VALUE); return; }
    shader_t *s = shader_of(sh);
    if (len) *len = 0;
    if (!log || size == 0) return;
    size_t c = strlen(s->info_log);
    if (c > (size_t)size - 1) c = (size_t)size - 1;
    memcpy(log, s->info_log, c); log[c] = 0;
    if (len) *len = (GLsizei)c;
}   /*r71, r102: devuelve el diagnóstico guardado al compilar*/
GL(glGetShaderSource, void, GLuint sh, GLsizei size, GLsizei *len, GLchar *src) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_snap_t r132_s1 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *len); if (r132_n0 < 0 || !r132_snap_outz(&r132_s0, len, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 { int64_t r132_n1 = (int64_t)(r132_bytes(size,sizeof *src,1<<20)); if (r132_n1 < 0 || !r132_snap_outz(&r132_s1, src, (size_t)r132_n1)) { gl_error(GL_INVALID_VALUE); return; } }
 len = (__typeof__(len))r132_s0.host;
 src = (__typeof__(src))r132_s1.host;
   // the source glShaderSource kept (Fate/hollow ataraxia REMASTERED reads it back after compiling)
    if (!SP_CHECK(sh, 0)) return;
    if (size < 0) { gl_error(GL_INVALID_VALUE); return; }
    shader_t *s = shader_of(sh);
    if (len) *len = 0;
    if (!src || size == 0) return;
    if (!s->src) { src[0] = 0; return; }
    size_t c = s->len < (size_t)size - 1 ? s->len : (size_t)size - 1;
    memcpy(src, s->src, c); src[c] = 0;
    if (len) *len = (GLsizei)c;
}
static void shader_free(GLuint sh) { shader_t *s = &g_sps[sh]->s; free(s->src); s->fn = nil; s->no_depth = nil; free(g_sps[sh]); g_sps[sh] = NULL; name_release(NAME_TAB(g_sps, g_nsps, g_capsps), sh); }
static void shader_release(GLuint *slot) {   // a program lets go of the shader in one of its stages
    GLuint sh = *slot; shader_t *s = shader_of(sh); *slot = 0;
    if (s && --s->refs <= 0 && s->deleted) shader_free(sh);
}
GL(glDeleteShader, void, GLuint sh) {
    if (!sh || !SP_CHECK(sh, 0)) return;   // 0 is silently ignored
    shader_t *s = shader_of(sh);
    OLOG("DeleteShader %u%s", sh, s->refs ? " (attached: flagged)" : "");
    if (s->refs) s->deleted = 1; else shader_free(sh);
}
// One shader per stage: attaching another replaces it (GLES refuses a second one; the shader tables have one stage each), said once: desktop GL would link both. The same
// shader again is GL_INVALID_OPERATION, and nothing changes, its count included
GL(glAttachShader, void, GLuint pr, GLuint sh) {
    if (!SP_CHECK(pr, 1) || !SP_CHECK(sh, 0)) return;
    prog_t *p = prog_of(pr); shader_t *s = shader_of(sh);
    GLuint *slot = s->type == GL_VERTEX_SHADER ? &p->vs : s->type == GL_FRAGMENT_SHADER ? &p->fs : &p->other;
    if (*slot == sh) { gl_error(GL_INVALID_OPERATION); return; }
    if (*slot && (slot == &p->vs || slot == &p->fs)) RED1("program %u: a second %s shader (%u) replaces the first (%u): desktop GL links both, the shader tables have one per stage", pr, s->type == GL_VERTEX_SHADER ? "vertex" : "fragment", sh, *slot);
    shader_release(slot); *slot = sh; s->refs++;
}
GL(glDetachShader, void, GLuint pr, GLuint sh) {
    if (!SP_CHECK(pr, 1) || !SP_CHECK(sh, 0)) return;
    prog_t *p = prog_of(pr);
    OLOG("DetachShader %u from %u", sh, pr);
    if (p->vs == sh) shader_release(&p->vs); else if (p->fs == sh) shader_release(&p->fs); else if (p->other == sh) shader_release(&p->other); else gl_error(GL_INVALID_OPERATION);   // not attached to it
}
static void prog_clear(prog_t *p) {
    for (int i = 0; i < p->nu; i++) free(p->u[i].array_units);
    p->validated = 0; p->validation_log[0] = 0;
    for (int i = 0; i < p->npc; i++) if (p->pc[i].pso) { if (E.pso == p->pc[i].pso) E.pso = NULL; CFRelease(p->pc[i].pso); }   /* r256 (03-1): idem eviccion */
    g_pc_total -= p->npc; if (g_pc_total < 0) g_pc_total = 0;   /* r256 (03-1): la cuota agregada baja con el programa */
    free(p->pc); p->pc = NULL; p->npc = p->cappc = p->pc_last = 0;   /* r152 (02-4) */
    free(p->u); p->u = NULL; p->nu = 0; free(p->blk); p->blk = NULL; p->nblk = 0; free(p->bm); p->bm = NULL; p->nbm = 0;
    free(p->ub[0]); free(p->ub[1]); p->ub[0] = p->ub[1] = NULL; p->fn[0] = p->fn[1] = p->no_depth = nil; p->linked = 0;
    p->si[0] = p->si[1] = NULL;   /* r217 (02-3): si quedaba del link anterior/fallido */
    for (int st = 0; st < 2; st++) { p->ae[st] = nil; p->ub_buf[st] = nil; p->ub_serial[st] = p->ub_written_gen[st] = 0; }
}
// Uniforms are merged by name over both stages, as GL links them; locations are consecutive integers starting at 1 (uni_loc, uni_of)
GLB(glLinkProgram, void, GLuint pr) {
    static uint32_t serials;
    if (!SP_CHECK(pr, 1)) return;
    prog_t *p = prog_of(pr);
    prog_clear(p);
    if (p->other) {
        shader_t *os = shader_of(p->other);
        RED1("program %u: unsupported shader stage %#x attached, its draws are skipped", pr, os ? os->type : 0u);
        snprintf(p->validation_log, sizeof p->validation_log, "unsupported shader stage %#x attached", os ? os->type : 0u);   /* r246 (03-1): el fallo de link solo iba al log del host; glGetProgramInfoLog devolvia vacio y el guest no tenia diagnostico, como el shader antes de r102 */
        return;
    }
    shader_t *vs = shader_of(p->vs), *fs = shader_of(p->fs);
    // A program with a vertex shader alone links in desktop GL: its draws rasterize and write depth and stencil, their colour is undefined (DOOM 3's shadow volumes,
    // drawn with colour writes off). Its fragment stage is the empty one here, and its pipelines have no fragment function and write no colour (pso_get)
    if (!vs || !vs->fn || (fs && !fs->fn)) {
        RED1("program %u: a shader is missing from the library, its draws are skipped", pr);
        snprintf(p->validation_log, sizeof p->validation_log, "a shader is missing from the prebuilt library (see the shader info log)");   /* r246 (03-1) */
        return;
    }
    static const shinfo nofrag = {.key = "none", .frag = 1, .ub_slot = -1, .arg_slot = -1};
    p->si[0] = vs->si; p->si[1] = fs ? fs->si : &nofrag; p->fn[0] = vs->fn; p->fn[1] = fs ? fs->fn : nil;
    p->no_depth = fs ? fs->no_depth : nil;
    int cap = p->si[0]->nu + p->si[0]->nt + p->si[1]->nu + p->si[1]->nt; p->u = zalloc((cap + 1) * sizeof *p->u);
    for (int st = 0; st < 2; st++) {
        const shinfo *si = p->si[st];
        if (si->nargs) {
            p->ae[st] = [p->fn[st] newArgumentEncoderWithBufferIndex:si->arg_slot];
            /* r217 (02-3): los return de fallo tras poblar si/fn/u/ae
             * dejaban el programa a medias (linked=0 pero nu/nblk/nbm
             * y punteros parciales visibles en la introspeccion).
             * prog_clear antes de volver; bind y adjuntos sobreviven. */
            if (!p->ae[st].encodedLength || p->ae[st].alignment > 256) { RED1("shader %s: invalid argument buffer layout", si->key); prog_clear(p); snprintf(p->validation_log, sizeof p->validation_log, "shader %s: invalid argument buffer layout", si->key); return; }   /* r246 (03-1): tras prog_clear, que lo borra */
        }
        p->ub[st] = zalloc(si->ub_size + 16);
        for (int i = 0; i < si->nu + si->nt; i++) {
            const char *nm = i < si->nu ? si->u[i].name : si->t[i - si->nu].name;
            puni_t *u = NULL;
            for (int j = 0; j < p->nu; j++) if (!strcmp(p->u[j].name, nm)) u = &p->u[j];
            int existed = u != NULL;   // r103: mismo nombre con tipo/cuenta incompatibles pisaba en vez de fallar el link
            if (!u) { u = &p->u[p->nu++]; strlcpy(u->name, nm, sizeof u->name); u->off[0] = u->off[1] = -1; u->slot[0] = u->slot[1] = -1; u->sampler[0] = u->sampler[1] = -1; u->unit = -1; }
            if (i < si->nu) { const shuni *m = &si->u[i];
                if (existed && (u->type != m->type || (u->count ? u->count : 1) != (m->count ? m->count : 1))) { RED1("uniform %s: conflicting type/count across stages, link failed", nm); prog_clear(p); snprintf(p->validation_log, sizeof p->validation_log, "uniform %s: conflicting type/count across stages", nm); return;   /* r246 (03-1) */ }
                u->type = m->type; u->count = m->count; u->off[st] = m->off; u->stride[st] = m->stride; }
            else {
                const shsamp *m = &si->t[i - si->nu];
                if (existed && (u->type != m->type || (u->count ? u->count : 1) != (m->count ? m->count : 1))) { RED1("uniform %s: conflicting type/count across stages, link failed", nm); prog_clear(p); snprintf(p->validation_log, sizeof p->validation_log, "uniform %s: conflicting type/count across stages", nm); return;   /* r246 (03-1) */ }
                u->type = m->type; u->slot[st] = m->slot; u->sampler[st] = m->sampler;
                u->samp_count[st] = m->count ? m->count : 1;
                u->count = m->count;
                if (m->unit >= 0) u->unit = m->unit;
            }
        }
    }
    GLint next_loc = 1;
    for (int i = 0; i < p->nu; i++) {
        puni_t *u = &p->u[i];
        u->loc = next_loc;
        next_loc += u->count ? u->count : 1;
        if (!is_samp(u->type)) continue;
        if (u->count) {
            u->array_units = zalloc(u->count * sizeof *u->array_units);
            if (u->unit >= 0) for (int k = 0; k < u->count; k++) u->array_units[k] = u->unit + k;
        }
        if (u->unit < 0) u->unit = 0;
    }
    // the game's attribute indices: glBindAttribLocation's for the inputs it names, the input's own number for the others (or the lowest index no binding took)
    const shinfo *vi = p->si[0]; uint32_t taken = 0;
    for (int s = 0; s < 16; s++) p->amap[s] = (int8_t)s;
    for (int i = 0; i < vi->na; i++) for (int j = 0; j < p->nbind; j++)
        if (!strcmp(p->bind[j].name, vi->a[i].name)) { p->amap[vi->a[i].slot] = (int8_t)p->bind[j].index; taken |= 1u << p->bind[j].index; }
    for (int i = 0; i < vi->na; i++) {
        int bound = 0; for (int j = 0; j < p->nbind; j++) bound |= !strcmp(p->bind[j].name, vi->a[i].name);
        if (bound) continue;
        int g = vi->a[i].slot; for (int n = 0; n < 16 && (taken >> g & 1); n++) g = (g + 1) % 16;
        p->amap[vi->a[i].slot] = (int8_t)g; taken |= 1u << g;
    }
    // A GLSL layout(binding=...) defines the linked block's initial binding across stages. Unqualified blocks start at zero.
    p->blk = zalloc((size_t)(p->si[0]->nb + p->si[1]->nb + 1) * sizeof *p->blk);
    for (int st = 0; st < 2; st++) for (int i = 0; i < p->si[st]->nb; i++) {
        const shblk *b = &p->si[st]->b[i]; pblk_t *x = NULL;
        for (int j = 0; j < p->nblk; j++) if (!strcmp(p->blk[j].name, b->name)) x = &p->blk[j];
        if (!x) { x = &p->blk[p->nblk++]; strlcpy(x->name, b->name, sizeof x->name); x->slot[0] = x->slot[1] = x->binding = -1; }
        if (b->binding >= 0) {
            if (x->binding >= 0 && x->binding != b->binding) { RED1("uniform block %s: conflicting bindings across stages", b->name); prog_clear(p); snprintf(p->validation_log, sizeof p->validation_log, "uniform block %s: conflicting bindings across stages", b->name); return;   /* r246 (03-1) */ }
            x->binding = b->binding;
        }
        x->slot[st] = b->slot; x->size = umax(x->size, b->size);
    }
    for (int i = 0; i < p->nblk; i++) if (p->blk[i].binding < 0) p->blk[i].binding = 0;
    // their members, merged per block by (block, name): a member's block is the one whose argument ID it names in that stage
    p->bm = zalloc((size_t)(p->si[0]->nm + p->si[1]->nm + 1) * sizeof *p->bm);
    for (int st = 0; st < 2; st++) for (int i = 0; i < p->si[st]->nm; i++) {
        const shbm *m = &p->si[st]->m[i]; int blk = -1;
        for (int j = 0; j < p->nblk; j++) if (p->blk[j].slot[st] == m->slot) blk = j;
        if (blk < 0) continue;
        pbm_t *dup = NULL; for (int j = 0; j < p->nbm; j++) if (p->bm[j].blk == blk && !strcmp(p->bm[j].name, m->name)) dup = &p->bm[j];
        if (dup) {
            // r104: mismo miembro con layout distinto entre etapas es
            // link error en el original; se descartaba en silencio y
            // la introspección reportaba el layout de la primera.
            if (dup->off != m->off || dup->count != m->count || dup->stride != m->stride ||
                dup->mstride != m->mstride || dup->type != m->type || dup->row_major != m->row_major) {
                RED1("uniform block %s member %s: conflicting layout across stages, link failed", p->blk[blk].name, m->name);
                char r246_why[160]; snprintf(r246_why, sizeof r246_why, "uniform block %s member %s: conflicting layout across stages", p->blk[blk].name, m->name);   /* r246 (03-1): el nombre sale de p->blk, que prog_clear libera */
                prog_clear(p); strlcpy(p->validation_log, r246_why, sizeof p->validation_log); return;   /* r217 (02-3) */
            }
            continue;
        }
        pbm_t *x = &p->bm[p->nbm++]; strlcpy(x->name, m->name, sizeof x->name);
        x->blk = blk; x->off = m->off; x->count = m->count; x->stride = m->stride; x->mstride = m->mstride; x->type = m->type; x->row_major = m->row_major;
    }
    p->serial = ++serials; p->ub_gen[0]++; p->ub_gen[1]++; p->linked = 1;
    OLOG("LinkProgram %u: vs %s fs %s, %d uniforms", pr, vs->key, fs ? fs->key : "none", p->nu);
}
GL(glBindAttribLocation, void, GLuint pr, GLuint index, const GLchar *name) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 if (!r132_snap_str(&r132_s0, name, 4096)) { gl_error(GL_INVALID_VALUE); return; }
 name = (__typeof__(name))r132_s0.host;
   // takes effect at the next link
    if (!SP_CHECK(pr, 1)) return;
    if (index >= 16) { gl_error(GL_INVALID_VALUE); return; }   // GL_MAX_VERTEX_ATTRIBS
    prog_t *p = prog_of(pr); if (!OUT_OK(name)) return;   /*r72: NULL en silencio*/
    /* r199 (02-2): un nombre «gl_» es reservado y GL manda
     * INVALID_OPERATION; se guardaba y al enlazar podia
     * pisar la location de un atributo del sistema. */
    if (!strncmp(name, "gl_", 3)) { gl_error(GL_INVALID_OPERATION); return; }
    int j = 0; while (j < p->nbind && strcmp(p->bind[j].name, name)) j++;
    // GL_MAX_VERTEX_ATTRIBS limits locations. Any number of names can share them before link selects the active inputs.
    if (j == p->nbind) {
        if (j == p->capbind) {
            if (j > INT_MAX / 2) { gl_error(GL_OUT_OF_MEMORY); return; }   /* r159 (02-4): 2*j sin cota int */
            int cap = j ? 2 * j : 8;
            abind_t *bindings = realloc(p->bind, cap * sizeof *bindings);
            if (!bindings) { gl_error(GL_OUT_OF_MEMORY); return; }
            p->bind = bindings; p->capbind = cap;
        }
        p->bind[j].name = strdup(name);
        if (!p->bind[j].name) { gl_error(GL_OUT_OF_MEMORY); return; }
        p->nbind++;
    }
    p->bind[j].index = (int)index;
}
// Validation is a snapshot of the linked executable and its active samplers' current units. Different sampler types cannot share a unit, and each stage must fit its limits.
GL(glValidateProgram, void, GLuint pr) {
    if (!SP_CHECK(pr, 1)) return;
    prog_t *p = prog_of(pr); p->validated = 0; p->validation_log[0] = 0;
    const char *why = p->linked ? NULL : "program has no linked executable";
    uint8_t types[NUNITS] = {0}; int counts[2] = {0};
    for (int i = 0; !why && i < p->nu; i++) {
        const puni_t *u = &p->u[i]; if (!is_samp(u->type)) continue;
        for (int k = 0; !why && k < (u->count ? u->count : 1); k++) {
            int unit = u->count ? u->array_units[k] : u->unit;
            if (unit < 0 || unit >= NUNITS) why = "sampler unit is outside GL_MAX_COMBINED_TEXTURE_IMAGE_UNITS";
            else if (types[unit] && types[unit] != u->type) why = "samplers of different types use the same texture unit";
            else types[unit] = u->type;
        }
        for (int st = 0; st < 2; st++) counts[st] += u->samp_count[st];
    }
    if (!why && (counts[0] > 16 || counts[1] > 32 || counts[0] + counts[1] > NUNITS)) why = "active samplers exceed the texture image unit limits";
    if (why) strlcpy(p->validation_log, why, sizeof p->validation_log); else p->validated = 1;
}
GL(glGetProgramiv, void, GLuint pr, GLenum p, GLint *v) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *v); if (r132_n0 < 0 || !r132_snap_outz(&r132_s0, v, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 v = (__typeof__(v))r132_s0.host;

    if (!OUT_OK(v)) return;   /*r72*/
    if (!SP_CHECK(pr, 1)) { *v = 0; return; }
    prog_t *x = prog_of(pr);
    switch (p) {
        case GL_LINK_STATUS: *v = g_capture_compiler ? x->linked : 1; return;
        case GL_VALIDATE_STATUS: *v = x->validated; return;
        case GL_INFO_LOG_LENGTH: *v = x->validation_log[0] ? (GLint)strlen(x->validation_log) + 1 : 0; return;
        case GL_ACTIVE_UNIFORMS: *v = x->nu + x->nbm; return;
        case GL_ACTIVE_UNIFORM_MAX_LENGTH: {
            int m = 0;
            for (int i = 0; i < x->nu; i++) m = (int)umax(m, (uint32_t)strlen(x->u[i].name) + (x->u[i].count ? 3 : 0) + 1);
            for (int i = 0; i < x->nbm; i++) m = (int)umax(m, (uint32_t)strlen(x->bm[i].name) + (x->bm[i].count ? 3 : 0) + 1);
            *v = m; return;
        }
        case 0x8a35: { int m = 0; for (int i = 0; i < x->nblk; i++) m = (int)umax(m, (uint32_t)strlen(x->blk[i].name) + 1); *v = m; return; }   // ACTIVE_UNIFORM_BLOCK_MAX_NAME_LENGTH
        case 0x8a36: *v = x->nblk; return;   // ACTIVE_UNIFORM_BLOCKS
        case GL_ATTACHED_SHADERS: *v = (x->vs != 0) + (x->fs != 0) + (x->other != 0); return;
        case GL_ACTIVE_ATTRIBUTES:
        case GL_ACTIVE_ATTRIBUTE_MAX_LENGTH: {
            const shinfo *vs = x->linked ? x->si[0] : NULL;
            int n = vs ? vs->na : 0;
            if (p == GL_ACTIVE_ATTRIBUTES) { *v = n; return; }
            *v = 0;
            for (int i = 0; i < n; i++) *v = (GLint)umax((uint32_t)*v, (uint32_t)strlen(vs->a[i].name) + 1);
            return;
        }
        case GL_DELETE_STATUS: *v = x->deleted; return;
        case 0x8258: *v = x->separable; return;   /* r66: PROGRAM_SEPARABLE */
        case 0x8741: *v = 0; return;   /* r66: PROGRAM_BINARY_LENGTH, sin formatos binarios */
        case 0x8257: *v = x->bin_retr; return;   /* r66: PROGRAM_BINARY_RETRIEVABLE_HINT */
        /* r201 (02-5): TF/atomic caian a INVALID_ENUM; no hay
         * setter de varyings ni atomicos servidos, asi que el
         * defecto (interleaved, 0 varyings, 0 buffers) es el
         * estado real. */
        case 0x8c7f: *v = 0x8c8c; return;   // TRANSFORM_FEEDBACK_BUFFER_MODE = INTERLEAVED_ATTRIBS
        case 0x8c83: case 0x8c76: case 0x92d9: *v = 0; return;   // TF_VARYINGS, TF_VARYING_MAX_LENGTH, ACTIVE_ATOMIC_COUNTER_BUFFERS
        case 0x91b1: *v = 1; return;   /* r201 (02-10): COMPLETION_STATUS_KHR, gemelo del shader */
    }
    gl_error(GL_INVALID_ENUM); RED1("glGetProgramiv(%#x) not implemented", p); *v = 0;   /*r71*/
}
static void prog_free(GLuint pr) {   // the program goes, and its attachments with it
    prog_t *p = &g_sps[pr]->p;
    for (int i = 0; i < p->nbind; i++) free(p->bind[i].name);
    free(p->bind);
    for (int i = 0; i < p->nfbind; i++) free(p->fbind[i].name);   /* r66 */
    free(p->fbind);
    prog_clear(p); shader_release(&p->vs); shader_release(&p->fs); shader_release(&p->other); free(g_sps[pr]); g_sps[pr] = NULL; name_release(NAME_TAB(g_sps, g_nsps, g_capsps), pr);
}
static int program_current(GLuint name);
// As in GL, the current program deleted stays in use, its draws going on, until another is made current
GL(glDeleteProgram, void, GLuint pr) {
    if (!pr || !SP_CHECK(pr, 1)) return;   // 0 is silently ignored
    prog_t *p = prog_of(pr);
    int in_use = program_current(pr);
    OLOG("DeleteProgram %u%s", pr, in_use ? " (current: flagged)" : "");
    if (in_use) p->deleted = 1; else prog_free(pr);
}
GL(glUseProgram, void, GLuint pr) {
    if (pr && !SP_CHECK(pr, 1)) return;   // an error leaves the current program as it is
    GLuint old = S.prog; S.prog = pr;
    prog_t *o = prog_of(old); if (old != pr && o && o->deleted && !program_current(old)) prog_free(old);
}
GL(glGetAttribLocation, GLint, GLuint pr, const GLchar *name) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 if (!r132_snap_str(&r132_s0, name, 4096)) return -1;
 name = (__typeof__(name))r132_s0.host;

    if (!SP_CHECK(pr, 1) || !name) return -1;   // r40: strcmp on a null guest name
    prog_t *p = prog_of(pr); if (!p->linked) return -1;
    /* r154 (02-5): escaneo strcmp por llamada, como el uniform de
     * r153 (02-9); ultimo acierto validado contra la tabla viva
     * (nombre y slot actuales, location recalculada de amap). */
    static prog_t *last_p; static int last_i = -1, last_slot; static char last_nm[128];
    if (p == last_p && last_i >= 0 && last_i < p->si[0]->na && !strcmp(last_nm, name)
        && !strcmp(p->si[0]->a[last_i].name, name) && p->si[0]->a[last_i].slot == last_slot)
        return p->amap[last_slot];
    for (int i = 0; i < p->si[0]->na; i++) if (!strcmp(p->si[0]->a[i].name, name)) {
        if (strlen(name) < sizeof last_nm) { last_p = p; last_i = i; last_slot = p->si[0]->a[i].slot; strlcpy(last_nm, name, sizeof last_nm); }
        return p->amap[p->si[0]->a[i].slot];
    }
    return -1;
}
// The enumeration index is the attribute's row in the linked vertex table, independent of its bound location.
GL(glGetActiveAttrib, void, GLuint pr, GLuint index, GLsizei size, GLsizei *len, GLint *count, GLenum *type, GLchar *name) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_snap_t r132_s1 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_snap_t r132_s2 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_snap_t r132_s3 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *len); if (r132_n0 < 0 || !r132_snap_outz(&r132_s0, len, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 { int64_t r132_n1 = (int64_t)(sizeof *count); if (r132_n1 < 0 || !r132_snap_outz(&r132_s1, count, (size_t)r132_n1)) { gl_error(GL_INVALID_VALUE); return; } }
 { int64_t r132_n2 = (int64_t)(sizeof *type); if (r132_n2 < 0 || !r132_snap_outz(&r132_s2, type, (size_t)r132_n2)) { gl_error(GL_INVALID_VALUE); return; } }
 { int64_t r132_n3 = (int64_t)(r132_bytes(size,sizeof *name,1<<20)); if (r132_n3 < 0 || !r132_snap_outz(&r132_s3, name, (size_t)r132_n3)) { gl_error(GL_INVALID_VALUE); return; } }
 len = (__typeof__(len))r132_s0.host;
 count = (__typeof__(count))r132_s1.host;
 type = (__typeof__(type))r132_s2.host;
 name = (__typeof__(name))r132_s3.host;

    if (!SP_CHECK(pr, 1)) return;
    prog_t *p = prog_of(pr);
    const shinfo *vs = p->linked ? p->si[0] : NULL;
    if (size < 0 || !vs || index >= (GLuint)vs->na) { gl_error(GL_INVALID_VALUE); return; }
    const shattr *a = &vs->a[index];
    size_t copied = 0;
    if (name && size > 0) copied = umin((uint32_t)strlcpy(name, a->name, (size_t)size), (uint32_t)size - 1);
    if (len) *len = (GLsizei)copied;
    if (count) *count = 1;
    if (type) *type = g_tenums[a->type];
}
GL(glGetProgramInfoLog, void, GLuint pr, GLsizei size, GLsizei *len, GLchar *log) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_snap_t r132_s1 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *len); if (r132_n0 < 0 || !r132_snap_outz(&r132_s0, len, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 { int64_t r132_n1 = (int64_t)(r132_bytes(size,sizeof *log,1<<20)); if (r132_n1 < 0 || !r132_snap_outz(&r132_s1, log, (size_t)r132_n1)) { gl_error(GL_INVALID_VALUE); return; } }
 len = (__typeof__(len))r132_s0.host;
 log = (__typeof__(log))r132_s1.host;

    if (len) *len = 0;
    prog_t *p = prog_of(pr); if (!p) { (void)SP_CHECK(pr, 1); return; }
    if (size < 0) { gl_error(GL_INVALID_VALUE); return; }
    if (log && size > 0) { strlcpy(log, p->validation_log, (size_t)size); if (len) *len = (GLsizei)strlen(log); }
}
// The uniforms in the order of the program's table (both stages merged, samplers among them): an array's name ends in [0], as GL reports it (LÖVE's mapActiveUniforms)
// then the members of the named blocks (pbm_t)
static int active_uniform(const prog_t *p, GLuint index, const char **nm, int *count, int *type) {
    if (!p || !p->linked || index >= (GLuint)(p->nu + p->nbm)) return 0;
    if (index < (GLuint)p->nu) { *nm = p->u[index].name; *count = p->u[index].count; *type = p->u[index].type; }
    else { const pbm_t *m = &p->bm[index - p->nu]; *nm = m->name; *count = m->count; *type = m->type; }
    return 1;
}
GL(glGetActiveUniform, void, GLuint pr, GLuint index, GLsizei size, GLsizei *len, GLint *count, GLenum *type, GLchar *name) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_snap_t r132_s1 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_snap_t r132_s2 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_snap_t r132_s3 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *len); if (r132_n0 < 0 || !r132_snap_outz(&r132_s0, len, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 { int64_t r132_n1 = (int64_t)(sizeof *count); if (r132_n1 < 0 || !r132_snap_outz(&r132_s1, count, (size_t)r132_n1)) { gl_error(GL_INVALID_VALUE); return; } }
 { int64_t r132_n2 = (int64_t)(sizeof *type); if (r132_n2 < 0 || !r132_snap_outz(&r132_s2, type, (size_t)r132_n2)) { gl_error(GL_INVALID_VALUE); return; } }
 { int64_t r132_n3 = (int64_t)(r132_bytes(size,sizeof *name,1<<20)); if (r132_n3 < 0 || !r132_snap_outz(&r132_s3, name, (size_t)r132_n3)) { gl_error(GL_INVALID_VALUE); return; } }
 len = (__typeof__(len))r132_s0.host;
 count = (__typeof__(count))r132_s1.host;
 type = (__typeof__(type))r132_s2.host;
 name = (__typeof__(name))r132_s3.host;

    const char *un; int ucount, utype;
    if (!SP_CHECK(pr, 1)) return;   /*r72: gemelo Name si validaba; invalido en silencio*/
    if (size < 0) { gl_error(GL_INVALID_VALUE); return; }
    if (!active_uniform(prog_of(pr), index, &un, &ucount, &utype)) { gl_error(GL_INVALID_VALUE); if (len) *len = 0; if (name && size > 0) name[0] = 0; return; }
    char nm[128];
    snprintf(nm, sizeof nm, "%s%s", un, ucount ? "[0]" : "");
    if (name && size > 0) strlcpy(name, nm, (size_t)size);
    if (len) *len = name && size > 0 ? (GLsizei)umin((uint32_t)strlen(nm), (uint32_t)size - 1) : 0;
    if (count) *count = ucount ? ucount : 1;
    if (type) *type = g_tenums[utype];
}
GL(glGetActiveUniformName, void, GLuint pr, GLuint index, GLsizei size, GLsizei *len, GLchar *name) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_snap_t r132_s1 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *len); if (r132_n0 < 0 || !r132_snap_outz(&r132_s0, len, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 { int64_t r132_n1 = (int64_t)(r132_bytes(size,sizeof *name,1<<20)); if (r132_n1 < 0 || !r132_snap_outz(&r132_s1, name, (size_t)r132_n1)) { gl_error(GL_INVALID_VALUE); return; } }
 len = (__typeof__(len))r132_s0.host;
 name = (__typeof__(name))r132_s1.host;

    if (!SP_CHECK(pr, 1)) return;
    if (size < 0) { gl_error(GL_INVALID_VALUE); return; }
    const char *un; int ucount, utype;
    if (!active_uniform(prog_of(pr), index, &un, &ucount, &utype)) { gl_error(GL_INVALID_VALUE); return; }
    char nm[128];
    snprintf(nm, sizeof nm, "%s%s", un, ucount ? "[0]" : "");
    if (name && size > 0) strlcpy(name, nm, (size_t)size);
    if (len) *len = name && size > 0 ? (GLsizei)umin((uint32_t)strlen(nm), (uint32_t)size - 1) : 0;
}
GL(glGetUniformIndices, void, GLuint pr, GLsizei count, const GLchar *const *names, GLuint *indices) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_snap_t r132_s1 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(r132_bytes(count,sizeof *names,65536)); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, names, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 { int64_t r132_n1 = (int64_t)(r132_bytes(count,sizeof *indices,1<<20)); if (r132_n1 < 0 || !r132_snap_outz(&r132_s1, indices, (size_t)r132_n1)) { gl_error(GL_INVALID_VALUE); return; } }
 names = (__typeof__(names))r132_s0.host;
 indices = (__typeof__(indices))r132_s1.host;
 r132_list_t r132_l __attribute__((cleanup(r132_list_done))) = {0};
 for (GLsizei r132_i = 0; r132_i < count; r132_i++) if (!r132_list_add_str(&r132_l, &names[r132_i], 4096)) { gl_error(GL_INVALID_VALUE); return; }

    if (!SP_CHECK(pr, 1)) return;
    if (!ARR_OK(count) || (count && (!OUT_OK(names) || !OUT_OK(indices)))) return;   /*r72: leia/escribia NULL*/
    prog_t *p = prog_of(pr);
    for (GLsizei k = 0; k < count; k++) {
        indices[k] = 0xffffffffu;
        if (!p->linked || !names || !names[k]) continue;
        char want[128]; strlcpy(want, names[k], sizeof want);
        size_t wl = strlen(want);
        int want_arr = wl >= 3 && !strcmp(want + wl - 3, "[0]");
        if (want_arr) want[wl - 3] = 0;
        for (GLuint i = 0; i < (GLuint)(p->nu + p->nbm); i++) {
            const char *un; int ucount, utype;
            if (!active_uniform(p, i, &un, &ucount, &utype)) continue;
            if (!strcmp(un, want) && (!want_arr || ucount)) { indices[k] = i; break; }
        }
    }
}
// A property of each of n active uniforms: a default uniform has no block (index, offset and strides -1); a block member has its block index and reflected layout
GL(glGetActiveUniformsiv, void, GLuint pr, GLsizei n, const GLuint *idx, GLenum pname, GLint *v) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_snap_t r132_s1 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(r132_bytes(n,sizeof *idx,1<<20)); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, idx, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 { int64_t r132_n1 = (int64_t)(r132_bytes(n,sizeof *v,65536)); if (r132_n1 < 0 || !r132_snap_outz(&r132_s1, v, (size_t)r132_n1)) { gl_error(GL_INVALID_VALUE); return; } }
 idx = (__typeof__(idx))r132_s0.host;
 v = (__typeof__(v))r132_s1.host;

    if (!SP_CHECK(pr, 1)) return;
    prog_t *p = prog_of(pr);
    if (!ARR_OK(n) || (n && (!OUT_OK(idx) || !OUT_OK(v)))) return;   /*r72*/
    if (pname < 0x8a37 || pname > 0x8a3e) {
        RED1("glGetActiveUniformsiv(%#x) not implemented", pname);
        if (pname != 0x92da) gl_error(GL_INVALID_ENUM);   // 0x92da is GL_UNIFORM_ATOMIC_COUNTER_BUFFER_INDEX (host gap, not caller misuse)
        return;
    }
    for (GLsizei i = 0; i < n; i++) {
        const char *nm; int count, type;
        if (!active_uniform(p, idx[i], &nm, &count, &type)) { gl_error(GL_INVALID_VALUE); return; }
    }
    for (GLsizei i = 0; i < n; i++) {
        const char *nm; int count, type; active_uniform(p, idx[i], &nm, &count, &type);
        const pbm_t *m = idx[i] >= (GLuint)p->nu ? &p->bm[idx[i] - p->nu] : NULL;
        switch (pname) {
            case 0x8a37: v[i] = (GLint)g_tenums[type]; break;                                       // UNIFORM_TYPE
            case 0x8a38: v[i] = count ? count : 1; break;                                           // UNIFORM_SIZE
            case 0x8a39: v[i] = (GLint)strlen(nm) + (count ? 3 : 0) + 1; break;                     // UNIFORM_NAME_LENGTH (with [0] and the NUL)
            case 0x8a3a: v[i] = m ? m->blk : -1; break;                                             // UNIFORM_BLOCK_INDEX
            case 0x8a3b: v[i] = m ? (GLint)m->off : -1; break;                                      // UNIFORM_OFFSET
            case 0x8a3c: v[i] = m ? (count ? (GLint)m->stride : 0) : -1; break;                     // UNIFORM_ARRAY_STRIDE
            case 0x8a3d: v[i] = m ? (GLint)m->mstride : -1; break;                                  // UNIFORM_MATRIX_STRIDE
            case 0x8a3e: v[i] = m ? (GLint)m->row_major : 0; break;                                 // UNIFORM_IS_ROW_MAJOR
        }
    }
}
GL(glGetShaderPrecisionFormat, void, GLenum stage, GLenum prec, GLint *range, GLint *precision) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_snap_t r132_s1 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(2*sizeof *range); if (r132_n0 < 0 || !r132_snap_outz(&r132_s0, range, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 { int64_t r132_n1 = (int64_t)(sizeof *precision); if (r132_n1 < 0 || !r132_snap_outz(&r132_s1, precision, (size_t)r132_n1)) { gl_error(GL_INVALID_VALUE); return; } }
 range = (__typeof__(range))r132_s0.host;
 precision = (__typeof__(precision))r132_s1.host;

    if ((stage != GL_VERTEX_SHADER && stage != GL_FRAGMENT_SHADER) || prec < 0x8df0 || prec > 0x8df5) { gl_error(GL_INVALID_ENUM); return; }   /*r71*/
    int fl = prec <= 0x8df2;
    if (range) { range[0] = fl ? 127 : 31; range[1] = fl ? 127 : 30; }
    if (precision) *precision = fl ? 23 : 0;
}
// Consecutive 1-based locations (OpenGL §7.6: array elements take consecutive locations, and skipping 0 avoids games like Mega Man Legacy Collection that treat 0 as
// "not found", while keeping locations small enough for engines like Eigengrau's Core Engine that store locations in int8_t).
static GLint uni_loc(const prog_t *p, int i, int el) { return p->u[i].loc + el; }
static int uni_of(const prog_t *p, GLint loc, int *el) {   // the uniform index of loc in p, or -1; el: its array element
    if (!p || !p->linked || loc < 1) return -1;
    for (int i = 0; i < p->nu; i++) {
        __auto_type u = &p->u[i]; int uloc = u->loc;   /* r171 (02-4): p->u[i].loc/count recalculados por uniforme */
        int n = u->count ? u->count : 1;   /* r171 (02-4) */
        if (loc >= uloc && loc < uloc + n) {   /* r171 (02-4) */
            if (el) *el = loc - uloc;   /* r171 (02-4) */
            return i;
        }
    }
    return -1;
}
GL(glGetUniformLocation, GLint, GLuint pr, const GLchar *name) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 if (!r132_snap_str(&r132_s0, name, 4096)) return -1;
 name = (__typeof__(name))r132_s0.host;

    if (!SP_CHECK(pr, 1) || !OUT_OK(name)) return -1;   /*r72*/
    prog_t *p = prog_of(pr); if (!p->linked) return -1;   // r40: strlcpy on a null guest name
    char nm[64]; strlcpy(nm, name, sizeof nm); int elem = 0;
    // Only a trailing index selects a leaf array element. Keep lights[1].color intact.
    char *br = strrchr(nm, '[');
    /* r192 (02-2): atoi sin cota era UB con un indice enorme y
     * aceptaba «lights[1abc]», «lights[]» o «lights[ 1]» como
     * elemento valido. Solo digitos entre [ y ], con saturacion:
     * fuera de rango cae en la cota de count de abajo (-1). */
    if (br && nm[strlen(nm) - 1] == ']') {
        long v = 0; int ok = br[1] != ']';
        for (char *q = br + 1; *q != ']'; q++) {
            if (*q < '0' || *q > '9') { ok = 0; break; }
            if (v < 100000000L) v = v * 10 + (*q - '0');
        }
        if (!ok) return -1;
        elem = (int)v; *br = 0;
    }
    /* r153 (02-9): el guest puede pedir la misma location por
     * frame y cada vez se escaneaban los uniformes con strcmp.
     * Ultimo acierto validado contra la tabla viva (programa,
     * indice dentro de nu, nombre y count actuales): un relink
     * que cambie la tabla no casa y se escanea como siempre. */
    static prog_t *last_p; static int last_i = -1, last_count; static char last_nm[64];
    if (p == last_p && last_i >= 0 && last_i < p->nu && !strcmp(last_nm, nm) &&
        !strcmp(p->u[last_i].name, nm) && p->u[last_i].count == last_count)
        return (elem < 0 || elem >= (last_count ? last_count : 1)) ? -1 : uni_loc(p, last_i, elem);
    for (int i = 0; i < p->nu; i++) if (!strcmp(p->u[i].name, nm)) {
        last_p = p; last_i = i; last_count = p->u[i].count; strlcpy(last_nm, nm, sizeof last_nm);
        return (elem < 0 || elem >= (p->u[i].count ? p->u[i].count : 1)) ? -1 : uni_loc(p, i, elem);
    }
    return -1;
}
// Named uniform blocks: an index is the block's place in the program's list (prog_t.blk), GL_INVALID_INDEX for a name it has not
GL(glGetUniformBlockIndex, GLuint, GLuint pr, const GLchar *name) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 if (!r132_snap_str(&r132_s0, name, 4096)) return 0xffffffffu;   /* r192 (02-10): nombre nulo/ilegible devolvia 0, un bloque valido; el cuerpo y glGetProgramResourceIndex devuelven GL_INVALID_INDEX */
 name = (__typeof__(name))r132_s0.host;

    if (!SP_CHECK(pr, 1) || !OUT_OK(name)) return 0xffffffffu;   /*r73*/
    prog_t *p = prog_of(pr);
    /* r154 (02-6): idem escaneo por llamada; ultimo acierto
     * validado contra blk vivo. */
    static prog_t *last_p; static int last_i = -1; static char last_nm[128];
    if (p->linked && name && p == last_p && last_i >= 0 && last_i < p->nblk
        && !strcmp(last_nm, name) && !strcmp(p->blk[last_i].name, name)) return (GLuint)last_i;
    if (p->linked && name) for (int i = 0; i < p->nblk; i++) if (!strcmp(p->blk[i].name, name)) {
        if (strlen(name) < sizeof last_nm) { last_p = p; last_i = i; strlcpy(last_nm, name, sizeof last_nm); }
        return (GLuint)i;
    }
    return 0xffffffffu;
}
GL(glUniformBlockBinding, void, GLuint pr, GLuint index, GLuint binding) {
    if (!SP_CHECK(pr, 1)) return;
    prog_t *p = prog_of(pr);
    if (index >= (GLuint)p->nblk || binding >= NUBO) { gl_error(GL_INVALID_VALUE); return; }
    p->blk[index].binding = binding;
}
GL(glGetActiveUniformBlockName, void, GLuint pr, GLuint index, GLsizei size, GLsizei *len, GLchar *name) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_snap_t r132_s1 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *len); if (r132_n0 < 0 || !r132_snap_outz(&r132_s0, len, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 { int64_t r132_n1 = (int64_t)(r132_bytes(size,sizeof *name,1<<20)); if (r132_n1 < 0 || !r132_snap_outz(&r132_s1, name, (size_t)r132_n1)) { gl_error(GL_INVALID_VALUE); return; } }
 len = (__typeof__(len))r132_s0.host;
 name = (__typeof__(name))r132_s1.host;

    if (!SP_CHECK(pr, 1)) return;
    prog_t *p = prog_of(pr);
    if (size < 0 || index >= (GLuint)p->nblk) { gl_error(GL_INVALID_VALUE); return; }
    const char *bn = p->blk[index].name;
    if (name && size > 0) strlcpy(name, bn, (size_t)size);
    if (len) *len = name && size > 0 ? (GLsizei)umin((uint32_t)strlen(bn), (uint32_t)size - 1) : 0;
}
GL(glGetActiveUniformBlockiv, void, GLuint pr, GLuint index, GLenum pname, GLint *v) {
    if (!OUT_OK(v) || !SP_CHECK(pr, 1)) return;   /*r72*/
    prog_t *p = prog_of(pr);
    if (index >= (GLuint)p->nblk) { gl_error(GL_INVALID_VALUE); return; }
    GLint one;   /* r132: staging host, entrega exacta */
    switch (pname) {
        case 0x8a3f: one = (GLint)p->blk[index].binding; break;
        case 0x8a40: one = (GLint)p->blk[index].size; break;
        case 0x8a41: one = (GLint)strlen(p->blk[index].name) + 1; break;
        case 0x8a42: { int n = 0; for (int j = 0; j < p->nbm; j++) n += p->bm[j].blk == (int)index; one = n; break; }
        case 0x8a43: { GLint *idx = malloc((size_t)(p->nbm ? p->nbm : 1) * 4); if (!idx) { gl_error(GL_OUT_OF_MEMORY); return; }
                       int k = 0; for (int j = 0; j < p->nbm; j++) if (p->bm[j].blk == (int)index) idx[k++] = p->nu + j;
                       int bad = k && plat_mem_write((uint64_t)(uintptr_t)v, idx, (size_t)k * 4); free(idx);
                       if (bad) gl_error(GL_INVALID_VALUE); return; }
        case 0x8a44: one = p->blk[index].slot[0] >= 0; break;
        /* r200 (02-9): REFERENCED_BY_GEOMETRY_SHADER
         * (0x8a45, entre vertex y fragment) caia a RED sin
         * escribir; no hay etapa de geometria, es 0. */
        case 0x8a45: one = 0; break;
        case 0x8a46: one = p->blk[index].slot[1] >= 0; break;
        /* r202 (02-9): REFERENCED_BY_TESS_CONTROL/
         * EVALUATION/COMPUTE caian al default; no hay esas
         * etapas, es 0 como geometry (r200). */
        case 0x92c8: case 0x92c9: case 0x92ca: one = 0; break;
        /* r202 (02-10): un pname invalido solo dejaba RED
         * sin escribir ni error GL; glGetError decia
         * NO_ERROR. */
        default: RED1("glGetActiveUniformBlockiv(%#x) not implemented", pname); gl_error(GL_INVALID_ENUM); return;
    }
    if (plat_mem_write((uint64_t)(uintptr_t)v, &one, 4)) gl_error(GL_INVALID_VALUE);
}
/* r64: introspección por recurso (core 4.3) ausente con glGetActiveUniform/Attrib/Block servidos: el guest moderno que
 * enumera así recibía nulo. Se sirve de las mismas tablas (uniforms, bloques, entradas de vértice); PROGRAM_OUTPUT y
 * SSBO/atómicos no están en la tabla de shaders: RED y 0 recursos, menor declarado. */
enum { RI_UNIFORM = 0x92e1, RI_UNIFORM_BLOCK = 0x92e2, RI_PROGRAM_INPUT = 0x92e3 };
static int ri_count(const prog_t *p, GLenum iface) {
    if (!p || !p->linked) return 0;
    return iface == RI_UNIFORM ? p->nu + p->nbm : iface == RI_UNIFORM_BLOCK ? p->nblk : iface == RI_PROGRAM_INPUT ? p->si[0]->na : -1;
}
static const char *ri_name(const prog_t *p, GLenum iface, GLuint i, int *count) {
    *count = 0;
    if (iface == RI_UNIFORM) { const char *nm; int type; return active_uniform(p, i, &nm, count, &type) ? nm : NULL; }
    if (iface == RI_UNIFORM_BLOCK) return i < (GLuint)p->nblk ? p->blk[i].name : NULL;
    if (iface == RI_PROGRAM_INPUT) return i < (GLuint)p->si[0]->na ? p->si[0]->a[i].name : NULL;
    return NULL;
}
GL(glGetProgramInterfaceiv, void, GLuint pr, GLenum iface, GLenum pname, GLint *v) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *v); if (r132_n0 < 0 || !r132_snap_outz(&r132_s0, v, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 v = (__typeof__(v))r132_s0.host;

    if (!SP_CHECK(pr, 1) || !v) return;
    prog_t *p = prog_of(pr); int n = ri_count(p, iface);
    if (n < 0) { RED1("glGetProgramInterfaceiv interface %#x not implemented (0 resources)", iface); *v = 0; return; }
    if (pname == 0x92f5) { *v = n; return; }   // ACTIVE_RESOURCES
    if (pname == 0x92f6) {   // MAX_NAME_LENGTH
        int m = 0; for (int i = 0; i < n; i++) { int c; const char *nm = ri_name(p, iface, (GLuint)i, &c); if (nm) m = (int)umax((uint32_t)m, (uint32_t)strlen(nm) + (c ? 3 : 0) + 1); }
        *v = m; return;
    }
    if (pname == 0x92f7) {   // MAX_NUM_ACTIVE_VARIABLES
        int m = 0;
        if (iface == RI_UNIFORM_BLOCK) for (int b = 0; b < p->nblk; b++) { int k = 0; for (int j = 0; j < p->nbm; j++) k += p->bm[j].blk == b; m = k > m ? k : m; }
        *v = m; return;
    }
    RED1("glGetProgramInterfaceiv(%#x) not implemented", pname); *v = 0;
}
GL(glGetProgramResourceIndex, GLuint, GLuint pr, GLenum iface, const GLchar *name) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 if (!r132_snap_str(&r132_s0, name, 4096)) return 0xffffffffu;
 name = (__typeof__(name))r132_s0.host;

    if (!SP_CHECK(pr, 1) || !name) return 0xffffffffu;
    prog_t *p = prog_of(pr); int n = ri_count(p, iface);
    if (n < 0) { RED1("glGetProgramResourceIndex interface %#x not implemented", iface); return 0xffffffffu; }
    char want[128]; strlcpy(want, name, sizeof want);
    size_t wl = strlen(want); int want_arr = wl >= 3 && !strcmp(want + wl - 3, "[0]");
    if (want_arr) want[wl - 3] = 0;
    /* r154 (02-7): idem escaneo ri_name por llamada; ultimo
     * acierto validado (iface, indice en rango, nombre y count
     * actuales). */
    static prog_t *last_p; static GLenum last_iface; static int last_i = -1, last_arr; static char last_want[128];
    if (p == last_p && iface == last_iface && last_i >= 0 && last_i < n && last_arr == want_arr && !strcmp(last_want, want)) {
        int c; const char *nm = ri_name(p, iface, (GLuint)last_i, &c);
        if (nm && !strcmp(nm, want) && (!want_arr || c)) return (GLuint)last_i;
    }
    for (int i = 0; i < n; i++) { int c; const char *nm = ri_name(p, iface, (GLuint)i, &c); if (nm && !strcmp(nm, want) && (!want_arr || c)) {
        last_p = p; last_iface = iface; last_i = i; last_arr = want_arr; strlcpy(last_want, want, sizeof last_want);
        return (GLuint)i;
    } }
    return 0xffffffffu;
}
GL(glGetProgramResourceName, void, GLuint pr, GLenum iface, GLuint index, GLsizei size, GLsizei *len, GLchar *name) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_snap_t r132_s1 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *len); if (r132_n0 < 0 || !r132_snap_outz(&r132_s0, len, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 { int64_t r132_n1 = (int64_t)(r132_bytes(size,sizeof *name,1<<20)); if (r132_n1 < 0 || !r132_snap_outz(&r132_s1, name, (size_t)r132_n1)) { gl_error(GL_INVALID_VALUE); return; } }
 len = (__typeof__(len))r132_s0.host;
 name = (__typeof__(name))r132_s1.host;

    if (!SP_CHECK(pr, 1)) return;
    if (size < 0) { gl_error(GL_INVALID_VALUE); return; }
    prog_t *p = prog_of(pr); int c = 0; const char *nm = p->linked ? ri_name(p, iface, index, &c) : NULL;
    if (!nm) { gl_error(GL_INVALID_VALUE); return; }
    char full[160]; snprintf(full, sizeof full, "%s%s", nm, c ? "[0]" : "");
    if (name && size > 0) strlcpy(name, full, (size_t)size);
    if (len) *len = name && size > 0 ? (GLsizei)umin((uint32_t)strlen(full), (uint32_t)size - 1) : 0;
}
GL(glGetProgramResourceiv, void, GLuint pr, GLenum iface, GLuint index, GLsizei nprops, const GLenum *props, GLsizei size, GLsizei *len, GLint *v) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_snap_t r132_s1 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_snap_t r132_s2 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(r132_bytes(nprops,sizeof *props,1<<20)); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, props, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 { int64_t r132_n1 = (int64_t)(sizeof *len); if (r132_n1 < 0 || !r132_snap_outz(&r132_s1, len, (size_t)r132_n1)) { gl_error(GL_INVALID_VALUE); return; } }
 { int64_t r132_n2 = (int64_t)(r132_bytes(size,sizeof *v,1<<20)); if (r132_n2 < 0 || !r132_snap_outz(&r132_s2, v, (size_t)r132_n2)) { gl_error(GL_INVALID_VALUE); return; } }
 props = (__typeof__(props))r132_s0.host;
 len = (__typeof__(len))r132_s1.host;
 v = (__typeof__(v))r132_s2.host;

    if (!SP_CHECK(pr, 1)) return;
    if (nprops < 0 || size < 0 || (nprops && (!props || !v))) { gl_error(GL_INVALID_VALUE); return; }
    prog_t *p = prog_of(pr); int cnt = 0; const char *nm = p->linked ? ri_name(p, iface, index, &cnt) : NULL;
    if (!nm) { gl_error(GL_INVALID_VALUE); return; }
    GLsizei written = 0;
    for (GLsizei i = 0; i < nprops && written < size; i++) {
        GLint val = 0; int nvals = 1;
        switch (props[i]) {
            case 0x92f9: val = (GLint)strlen(nm) + (cnt ? 3 : 0) + 1; break;   // NAME_LENGTH
            case 0x92fa:   // TYPE
                if (iface == RI_UNIFORM) { const char *u; int c, t; active_uniform(p, index, &u, &c, &t); val = (GLint)g_tenums[t]; }
                else if (iface == RI_PROGRAM_INPUT) val = (GLint)g_tenums[p->si[0]->a[index].type];
                else { gl_error(GL_INVALID_OPERATION); return; }
                break;
            case 0x92fb: val = cnt ? cnt : 1; break;   // ARRAY_SIZE
            case 0x930e:   // LOCATION
                if (iface == RI_PROGRAM_INPUT) val = p->amap[p->si[0]->a[index].slot];
                else if (iface == RI_UNIFORM && index < (GLuint)p->nu) val = p->u[index].loc;
                else val = -1;
                break;
            case 0x930f: val = 0; break;   // LOCATION_INDEX
            case 0x92fc: case 0x92fd: case 0x92fe: case 0x92ff: case 0x9300: {   // OFFSET/BLOCK_INDEX/strides/ROW_MAJOR (uniform)
                const pbm_t *m = iface == RI_UNIFORM && index >= (GLuint)p->nu ? &p->bm[index - p->nu] : NULL;
                if (iface != RI_UNIFORM) { gl_error(GL_INVALID_OPERATION); return; }
                val = props[i] == 0x92fc ? (m ? (GLint)m->off : -1) : props[i] == 0x92fd ? (m ? m->blk : -1) :
                      props[i] == 0x92fe ? (m ? (cnt ? (GLint)m->stride : 0) : -1) : props[i] == 0x92ff ? (m ? (GLint)m->mstride : -1) : (m ? m->row_major : 0);
                break;
            }
            case 0x9302: if (iface != RI_UNIFORM_BLOCK) { gl_error(GL_INVALID_OPERATION); return; } val = (GLint)p->blk[index].binding; break;   // BUFFER_BINDING
            case 0x9303: if (iface != RI_UNIFORM_BLOCK) { gl_error(GL_INVALID_OPERATION); return; } val = (GLint)p->blk[index].size; break;   // BUFFER_DATA_SIZE
            case 0x9304: case 0x9305: {   // NUM_ACTIVE_VARIABLES / ACTIVE_VARIABLES
                if (iface != RI_UNIFORM_BLOCK) { gl_error(GL_INVALID_OPERATION); return; }
                int k = 0; for (int j = 0; j < p->nbm; j++) if (p->bm[j].blk == (int)index) { if (props[i] == 0x9305 && written + k < size) v[written + k] = p->nu + j; k++; }
                if (props[i] == 0x9304) val = k; else nvals = k;
                break;
            }
            case 0x9306: val = iface == RI_PROGRAM_INPUT || (iface == RI_UNIFORM_BLOCK && p->blk[index].slot[0] >= 0) ||
                               (iface == RI_UNIFORM && index < (GLuint)p->nu && (p->u[index].off[0] >= 0 || p->u[index].slot[0] >= 0)); break;
            case 0x930a: val = (iface == RI_UNIFORM_BLOCK && p->blk[index].slot[1] >= 0) ||
                               (iface == RI_UNIFORM && index < (GLuint)p->nu && (p->u[index].off[1] >= 0 || p->u[index].slot[1] >= 0)); break;
            case 0x9307: case 0x9308: case 0x9309: case 0x930b: val = 0; break;   // tess/geom/compute: no such stage here
            default: RED1("glGetProgramResourceiv property %#x not implemented", props[i]); val = 0; break;
        }
        if (nvals == 1) v[written++] = val; else written += nvals < size - written ? nvals : size - written;
    }
    if (len) *len = written;
}
// ARB assembly programs (GL_ARB_fragment_program, reported because DOOM 3 stops without it): DOOM 3 draws with GLSL and never calls these; a game that does is told in a red line,
// its programs get names but no code, and its draws go on with the current GLSL program
static float g_arb_par[2][2][64][4];static GLuint g_arb_next=1,g_arb_bound[2];static uint8_t*g_arb_live;static char*g_arb_str[2];static int g_arb_len[2];/*r69*/
static int arb_t(GLenum t){return t==0x8620?0:t==0x8804?1:-1;}
GL(glGenProgramsARB,void,GLsizei n,GLuint*out){ /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(r132_bytes(n,sizeof *out,1<<20)); if (r132_n0 < 0 || !r132_snap_outz(&r132_s0, out, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 out = (__typeof__(out))r132_s0.host;
if(!GEN_OK(n,out))return;uint8_t*nl=realloc(g_arb_live,g_arb_next+(size_t)n);if(n&&!nl){gl_error(GL_OUT_OF_MEMORY);return;}g_arb_live=nl;for(GLsizei i=0;i<n;i++){out[i]=g_arb_next;g_arb_live[g_arb_next++]=1;}}   /*r72: realloc sin comprobar*/
GL(glDeleteProgramsARB,void,GLsizei n,const GLuint*v){ /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(r132_bytes(n,sizeof *v,1<<20)); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, v, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 v = (__typeof__(v))r132_s0.host;
if(n<0||(n&&!v)){gl_error(GL_INVALID_VALUE);return;}   /*r71*/for(GLsizei i=0;i<n;i++){if(g_arb_live&&v[i]&&v[i]<g_arb_next)g_arb_live[v[i]]=0;   /*r72: Delete{0} antes de Gen escribia en NULL*/for(int t=0;t<2;t++)if(v&&g_arb_bound[t]==v[i])g_arb_bound[t]=0;}}
GL(glIsProgramARB,uint32_t,GLuint pr){return pr&&pr<g_arb_next&&g_arb_live&&g_arb_live[pr];}   /*r72*/
GL(glBindProgramARB,void,GLenum target,GLuint pr){int t=arb_t(target);if(t<0){gl_error(GL_INVALID_ENUM);return;}if(pr&&!h_glIsProgramARB(pr)){gl_error(GL_INVALID_OPERATION);return;}g_arb_bound[t]=pr;   /*r72: ligaba nombres inexistentes*/if(pr)RED1("glBindProgramARB(%#x,%u):ARB assembly programs are not implemented",target,pr);}
GL(glProgramStringARB,void,GLenum target,GLenum format,GLsizei len,const void*str){int t=arb_t(target);(void)format;if(t<0){gl_error(GL_INVALID_ENUM);return;}
if(format!=0x8875){gl_error(GL_INVALID_ENUM);return;}if(!g_arb_bound[t]){gl_error(GL_INVALID_OPERATION);return;}   /*r72: format/sin programa ignorados*/
r132_snap_t r132_s __attribute__((cleanup(r132_snap_done))) = {0};   /* r132 */
if(len<0){if(!str)len=0;else if(!r132_snap_str(&r132_s,str,(1<<20)+1)){gl_error(GL_INVALID_VALUE);return;}else len=(GLsizei)r132_s.n-1;}
if(len>1<<20)len=1<<20;
if(!r132_s.host&&str&&len>0&&!r132_snap_in(&r132_s,str,(size_t)len)){gl_error(GL_INVALID_VALUE);return;}
char*ns=malloc((size_t)len+1);if(!ns){gl_error(GL_OUT_OF_MEMORY);return;}free(g_arb_str[t]);g_arb_str[t]=ns;if(len>0)memcpy(g_arb_str[t],r132_s.host,(size_t)len);g_arb_str[t][len]=0;g_arb_len[t]=len;
RED1("glProgramStringARB(%#x,%d bytes):ARB assembly programs are not implemented",target,len);}
GL(glGetProgramStringARB,void,GLenum target,GLenum pname,void*str){int t=arb_t(target);if(t<0||pname!=0x8628){gl_error(GL_INVALID_ENUM);return;}if(str){char z=0;if(plat_mem_write((uint64_t)(uintptr_t)str,g_arb_str[t]?g_arb_str[t]:&z,g_arb_str[t]?(size_t)g_arb_len[t]+1:1))gl_error(GL_INVALID_VALUE);}}   /*r72+r132*/
#define ARBP(name,arr,T,...)GL(name,void,GLenum target,GLuint index,__VA_ARGS__){int t=arb_t(target);if(t<0){gl_error(GL_INVALID_ENUM);return;}if(index>=64){gl_error(GL_INVALID_VALUE);return;}for(int k=0;k<4;k++)g_arb_par[t][arr][index][k]=(float)(T);}   /*r72: fv/dv NULL abajo*/
ARBP(glProgramEnvParameter4fARB,0,(k==0?x:k==1?y:k==2?z:w),GLfloat x,GLfloat y,GLfloat z,GLfloat w)
ARBP(glProgramEnvParameter4dARB,0,(k==0?x:k==1?y:k==2?z:w),GLdouble x,GLdouble y,GLdouble z,GLdouble w)
ARBPV(glProgramEnvParameter4fvARB,0,GLfloat)ARBPV(glProgramEnvParameter4dvARB,0,GLdouble)
ARBP(glProgramLocalParameter4fARB,1,(k==0?x:k==1?y:k==2?z:w),GLfloat x,GLfloat y,GLfloat z,GLfloat w)
ARBP(glProgramLocalParameter4dARB,1,(k==0?x:k==1?y:k==2?z:w),GLdouble x,GLdouble y,GLdouble z,GLdouble w)
ARBPV(glProgramLocalParameter4fvARB,1,GLfloat)ARBPV(glProgramLocalParameter4dvARB,1,GLdouble)
#define ARBPV(name,arr,T)GL(name,void,GLenum target,GLuint index,const T*v){int t=arb_t(target);if(t<0){gl_error(GL_INVALID_ENUM);return;}if(index>=64){gl_error(GL_INVALID_VALUE);return;}r132_snap_t r132_s __attribute__((cleanup(r132_snap_done))) = {0}; if (!r132_snap_in(&r132_s, v, 4*sizeof *v)) { gl_error(GL_INVALID_VALUE); return; } v = (__typeof__(v))r132_s.host; for(int k=0;k<4;k++)g_arb_par[t][arr][index][k]=(float)(v?v[k]:0);}
#define ARBG(name,arr,T)GL(name,void,GLenum target,GLuint index,T*v){int t=arb_t(target);if(t<0){gl_error(GL_INVALID_ENUM);return;}if(index>=64){gl_error(GL_INVALID_VALUE);return;}if(v){T r132_o[4];for(int k=0;k<4;k++)r132_o[k]=(T)g_arb_par[t][arr][index][k];if(plat_mem_write((uint64_t)(uintptr_t)v,r132_o,sizeof r132_o))gl_error(GL_INVALID_VALUE);}}
ARBG(glGetProgramEnvParameterfvARB,0,GLfloat)ARBG(glGetProgramEnvParameterdvARB,0,GLdouble)
ARBG(glGetProgramLocalParameterfvARB,1,GLfloat)ARBG(glGetProgramLocalParameterdvARB,1,GLdouble)
GL(glGetProgramivARB,void,GLenum target,GLenum pname,GLint*v){ /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *v); if (r132_n0 < 0 || !r132_snap_outz(&r132_s0, v, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 v = (__typeof__(v))r132_s0.host;
int t=arb_t(target);if(t<0){gl_error(GL_INVALID_ENUM);return;}if(!v)return;
*v=pname==0x88b6?1:pname==0x8627?g_arb_len[t]:pname==0x8677?(GLint)g_arb_bound[t]:pname==0x864b?-1:pname==0x88b4||pname==0x88b5?64:0;}
// Write count elements from location loc of the given program: comps values each (a matrix: cols columns of comps / cols), into every stage that has the uniform.
// The default block is laid out as std140: a matrix column takes 16 bytes
static void uni_write(prog_t *p, GLint loc, GLsizei count, const void *v, int comps, int is_int, int transpose, int cols) {
    int el, i = uni_of(p, loc, &el);
    if (loc == -1) return;
    if (!p || (p->linked && i < 0)) { gl_error(GL_INVALID_OPERATION); return; }   /*r71: sin programa/loc invalida en silencio; !linked= hueco host, sin error*/
    if (i < 0) return;
    if (count < 0 || (count && !v)) { gl_error(GL_INVALID_VALUE); return; }   /*r71*/
    if (!count) return;
    puni_t *u = &p->u[i];
    int n = u->count ? u->count : 1, rows = cols ? comps / cols : comps, size = cols ? cols * 16 : 16;
    if (el >= n) return;
    if (count > n - el) count = n - el;
    if (is_samp(u->type)) {
        if (is_int && comps == 1) {
            for (GLsizei k = 0; k < count; k++) if (((const GLint *)v)[k] < 0 || ((const GLint *)v)[k] >= NUNITS) { gl_error(GL_INVALID_VALUE); return; }   /*r71: unidad sampler fuera de rango se guardaba*/
            GLint *units = u->count ? u->array_units : &u->unit;
            memcpy(units + el, v, count * sizeof *units);
        }
        return;
    }
    for (int st = 0; st < 2; st++) {
        if (u->off[st] < 0) continue;
        int stride = u->stride[st] ? u->stride[st] : size;
        for (GLsizei k = 0; k < count; k++) {
            uint8_t *d = p->ub[st] + u->off[st] + (size_t)(el + k) * stride;
            if (d + size > p->ub[st] + p->si[st]->ub_size + 16) break;
            const float *s = (const float *)v + (size_t)k * comps;
            if (cols) { for (int c = 0; c < cols; c++) for (int r = 0; r < rows; r++) ((float *)(d + c * 16))[r] = transpose ? s[r * cols + c] : s[c * rows + r]; }
            // Conversion callers initialize the number of elements passed in count. The uniform's array bound can only reduce it.
            else memcpy(d, s, (size_t)umin(comps, tcomps(u->type)) * 4);   // NOLINT(clang-analyzer-unix.cstring.UninitializedRead)
        }
        p->ub_gen[st]++;
    }
}
// Integer values for a float uniform are converted (GL would reject them; NVIDIA's driver converts), as are float values for an integer one
static void uni_ints(prog_t *p, GLint loc, GLsizei n, const GLint *v, int comps) {
    if (n < 0 || (n && !v)) { if (loc != -1) gl_error(GL_INVALID_VALUE); return; }   /*r71*/
    int i = uni_of(p, loc, NULL);
    if (i >= 0 && !is_samp(p->u[i].type) && !is_intt(p->u[i].type)) {
        for (GLsizei done = 0; done < n;) { GLsizei len = n - done > 64 / comps ? 64 / comps : n - done;   // r103: arrays >64 a medias
            float f[64]; for (GLsizei k = 0; k < len; k++) for (int c = 0; c < comps; c++) f[k * comps + c] = (float)v[(done + k) * comps + c];
            uni_write(p, loc + done, len, f, comps, 0, 0, 0); done += len; } return;
    }
    uni_write(p, loc, n, v, comps, 1, 0, 0);
}
static void uni_floats(prog_t *p, GLint loc, GLsizei n, const GLfloat *v, int comps) {
    if (n < 0 || (n && !v)) { if (loc != -1) gl_error(GL_INVALID_VALUE); return; }   /*r71*/
    int i = uni_of(p, loc, NULL);
    if (i >= 0 && is_intt(p->u[i].type)) {
        for (GLsizei done = 0; done < n;) { GLsizei len = n - done > 64 / comps ? 64 / comps : n - done;
            GLint iv[64]; for (GLsizei k = 0; k < len; k++) for (int c = 0; c < comps; c++) iv[k * comps + c] = glint_f(v[(done + k) * comps + c]);   /* r189 (02-5) */
            uni_write(p, loc + done, len, iv, comps, 1, 0, 0); done += len; } return;
    }
    uni_write(p, loc, n, v, comps, 0, 0, 0);
}
GL(glUniform1fv, void, GLint loc, GLsizei n, const GLfloat *v) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(r132_bytes((int64_t)n*1,sizeof *v,1<<22)); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, v, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 v = (__typeof__(v))r132_s0.host;
 uni_floats(prog_of(S.prog), loc, n, v, 1); }
GL(glUniform2fv, void, GLint loc, GLsizei n, const GLfloat *v) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(r132_bytes((int64_t)n*2,sizeof *v,1<<22)); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, v, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 v = (__typeof__(v))r132_s0.host;
 uni_floats(prog_of(S.prog), loc, n, v, 2); }
GL(glUniform3fv, void, GLint loc, GLsizei n, const GLfloat *v) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(r132_bytes((int64_t)n*3,sizeof *v,1<<22)); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, v, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 v = (__typeof__(v))r132_s0.host;
 uni_floats(prog_of(S.prog), loc, n, v, 3); }
GL(glUniform4fv, void, GLint loc, GLsizei n, const GLfloat *v) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(r132_bytes((int64_t)n*4,sizeof *v,1<<22)); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, v, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 v = (__typeof__(v))r132_s0.host;
 uni_floats(prog_of(S.prog), loc, n, v, 4); }
GL(glUniform1f, void, GLint loc, GLfloat x) { uni_floats(prog_of(S.prog), loc, 1, &x, 1); }
GL(glUniform2f, void, GLint loc, GLfloat x, GLfloat y) { const GLfloat v[] = {x, y}; uni_floats(prog_of(S.prog), loc, 1, v, 2); }
GL(glUniform3f, void, GLint loc, GLfloat x, GLfloat y, GLfloat z) { const GLfloat v[] = {x, y, z}; uni_floats(prog_of(S.prog), loc, 1, v, 3); }
GL(glUniform4f, void, GLint loc, GLfloat x, GLfloat y, GLfloat z, GLfloat w) { const GLfloat v[] = {x, y, z, w}; uni_floats(prog_of(S.prog), loc, 1, v, 4); }
GL(glUniform1i, void, GLint loc, GLint v) { uni_ints(prog_of(S.prog), loc, 1, &v, 1); }
GL(glUniform1iv, void, GLint loc, GLsizei n, const GLint *v) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(r132_bytes((int64_t)n*1,sizeof *v,1<<22)); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, v, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 v = (__typeof__(v))r132_s0.host;
 uni_ints(prog_of(S.prog), loc, n, v, 1); }
GL(glUniform2iv, void, GLint loc, GLsizei n, const GLint *v) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(r132_bytes((int64_t)n*2,sizeof *v,1<<22)); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, v, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 v = (__typeof__(v))r132_s0.host;
 uni_ints(prog_of(S.prog), loc, n, v, 2); }
GL(glUniform3iv, void, GLint loc, GLsizei n, const GLint *v) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(r132_bytes((int64_t)n*3,sizeof *v,1<<22)); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, v, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 v = (__typeof__(v))r132_s0.host;
 uni_ints(prog_of(S.prog), loc, n, v, 3); }
GL(glUniform4iv, void, GLint loc, GLsizei n, const GLint *v) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(r132_bytes((int64_t)n*4,sizeof *v,1<<22)); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, v, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 v = (__typeof__(v))r132_s0.host;
 uni_ints(prog_of(S.prog), loc, n, v, 4); }
GL(glUniform1uiv, void, GLint loc, GLsizei n, const GLuint *v) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(r132_bytes((int64_t)n*1,sizeof *v,1<<22)); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, v, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 v = (__typeof__(v))r132_s0.host;
 uni_write(prog_of(S.prog), loc, n, v, 1, 1, 0, 0); }
GL(glUniform2uiv, void, GLint loc, GLsizei n, const GLuint *v) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(r132_bytes((int64_t)n*2,sizeof *v,1<<22)); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, v, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 v = (__typeof__(v))r132_s0.host;
 uni_write(prog_of(S.prog), loc, n, v, 2, 1, 0, 0); }
GL(glUniform3uiv, void, GLint loc, GLsizei n, const GLuint *v) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(r132_bytes((int64_t)n*3,sizeof *v,1<<22)); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, v, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 v = (__typeof__(v))r132_s0.host;
 uni_write(prog_of(S.prog), loc, n, v, 3, 1, 0, 0); }
GL(glUniform4uiv, void, GLint loc, GLsizei n, const GLuint *v) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(r132_bytes((int64_t)n*4,sizeof *v,1<<22)); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, v, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 v = (__typeof__(v))r132_s0.host;
 uni_write(prog_of(S.prog), loc, n, v, 4, 1, 0, 0); }
#define UMAT(name, c, r) GL(name, void, GLint loc, GLsizei n, uint32_t transpose, const GLfloat *v) { r132_snap_t r132_s __attribute__((cleanup(r132_snap_done))) = {0}; int64_t r132_n = r132_bytes((int64_t)n * (c) * (r), sizeof *v, 1 << 22); if (r132_n < 0 || !r132_snap_in(&r132_s, v, (size_t)r132_n)) { gl_error(GL_INVALID_VALUE); return; } v = (__typeof__(v))r132_s.host; uni_write(prog_of(S.prog), loc, n, v, (c) * (r), 0, (transpose & 0xff) != 0, c); }
UMAT(glUniformMatrix2fv, 2, 2) UMAT(glUniformMatrix3fv, 3, 3) UMAT(glUniformMatrix4fv, 4, 4) UMAT(glUniformMatrix2x3fv, 2, 3) UMAT(glUniformMatrix2x4fv, 2, 4)
UMAT(glUniformMatrix3x2fv, 3, 2) UMAT(glUniformMatrix3x4fv, 3, 4) UMAT(glUniformMatrix4x2fv, 4, 2) UMAT(glUniformMatrix4x3fv, 4, 3)
static prog_t *program_uniform_target(GLuint name, GLint loc, GLsizei count) {
    if (!SP_CHECK(name, 1)) return NULL;
    prog_t *p = prog_of(name);
    if (!p->linked) { gl_error(GL_INVALID_OPERATION); return NULL; }
    if (count < 0) { gl_error(GL_INVALID_VALUE); return NULL; }
    if (loc == -1) return NULL;
    int el, i = uni_of(p, loc, &el);
    if (i < 0 || el >= (p->u[i].count ? p->u[i].count : 1)) { gl_error(GL_INVALID_OPERATION); return NULL; }
    return p;
}
/* r65: escalares glUniform2i/3i/4i y 1-4ui ausentes con los *iv/*uiv
 * servidos, y glProgramUniform solo tenía 1i/4f/4fv de la familia
 * core 4.1/DSA: el resto saltaba a nulo. */
GL(glUniform2i, void, GLint loc, GLint x, GLint y) { const GLint v[] = {x, y}; uni_ints(prog_of(S.prog), loc, 1, v, 2); }
GL(glUniform3i, void, GLint loc, GLint x, GLint y, GLint z) { const GLint v[] = {x, y, z}; uni_ints(prog_of(S.prog), loc, 1, v, 3); }
GL(glUniform4i, void, GLint loc, GLint x, GLint y, GLint z, GLint w) { const GLint v[] = {x, y, z, w}; uni_ints(prog_of(S.prog), loc, 1, v, 4); }
GL(glUniform1ui, void, GLint loc, GLuint x) { uni_write(prog_of(S.prog), loc, 1, &x, 1, 1, 0, 0); }
GL(glUniform2ui, void, GLint loc, GLuint x, GLuint y) { const GLuint v[] = {x, y}; uni_write(prog_of(S.prog), loc, 1, v, 2, 1, 0, 0); }
GL(glUniform3ui, void, GLint loc, GLuint x, GLuint y, GLuint z) { const GLuint v[] = {x, y, z}; uni_write(prog_of(S.prog), loc, 1, v, 3, 1, 0, 0); }
GL(glUniform4ui, void, GLint loc, GLuint x, GLuint y, GLuint z, GLuint w) { const GLuint v[] = {x, y, z, w}; uni_write(prog_of(S.prog), loc, 1, v, 4, 1, 0, 0); }
#define PUNI_V(name, type, fn, comps) GL(name, void, GLuint pr, GLint loc, GLsizei n, const type *v) { \
    r132_snap_t r132_s __attribute__((cleanup(r132_snap_done))) = {0}; int64_t r132_n = r132_bytes((int64_t)n * (comps), sizeof *v, 1 << 22); \
    if (r132_n < 0 || !r132_snap_in(&r132_s, v, (size_t)r132_n)) { gl_error(GL_INVALID_VALUE); return; } v = (__typeof__(v))r132_s.host; \
    prog_t *p = program_uniform_target(pr, loc, n); if (p) fn(p, loc, n, v, comps); }
#define PUNI_U(name, comps) GL(name, void, GLuint pr, GLint loc, GLsizei n, const GLuint *v) { \
    r132_snap_t r132_s __attribute__((cleanup(r132_snap_done))) = {0}; int64_t r132_n = r132_bytes((int64_t)n * (comps), sizeof *v, 1 << 22); \
    if (r132_n < 0 || !r132_snap_in(&r132_s, v, (size_t)r132_n)) { gl_error(GL_INVALID_VALUE); return; } v = (__typeof__(v))r132_s.host; \
    prog_t *p = program_uniform_target(pr, loc, n); if (p) uni_write(p, loc, n, v, comps, 1, 0, 0); }
PUNI_V(glProgramUniform1fv, GLfloat, uni_floats, 1) PUNI_V(glProgramUniform2fv, GLfloat, uni_floats, 2)
PUNI_V(glProgramUniform3fv, GLfloat, uni_floats, 3)
PUNI_V(glProgramUniform1iv, GLint, uni_ints, 1) PUNI_V(glProgramUniform2iv, GLint, uni_ints, 2)
PUNI_V(glProgramUniform3iv, GLint, uni_ints, 3) PUNI_V(glProgramUniform4iv, GLint, uni_ints, 4)
PUNI_U(glProgramUniform1uiv, 1) PUNI_U(glProgramUniform2uiv, 2) PUNI_U(glProgramUniform3uiv, 3) PUNI_U(glProgramUniform4uiv, 4)
GL(glProgramUniform1f, void, GLuint pr, GLint loc, GLfloat x) { h_glProgramUniform1fv(pr, loc, 1, &x); }
GL(glProgramUniform2f, void, GLuint pr, GLint loc, GLfloat x, GLfloat y) { const GLfloat v[] = {x, y}; h_glProgramUniform2fv(pr, loc, 1, v); }
GL(glProgramUniform3f, void, GLuint pr, GLint loc, GLfloat x, GLfloat y, GLfloat z) { const GLfloat v[] = {x, y, z}; h_glProgramUniform3fv(pr, loc, 1, v); }
GL(glProgramUniform2i, void, GLuint pr, GLint loc, GLint x, GLint y) { const GLint v[] = {x, y}; h_glProgramUniform2iv(pr, loc, 1, v); }
GL(glProgramUniform3i, void, GLuint pr, GLint loc, GLint x, GLint y, GLint z) { const GLint v[] = {x, y, z}; h_glProgramUniform3iv(pr, loc, 1, v); }
GL(glProgramUniform4i, void, GLuint pr, GLint loc, GLint x, GLint y, GLint z, GLint w) { const GLint v[] = {x, y, z, w}; h_glProgramUniform4iv(pr, loc, 1, v); }
GL(glProgramUniform1ui, void, GLuint pr, GLint loc, GLuint x) { h_glProgramUniform1uiv(pr, loc, 1, &x); }
GL(glProgramUniform2ui, void, GLuint pr, GLint loc, GLuint x, GLuint y) { const GLuint v[] = {x, y}; h_glProgramUniform2uiv(pr, loc, 1, v); }
GL(glProgramUniform3ui, void, GLuint pr, GLint loc, GLuint x, GLuint y, GLuint z) { const GLuint v[] = {x, y, z}; h_glProgramUniform3uiv(pr, loc, 1, v); }
GL(glProgramUniform4ui, void, GLuint pr, GLint loc, GLuint x, GLuint y, GLuint z, GLuint w) { const GLuint v[] = {x, y, z, w}; h_glProgramUniform4uiv(pr, loc, 1, v); }
#define PMAT(name, c, r) GL(name, void, GLuint pr, GLint loc, GLsizei n, uint32_t tr, const GLfloat *v) { \
    r132_snap_t r132_s __attribute__((cleanup(r132_snap_done))) = {0}; int64_t r132_n = r132_bytes((int64_t)n * (c) * (r), sizeof *v, 1 << 22); \
    if (r132_n < 0 || !r132_snap_in(&r132_s, v, (size_t)r132_n)) { gl_error(GL_INVALID_VALUE); return; } v = (__typeof__(v))r132_s.host; \
    prog_t *p = program_uniform_target(pr, loc, n); if (p) uni_write(p, loc, n, v, (c) * (r), 0, (tr & 0xff) != 0, c); }
PMAT(glProgramUniformMatrix2fv, 2, 2) PMAT(glProgramUniformMatrix3fv, 3, 3) PMAT(glProgramUniformMatrix4fv, 4, 4)
PMAT(glProgramUniformMatrix2x3fv, 2, 3) PMAT(glProgramUniformMatrix2x4fv, 2, 4) PMAT(glProgramUniformMatrix3x2fv, 3, 2)
PMAT(glProgramUniformMatrix3x4fv, 3, 4) PMAT(glProgramUniformMatrix4x2fv, 4, 2) PMAT(glProgramUniformMatrix4x3fv, 4, 3)
GL(glProgramUniform1i, void, GLuint name, GLint loc, GLint v) {
    prog_t *p = program_uniform_target(name, loc, 1);
    if (p) uni_ints(p, loc, 1, &v, 1);
}
GL(glProgramUniform4fv, void, GLuint name, GLint loc, GLsizei n, const GLfloat *v) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(r132_bytes((int64_t)n*4,sizeof *v,1<<22)); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, v, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 v = (__typeof__(v))r132_s0.host;

    prog_t *p = program_uniform_target(name, loc, n);
    if (p) uni_floats(p, loc, n, v, 4);
}
GL(glProgramUniform4f, void, GLuint name, GLint loc, GLfloat x, GLfloat y, GLfloat z, GLfloat w) {
    const GLfloat v[] = {x, y, z, w};
    h_glProgramUniform4fv(name, loc, 1, v);
}
// Values read back from the program's own copy (LÖVE keeps the values a shader initialises its uniforms with): the first stage that has the uniform
static void uni_read(GLuint pr, GLint loc, void *out, int as_int) {
    prog_t *p = prog_of(pr);
    int el, i = uni_of(p, loc, &el);
    if (!p || (p->linked && i < 0) || !out) { gl_error(GL_INVALID_OPERATION); return; }   /*r71*/
    if (i < 0) return;
    const puni_t *u = &p->u[i];
    if (el >= (u->count ? u->count : 1)) return;
    int utype = u->type;   /* r179 (02-3): u->type y tcomps/is_intt se rehacian por rama y por componente al leer el uniform */
    if (is_samp(utype)) {
        GLint unit = u->count ? u->array_units[el] : u->unit;
        uint32_t one; if (as_int) one = (uint32_t)unit; else { GLfloat fv = (GLfloat)unit; memcpy(&one, &fv, 4); }
        if (plat_mem_write((uint64_t)(uintptr_t)out, &one, 4)) gl_error(GL_INVALID_VALUE);   /* r132 */
        return;
    }
    int st = u->off[0] >= 0 ? 0 : 1; if (u->off[st] < 0) return;
    int cols = tcols(utype), comps = tcomps(utype), rows = cols ? comps / cols : comps;   /* r179 (02-3) */
    /* r105: uni_write acotaba contra ub_size+16 y uni_read no: una tabla
     * con off/count/stride que no caben en el bloque (el parser los admite
     * hasta 65535 sin cruzarlos con ub_size) leia fuera del buffer en
     * glGetUniform*. Fuera de rango se devuelve cero, como un uniform sin
     * escribir. */
    uint32_t tmp[16] = {0};   /* r132: staging host, entrega exacta al guest */
    if (!p->ub[st] || !p->si[st]) { if (plat_mem_write((uint64_t)(uintptr_t)out, tmp, (size_t)comps * 4)) gl_error(GL_INVALID_VALUE); return; }
    const uint8_t *d = p->ub[st] + u->off[st] + (size_t)el * (u->stride[st] ? u->stride[st] : cols ? cols * 16 : 16);
    if (d + (cols ? cols * 16 : 16) > p->ub[st] + p->si[st]->ub_size + 16) {
        if (plat_mem_write((uint64_t)(uintptr_t)out, tmp, (size_t)comps * 4)) gl_error(GL_INVALID_VALUE); return;
    }
    int intt = is_intt(utype);   /* r179 (02-3): is_intt por componente del bucle */
    for (int c = 0; c < (cols ? cols : 1); c++) for (int r = 0; r < rows; r++) {
        const uint8_t *s = d + c * 16 + r * 4; int k = c * rows + r;
        if (as_int == intt) memcpy(tmp + k, s, 4);
        else if (as_int) { float f; memcpy(&f, s, 4); tmp[k] = (uint32_t)glint_f(f); }   /* r189 (02-5) */
        else { GLint i; memcpy(&i, s, 4); GLfloat fv = (GLfloat)i; memcpy(tmp + k, &fv, 4); }
    }
    if (plat_mem_write((uint64_t)(uintptr_t)out, tmp, (size_t)comps * 4)) gl_error(GL_INVALID_VALUE);
}
GL(glGetUniformfv, void, GLuint pr, GLint loc, GLfloat *v) { uni_read(pr, loc, v, 0); }
GL(glGetUniformiv, void, GLuint pr, GLint loc, GLint *v) { uni_read(pr, loc, v, 1); }
GL(glGetUniformuiv, void, GLuint pr, GLint loc, GLuint *v) { uni_read(pr, loc, v, 1); }
/* r65: glGetnUniform* (core 4.5): no escribir más allá de bufSize. */
static int uni_comps(GLuint pr, GLint loc) {
    prog_t *p = prog_of(pr); int el, i = uni_of(p, loc, &el);
    return i < 0 ? 0 : tcomps(p->u[i].type);
}
GL(glGetnUniformfv, void, GLuint pr, GLint loc, GLsizei buf, GLfloat *v) {
    if (buf < 0) { gl_error(GL_INVALID_VALUE); return; }
    if ((size_t)uni_comps(pr, loc) * 4 > (size_t)buf) { gl_error(GL_INVALID_OPERATION); return; }
    uni_read(pr, loc, v, 0);
}
GL(glGetnUniformiv, void, GLuint pr, GLint loc, GLsizei buf, GLint *v) {
    if (buf < 0) { gl_error(GL_INVALID_VALUE); return; }
    if ((size_t)uni_comps(pr, loc) * 4 > (size_t)buf) { gl_error(GL_INVALID_OPERATION); return; }
    uni_read(pr, loc, v, 1);
}
GL(glGetnUniformuiv, void, GLuint pr, GLint loc, GLsizei buf, GLuint *v) {
    if (buf < 0) { gl_error(GL_INVALID_VALUE); return; }
    if ((size_t)uni_comps(pr, loc) * 4 > (size_t)buf) { gl_error(GL_INVALID_OPERATION); return; }
    uni_read(pr, loc, v, 1);
}
GL(glGetnUniformdv, void, GLuint pr, GLint loc, GLsizei buf, GLdouble *v) {
    if (buf < 0 || !OUT_OK(v)) { if (buf < 0) gl_error(GL_INVALID_VALUE); return; }   /* r133: v nulo escribia en sitio */
    int n = uni_comps(pr, loc);
    if ((size_t)n * 8 > (size_t)buf) { gl_error(GL_INVALID_OPERATION); return; }
    GLfloat f[16] = {0}; uni_read(pr, loc, f, 0);
    /* r133: escribia v[i] guest en sitio; staging + entrega exacta. */
    GLdouble d[16] = {0};
    for (int i = 0; i < n && i < 16; i++) d[i] = f[i];
    if (n > 0 && v && plat_mem_write((uint64_t)(uintptr_t)v, d, (size_t)(n < 16 ? n : 16) * sizeof *v)) gl_error(GL_INVALID_VALUE);
}

/* r66: core 4.5/DSA a nulo pese a anunciarse; delega al singular servido. */
static void va_set(GLuint i, int n, const double *v, int kind) {
if (i >= 16) { gl_error(GL_INVALID_VALUE); return; }
double d[4] = {0, 0, 0, 1};
for (int k = 0; k < n; k++) d[k] = v[k];
for (int k = 0; k < 4; k++) {
    S.va[i][k] = (float)d[k];
    S.va_i[i][k] = kind == 2 ? (int32_t)(uint32_t)(d[k] <= 0 ? 0 : d[k] >= 4294967295.0 ? 4294967295u : (uint32_t)d[k])
                              : d[k] <= -2147483648.0 ? INT32_MIN : d[k] >= 2147483647.0 ? INT32_MAX : (int32_t)d[k];
}
S.va_kind[i] = (uint8_t)kind;
}
#define VA_S(name, T, n, k, c) GL(name, void, GLuint i, T x) { double v[1] = {c}; va_set(i, n, v, k); }
#define VA_2(name, T, k, c) GL(name, void, GLuint i, T x, T y) { double v[2] = {c(x), c(y)}; va_set(i, 2, v, k); }
#define VA_3(name, T, k, c) GL(name, void, GLuint i, T x, T y, T z) { double v[3] = {c(x), c(y), c(z)}; va_set(i, 3, v, k); }
#define VA_4(name, T, k, c) GL(name, void, GLuint i, T x, T y, T z, T w) { double v[4] = {c(x), c(y), c(z), c(w)}; va_set(i, 4, v, k); }
#define VA_V(name, T, n, k, c) GL(name, void, GLuint i, const T *v) { if (!v) { gl_error(GL_INVALID_VALUE); return; } r132_snap_t r132_s __attribute__((cleanup(r132_snap_done))) = {0}; if (!r132_snap_in(&r132_s, v, (size_t)n*sizeof *v)) { gl_error(GL_INVALID_VALUE); return; } v = (__typeof__(v))r132_s.host;  double d[4]; for (int j = 0; j < n; j++) d[j] = c(v[j]); va_set(i, n, d, k); }
#define VA_ID(x) (double)(x)
#define VA_NB(x) fmax(-1, (x) / 127.0)
#define VA_NUB(x) ((x) / 255.0)
#define VA_NS(x) fmax(-1, (x) / 32767.0)
#define VA_NUS(x) ((x) / 65535.0)
#define VA_NI(x) fmax(-1, (x) / 2147483647.0)
#define VA_NUI(x) ((x) / 4294967295.0)
VA_S(glVertexAttrib1f, GLfloat, 1, 0, x) VA_2(glVertexAttrib2f, GLfloat, 0, VA_ID) VA_3(glVertexAttrib3f, GLfloat, 0, VA_ID)
VA_V(glVertexAttrib1fv, GLfloat, 1, 0, VA_ID) VA_V(glVertexAttrib2fv, GLfloat, 2, 0, VA_ID) VA_V(glVertexAttrib3fv, GLfloat, 3, 0, VA_ID)
VA_S(glVertexAttrib1s, int16_t, 1, 0, x) VA_2(glVertexAttrib2s, int16_t, 0, VA_ID) VA_3(glVertexAttrib3s, int16_t, 0, VA_ID) VA_4(glVertexAttrib4s, int16_t, 0, VA_ID)
VA_V(glVertexAttrib1sv, int16_t, 1, 0, VA_ID) VA_V(glVertexAttrib2sv, int16_t, 2, 0, VA_ID) VA_V(glVertexAttrib3sv, int16_t, 3, 0, VA_ID) VA_V(glVertexAttrib4sv, int16_t, 4, 0, VA_ID)
VA_S(glVertexAttrib1d, GLdouble, 1, 0, x) VA_2(glVertexAttrib2d, GLdouble, 0, VA_ID) VA_3(glVertexAttrib3d, GLdouble, 0, VA_ID) VA_4(glVertexAttrib4d, GLdouble, 0, VA_ID)
VA_V(glVertexAttrib1dv, GLdouble, 1, 0, VA_ID) VA_V(glVertexAttrib2dv, GLdouble, 2, 0, VA_ID) VA_V(glVertexAttrib3dv, GLdouble, 3, 0, VA_ID) VA_V(glVertexAttrib4dv, GLdouble, 4, 0, VA_ID)
VA_V(glVertexAttrib4bv, int8_t, 4, 0, VA_ID) VA_V(glVertexAttrib4iv, GLint, 4, 0, VA_ID)
VA_V(glVertexAttrib4ubv, uint8_t, 4, 0, VA_ID) VA_V(glVertexAttrib4usv, uint16_t, 4, 0, VA_ID) VA_V(glVertexAttrib4uiv, GLuint, 4, 0, VA_ID)
VA_V(glVertexAttrib4Nbv, int8_t, 4, 0, VA_NB) VA_V(glVertexAttrib4Nsv, int16_t, 4, 0, VA_NS) VA_V(glVertexAttrib4Niv, GLint, 4, 0, VA_NI)
GL(glVertexAttrib4Nub, void, GLuint i, uint8_t x, uint8_t y, uint8_t z, uint8_t w) { double v[4] = {x/255.0, y/255.0, z/255.0, w/255.0}; va_set(i, 4, v, 0); }
VA_V(glVertexAttrib4Nubv, uint8_t, 4, 0, VA_NUB)
VA_V(glVertexAttrib4Nusv, uint16_t, 4, 0, VA_NUS) VA_V(glVertexAttrib4Nuiv, GLuint, 4, 0, VA_NUI)
VA_S(glVertexAttribI1i, GLint, 1, 1, x) VA_2(glVertexAttribI2i, GLint, 1, VA_ID) VA_3(glVertexAttribI3i, GLint, 1, VA_ID) VA_4(glVertexAttribI4i, GLint, 1, VA_ID)
VA_V(glVertexAttribI1iv, GLint, 1, 1, VA_ID) VA_V(glVertexAttribI2iv, GLint, 2, 1, VA_ID) VA_V(glVertexAttribI3iv, GLint, 3, 1, VA_ID) VA_V(glVertexAttribI4iv, GLint, 4, 1, VA_ID)
VA_S(glVertexAttribI1ui, GLuint, 1, 2, x) VA_2(glVertexAttribI2ui, GLuint, 2, VA_ID) VA_3(glVertexAttribI3ui, GLuint, 2, VA_ID) VA_4(glVertexAttribI4ui, GLuint, 2, VA_ID)
VA_V(glVertexAttribI1uiv, GLuint, 1, 2, VA_ID) VA_V(glVertexAttribI2uiv, GLuint, 2, 2, VA_ID) VA_V(glVertexAttribI3uiv, GLuint, 3, 2, VA_ID) VA_V(glVertexAttribI4uiv, GLuint, 4, 2, VA_ID)
VA_V(glVertexAttribI4bv, int8_t, 4, 1, VA_ID) VA_V(glVertexAttribI4ubv, uint8_t, 4, 2, VA_ID)
VA_V(glVertexAttribI4sv, int16_t, 4, 1, VA_ID) VA_V(glVertexAttribI4usv, uint16_t, 4, 2, VA_ID)
VA_S(glVertexAttribL1d, GLdouble, 1, 0, x) VA_2(glVertexAttribL2d, GLdouble, 0, VA_ID) VA_3(glVertexAttribL3d, GLdouble, 0, VA_ID) VA_4(glVertexAttribL4d, GLdouble, 0, VA_ID)
VA_V(glVertexAttribL1dv, GLdouble, 1, 0, VA_ID) VA_V(glVertexAttribL2dv, GLdouble, 2, 0, VA_ID) VA_V(glVertexAttribL3dv, GLdouble, 3, 0, VA_ID) VA_V(glVertexAttribL4dv, GLdouble, 4, 0, VA_ID)
static void va_packed(GLuint i, GLenum type, uint32_t norm, uint32_t v, int n) {   
if (type != 0x8d9f && type != 0x8368) { RED1("glVertexAttribP type %#x not implemented", type); gl_error(GL_INVALID_ENUM); return; }
int sgn = type == 0x8d9f; double d[4] = {0, 0, 0, 1};
for (int k = 0; k < n && k < 3; k++) { uint32_t x = v >> (10 * k) & 1023; d[k] = !norm ? (sgn ? ((int)x >= 512 ? (int)x - 1024 : (int)x) : (double)x) : sgn ? fmax(-1, ((int)x >= 512 ? (int)x - 1024 : (int)x) / 511.0) : x / 1023.0; }
if (n == 4) { uint32_t x = v >> 30 & 3; d[3] = !norm ? (sgn ? ((int)x >= 2 ? (int)x - 4 : (int)x) : (double)x) : sgn ? fmax(-1, (double)((int)x >= 2 ? (int)x - 4 : (int)x)) : x / 3.0; }
va_set(i, n, d, 0);
}
GL(glVertexAttribP1ui, void, GLuint i, GLenum t, uint32_t norm, GLuint v) { va_packed(i, t, norm, v, 1); }
GL(glVertexAttribP2ui, void, GLuint i, GLenum t, uint32_t norm, GLuint v) { va_packed(i, t, norm, v, 2); }
GL(glVertexAttribP3ui, void, GLuint i, GLenum t, uint32_t norm, GLuint v) { va_packed(i, t, norm, v, 3); }
GL(glVertexAttribP4ui, void, GLuint i, GLenum t, uint32_t norm, GLuint v) { va_packed(i, t, norm, v, 4); }
GL(glVertexAttribP1uiv, void, GLuint i, GLenum t, uint32_t norm, const GLuint *v) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(1*sizeof *v); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, v, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 v = (__typeof__(v))r132_s0.host;
 if (OUT_OK(v)) va_packed(i, t, norm, v[0], 1); }   /*r73*/
GL(glVertexAttribP2uiv, void, GLuint i, GLenum t, uint32_t norm, const GLuint *v) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(2*sizeof *v); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, v, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 v = (__typeof__(v))r132_s0.host;
 if (OUT_OK(v)) va_packed(i, t, norm, v[0], 2); }   /*r73*/
GL(glVertexAttribP3uiv, void, GLuint i, GLenum t, uint32_t norm, const GLuint *v) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(3*sizeof *v); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, v, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 v = (__typeof__(v))r132_s0.host;
 if (OUT_OK(v)) va_packed(i, t, norm, v[0], 3); }   /*r73*/
GL(glVertexAttribP4uiv, void, GLuint i, GLenum t, uint32_t norm, const GLuint *v) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(4*sizeof *v); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, v, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 v = (__typeof__(v))r132_s0.host;
 if (OUT_OK(v)) va_packed(i, t, norm, v[0], 4); }   /*r73*/
static int va_get(GLuint i, GLenum p, GLint *v) {
if (!v) { gl_error(GL_INVALID_VALUE); return 1; }   /*r72*/
if (i >= 16) { gl_error(GL_INVALID_VALUE); return 1; }
vao_t *o = cur_vao(); vattr_t *a = &o->a[i]; vbind_t *b = vb_of(o, (int)i);
switch (p) {
    case 0x8622: *v = a->on; return 1; case 0x8623: *v = a->size; return 1;
    case 0x8624: *v = b->stride; return 1; case 0x8625: *v = (GLint)(a->type ? a->type : GL_FLOAT); return 1;
    case 0x886a: *v = a->norm; return 1; case 0x88fd: *v = a->integer; return 1; case 0x874e: *v = 0; return 1;
    case 0x88fe: *v = b->div; return 1; case 0x82d4: *v = a->bind ? a->bind - 1 : (GLint)i; return 1;
    case 0x82d5: *v = (GLint)a->rel; return 1;
    /* r200 (02-10): VERTEX_ATTRIB_ARRAY_BUFFER_BINDING
     * caia a INVALID_ENUM con el resto de la tabla servido;
     * el buffer del binding ya vive en vbind_t.buf. */
    case 0x889f: *v = (GLint)b->buf.name; return 1;
}
return 0;
}
GL(glGetVertexAttribfv, void, GLuint i, GLenum p, GLfloat *v) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)((p==0x8626?4:1)*sizeof *v); if (r132_n0 < 0 || !r132_snap_outz(&r132_s0, v, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 v = (__typeof__(v))r132_s0.host;

if (!OUT_OK(v)) return;   /*r73*/
if (p == 0x8626) { if (!OUT_OK(v)) return; if (i < 16) memcpy(v, S.va[i], sizeof S.va[i]); else gl_error(GL_INVALID_VALUE); return; }   /*r72*/
GLint iv; if (va_get(i, p, &iv)) *v = (GLfloat)iv; else gl_error(GL_INVALID_ENUM);
}
GL(glGetVertexAttribiv, void, GLuint i, GLenum p, GLint *v) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)((p==0x8626?4:1)*sizeof *v); if (r132_n0 < 0 || !r132_snap_outz(&r132_s0, v, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 v = (__typeof__(v))r132_s0.host;

if (p == 0x8626) { if (!OUT_OK(v) || i >= 16) { if (v) gl_error(GL_INVALID_VALUE); return; } for (int k = 0; k < 4; k++) v[k] = S.va_kind[i] ? S.va_i[i][k] : glint_f(S.va[i][k]);   /* r189 (02-7) */ return; }   /*r72*/
if (!va_get(i, p, v)) gl_error(GL_INVALID_ENUM);
}
GL(glGetVertexAttribIiv, void, GLuint i, GLenum p, GLint *v) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)((p==0x8626?4:1)*sizeof *v); if (r132_n0 < 0 || !r132_snap_outz(&r132_s0, v, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 v = (__typeof__(v))r132_s0.host;
 h_glGetVertexAttribiv(i, p, v); }
GL(glGetVertexAttribIuiv, void, GLuint i, GLenum p, GLuint *v) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)((p==0x8626?4:1)*sizeof *v); if (r132_n0 < 0 || !r132_snap_outz(&r132_s0, v, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 v = (__typeof__(v))r132_s0.host;

if (!OUT_OK(v)) return;   /*r73*/
if (p == 0x8626 && i < 16) { if (!OUT_OK(v)) return; for (int k = 0; k < 4; k++) v[k] = (GLuint)S.va_i[i][k]; return; }   /*r72*/
GLint iv; if (va_get(i, p, &iv)) *v = (GLuint)iv; else gl_error(GL_INVALID_ENUM);
}
GL(glGetVertexAttribLdv, void, GLuint i, GLenum p, GLdouble *v) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)((p==0x8626?4:1)*sizeof *v); if (r132_n0 < 0 || !r132_snap_outz(&r132_s0, v, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 v = (__typeof__(v))r132_s0.host;

if (!OUT_OK(v)) return;   /*r73*/
if (p == 0x8626 && i < 16) { if (!OUT_OK(v)) return; for (int k = 0; k < 4; k++) v[k] = S.va[i][k]; return; }   /*r72*/
GLint iv; if (va_get(i, p, &iv)) *v = iv; else gl_error(GL_INVALID_ENUM);
}
GL(glGetVertexAttribPointerv, void, GLuint i, GLenum p, void **v) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *v); if (r132_n0 < 0 || !r132_snap_outz(&r132_s0, v, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 v = (__typeof__(v))r132_s0.host;

if (!OUT_OK(v) || p != 0x8645 || i >= 16) { if (v) gl_error(p != 0x8645 ? GL_INVALID_ENUM : GL_INVALID_VALUE); return; }   /*r72*/
vao_t *o = cur_vao(); *v = (void *)(uintptr_t)(vb_of(o, (int)i)->off + o->a[i].rel);
}
static int vao_dsa(GLuint name, GLuint *save) {
if (!name || name >= g_nvaos || !g_vaos[name] || !g_vaos[name]->bound) { gl_error(GL_INVALID_OPERATION); return 0; }   /*r73*/
*save = S.vao; S.vao = name; return 1;
}
#define VAO_DSA(name, call) GLuint sv; if (vao_dsa(name, &sv)) { call; S.vao = sv; }
GL(glVertexArrayVertexBuffer, void, GLuint vao, GLuint bi, GLuint buf, GLintptr off, GLsizei stride) { VAO_DSA(vao, h_glBindVertexBuffer(bi, buf, off, stride)) }
GL(glVertexArrayVertexBuffers, void, GLuint vao, GLuint first, GLsizei n, const GLuint *bufs, const GLintptr *offs, const GLsizei *strides) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_snap_t r132_s1 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_snap_t r132_s2 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(r132_bytes(n,sizeof *bufs,1<<20)); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, bufs, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 { int64_t r132_n1 = (int64_t)(r132_bytes(n,sizeof *offs,1<<20)); if (r132_n1 < 0 || !r132_snap_in(&r132_s1, offs, (size_t)r132_n1)) { gl_error(GL_INVALID_VALUE); return; } }
 { int64_t r132_n2 = (int64_t)(r132_bytes(n,sizeof *strides,1<<20)); if (r132_n2 < 0 || !r132_snap_in(&r132_s2, strides, (size_t)r132_n2)) { gl_error(GL_INVALID_VALUE); return; } }
 bufs = (__typeof__(bufs))r132_s0.host;
 offs = (__typeof__(offs))r132_s1.host;
 strides = (__typeof__(strides))r132_s2.host;
 VAO_DSA(vao, h_glBindVertexBuffers(first, n, bufs, offs, strides)) }
GL(glVertexArrayElementBuffer, void, GLuint vao, GLuint buf) { VAO_DSA(vao, h_glBindBuffer(GL_ELEMENT_ARRAY_BUFFER, buf)) }
GL(glVertexArrayAttribFormat, void, GLuint vao, GLuint i, GLint size, GLenum type, uint32_t norm, GLuint rel) { VAO_DSA(vao, h_glVertexAttribFormat(i, size, type, norm, rel)) }
GL(glVertexArrayAttribIFormat, void, GLuint vao, GLuint i, GLint size, GLenum type, GLuint rel) { VAO_DSA(vao, h_glVertexAttribIFormat(i, size, type, rel)) }
GL(glVertexArrayAttribLFormat, void, GLuint vao, GLuint i, GLint size, GLenum type, GLuint rel) { VAO_DSA(vao, h_glVertexAttribLFormat(i, size, type, rel)) }
GL(glVertexArrayAttribBinding, void, GLuint vao, GLuint i, GLuint bi) { VAO_DSA(vao, h_glVertexAttribBinding(i, bi)) }
GL(glVertexArrayBindingDivisor, void, GLuint vao, GLuint bi, GLuint d) { VAO_DSA(vao, h_glVertexBindingDivisor(bi, d)) }
GL(glGetVertexArrayiv, void, GLuint vao, GLenum p, GLint *v) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(get_count_int(p)*sizeof *v);   /* r134: delega en glGetIntegerv, misma cota */ if (r132_n0 < 0 || !r132_snap_outz(&r132_s0, v, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 v = (__typeof__(v))r132_s0.host;
 VAO_DSA(vao, h_glGetIntegerv(p, v)) }
GL(glGetVertexArrayIndexediv, void, GLuint vao, GLuint i, GLenum p, GLint *v) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *v); if (r132_n0 < 0 || !r132_snap_outz(&r132_s0, v, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 v = (__typeof__(v))r132_s0.host;

if (!OUT_OK(v)) return;   /*r72*/
if (!vao || vao >= g_nvaos || !g_vaos[vao] || !g_vaos[vao]->bound) { gl_error(GL_INVALID_OPERATION); return; } if (i >= 16) { gl_error(GL_INVALID_VALUE); return; }   /*r73*/
vao_t *o = g_vaos[vao]; vbind_t *b = &o->b[i];
switch (p) {
    case 0x82d6: *v = b->div; return; case 0x82d7: *v = (GLint)b->off; return;
    case 0x8f4f: *v = (GLint)b->buf.name; return; case 0x8624: *v = b->stride; return;
    default: { GLuint sv; if (vao_dsa(vao, &sv)) { if (!va_get(i, p, v)) gl_error(GL_INVALID_ENUM); S.vao = sv; } return; }
}
}
GL(glGetVertexArrayIndexed64iv, void, GLuint vao, GLuint i, GLenum p, int64_t *v) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *v); if (r132_n0 < 0 || !r132_snap_outz(&r132_s0, v, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 v = (__typeof__(v))r132_s0.host;

if (!OUT_OK(v)) return;   /*r72*/
if (!vao || vao >= g_nvaos || !g_vaos[vao] || !g_vaos[vao]->bound) { gl_error(GL_INVALID_OPERATION); return; } if (i >= 16) { gl_error(GL_INVALID_VALUE); return; }   /*r73*/
if (p == 0x82d7) { *v = (int64_t)g_vaos[vao]->b[i].off; return; }
GLint iv = 0; h_glGetVertexArrayIndexediv(vao, i, p, &iv); *v = iv;   /*r73*/
}
static int fb_dsa(GLuint fb) { if (fb && (!fb_of(fb) || !fb_of(fb)->bound)) { gl_error(GL_INVALID_OPERATION); return 0; } return 1; }
GLB(glNamedFramebufferTextureLayer, void, GLuint fb, GLenum att, GLuint t, GLint level, GLint layer) {
if (!fb_dsa(fb)) return;
if (t && (!tex_of(t) || !tex_of(t)->target)) { gl_error(GL_INVALID_VALUE); return; }
fb_attach_obj(fb, att, 1, t, t ? level : 0, t ? layer : 0, 1);
}
GLB(glNamedFramebufferRenderbuffer, void, GLuint fb, GLenum att, GLenum rbt, GLuint r) { if (rbt != GL_RENDERBUFFER) { gl_error(GL_INVALID_ENUM); return; } if (fb_dsa(fb)) fb_attach_obj(fb, att, 2, r, 0, 0, 1); }   /*r73*/
GLB(glNamedFramebufferDrawBuffer, void, GLuint fb, GLenum b) { if (fb_dsa(fb)) { GLuint sv = S.fb; S.fb = fb; h_glDrawBuffers(1, &b); S.fb = sv; } }
GLB(glNamedFramebufferDrawBuffers, void, GLuint fb, GLsizei n, const GLenum *b) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(r132_bytes(n,sizeof *b,1<<20)); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, b, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 b = (__typeof__(b))r132_s0.host;
 if (fb_dsa(fb)) { GLuint sv = S.fb; S.fb = fb; h_glDrawBuffers(n, b); S.fb = sv; } }
GL(glNamedFramebufferReadBuffer, void, GLuint fb, GLenum b) { if (fb_dsa(fb)) { GLuint sv = S.read_fb; S.read_fb = fb; h_glReadBuffer(b); S.read_fb = sv; } }
GLB(glClearNamedFramebufferfv, void, GLuint fb, GLenum buf, GLint db, const GLfloat *v) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(4*sizeof *v); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, v, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 v = (__typeof__(v))r132_s0.host;
 if (fb_dsa(fb)) { GLuint sv = S.fb; S.fb = fb; h_glClearBufferfv(buf, db, v); S.fb = sv; } }
GLB(glClearNamedFramebufferiv, void, GLuint fb, GLenum buf, GLint db, const GLint *v) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(4*sizeof *v); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, v, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 v = (__typeof__(v))r132_s0.host;
 if (fb_dsa(fb)) { GLuint sv = S.fb; S.fb = fb; h_glClearBufferiv(buf, db, v); S.fb = sv; } }
GLB(glClearNamedFramebufferuiv, void, GLuint fb, GLenum buf, GLint db, const GLuint *v) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(4*sizeof *v); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, v, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 v = (__typeof__(v))r132_s0.host;
 if (fb_dsa(fb)) { GLuint sv = S.fb; S.fb = fb; h_glClearBufferuiv(buf, db, v); S.fb = sv; } }
GLB(glClearNamedFramebufferfi, void, GLuint fb, GLenum buf, GLint db, GLfloat d, GLint s) { if (fb_dsa(fb)) { GLuint sv = S.fb; S.fb = fb; h_glClearBufferfi(buf, db, d, s); S.fb = sv; } }
GL_SPLIT_STACK(glBlitNamedFramebuffer, void, 32, /* r207 (02-1): 12 args y pila dx1/dy1/mask/filter = 32; con 24 filter salia sin copiar */ GLuint rf, GLuint df, GLint sx0, GLint sy0, GLint sx1, GLint sy1, GLint dx0, GLint dy0, GLint dx1, int64_t dy1, int64_t mask, int64_t filter) {
/* r205 (02-1): dy1/mask/filter de 32 bits en slots de 8 bytes;
 * truncar antes de validar (la mitad alta no es del guest). */
dy1 = (int32_t)dy1; mask = (uint32_t)mask; filter = (uint32_t)filter;
if ((mask & ~0x4500) || ((mask & 0x500) && filter == GL_LINEAR)) { gl_error(mask & ~0x4500 ? GL_INVALID_VALUE : GL_INVALID_OPERATION); return; } if (filter != GL_NEAREST && filter != GL_LINEAR) { gl_error(GL_INVALID_ENUM); return; } if (!fb_dsa(rf) || !fb_dsa(df)) return;   /*r73*/
GLuint sr = S.read_fb, sd = S.fb; S.read_fb = rf; S.fb = df;
blit_args a = {{sx0, sy0, sx1, sy1}, {dx0, dy0, dx1, (GLint)dy1}, (GLbitfield)mask};
((void (*)(const blit_args *))(const void *)blit_impl_bs)(&a);
S.read_fb = sr; S.fb = sd;
}
GL(glInvalidateNamedFramebufferData, void, GLuint fb, GLsizei n, const GLenum *att) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(r132_bytes(n,sizeof *att,1<<20)); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, att, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 att = (__typeof__(att))r132_s0.host;
 if (fb_dsa(fb)) { GLuint sv = S.fb; S.fb = fb; (void)inval_ok(GL_FRAMEBUFFER, n, att); S.fb = sv; } }   /*r73*/
GL_SPLIT_STACK(glInvalidateNamedFramebufferSubData, void, 0, /* r207 (02-3): 7 args sin pila */ GLuint fb, GLsizei n, const GLenum *att, GLint x, GLint y, GLsizei w, GLsizei h) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(r132_bytes(n,sizeof *att,1<<20)); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, att, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 att = (__typeof__(att))r132_s0.host;

(void)x; (void)y; if (w < 0 || h < 0) { gl_error(GL_INVALID_VALUE); return; } if (fb_dsa(fb)) { GLuint sv = S.fb; S.fb = fb; (void)inval_ok(GL_FRAMEBUFFER, n, att); S.fb = sv; }   /*r73*/
}
GL(glGetNamedFramebufferAttachmentParameteriv, void, GLuint fb, GLenum att, GLenum p, GLint *v) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *v); if (r132_n0 < 0 || !r132_snap_outz(&r132_s0, v, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 v = (__typeof__(v))r132_s0.host;

if (!fb_dsa(fb)) return; GLuint sv = S.fb; S.fb = fb; h_glGetFramebufferAttachmentParameteriv(GL_DRAW_FRAMEBUFFER, att, p, v); S.fb = sv;
}
static int rb_dsa(GLuint name, rb_bind_t *save) {
rb_t *r = rb_of(name);
if (!r || !r->bound) { gl_error(GL_INVALID_OPERATION); return 0; }
*save = S.rb; S.rb = (rb_bind_t){name, r}; return 1;
}
GLB(glNamedRenderbufferStorage, void, GLuint name, GLenum ifmt, GLsizei w, GLsizei h) {
rb_bind_t sv; if (rb_dsa(name, &sv)) { h_glRenderbufferStorage(GL_RENDERBUFFER, ifmt, w, h); S.rb = sv; }
}
GLB(glNamedRenderbufferStorageMultisample, void, GLuint name, GLsizei samples, GLenum ifmt, GLsizei w, GLsizei h) {
rb_bind_t sv; if (rb_dsa(name, &sv)) { h_glRenderbufferStorageMultisample(GL_RENDERBUFFER, samples, ifmt, w, h); S.rb = sv; }
}
GL(glGetNamedRenderbufferParameteriv, void, GLuint name, GLenum p, GLint *v) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *v); if (r132_n0 < 0 || !r132_snap_outz(&r132_s0, v, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 v = (__typeof__(v))r132_s0.host;

rb_bind_t sv; if (rb_dsa(name, &sv)) { h_glGetRenderbufferParameteriv(GL_RENDERBUFFER, p, v); S.rb = sv; }
}
static tex_bind_t *tex_dsa(GLuint name, tex_bind_t *save) {
tex_t *t = tex_of(name);
GLenum ttgt = t ? t->target : 0;   /* r180 (02-6): t->target leido en la guarda, el slot y el RED */
if (!t || !ttgt) { gl_error(GL_INVALID_OPERATION); return NULL; }   /* r180 (02-6) */
tex_bind_t *slot = unit_slot(S.unit, ttgt);   /* r180 (02-6) */
if (!slot) { RED1("DSA texture target %#x not implemented", ttgt); return NULL; }   /* r180 (02-6) */
*save = *slot; tex_bind_set(slot, name, t); return slot;
}
#define TEX_DSA(name, call) tex_bind_t sv; tex_bind_t *slot = tex_dsa(name, &sv); if (slot) { GLenum tgt = tex_of(name)->target; (void)tgt; call; tex_bind_set(slot, sv.name, sv.obj); }
GL(glBindTextureUnit, void, GLuint unit, GLuint tex) {
if (unit >= NUNITS) { gl_error(GL_INVALID_VALUE); return; }
if (!tex) { h_glBindTextures(unit, 1, NULL); return; }
tex_t *t = tex_of(tex);
GLenum ttgt = t ? t->target : 0;   /* r180 (02-6): idem en glBindTextureUnit */
if (!t || !ttgt) { gl_error(GL_INVALID_OPERATION); return; }   /* r180 (02-6) */
tex_bind_t *slot = unit_slot((int)unit, ttgt);   /* r180 (02-6) */
if (!slot) { RED1("glBindTextureUnit target %#x not implemented", ttgt); return; }   /* r180 (02-6) */
tex_bind_set(slot, tex, t);
}
GLB(glTextureStorage3D, void, GLuint name, GLsizei levels, GLenum ifmt, GLsizei w, GLsizei h, GLsizei d) {
tex_t *t = tex_of(name);
if (!t || (t->target != GL_TEXTURE_3D && t->target != GL_TEXTURE_2D_ARRAY)) { gl_error(GL_INVALID_OPERATION); return; }
if (levels < 1 || w < 1 || h < 1 || d < 1 || w > 16384 || h > 16384 || d > 2048) { gl_error(GL_INVALID_VALUE); return; }
if (t->slevels || (uint32_t)levels > tex_max_levels((uint32_t)w, (uint32_t)h, t->target == GL_TEXTURE_3D ? (uint32_t)d : 1)) { gl_error(GL_INVALID_OPERATION); return; }
if (tex_unsized_ifmt(ifmt)) { gl_error(GL_INVALID_ENUM); return; }
int cv, f = fmt_pick((GLint)ifmt, 0, 0, &cv);
if (f < 0) { RED1("glTextureStorage3D(%#x, %#x) not implemented", t->target, ifmt); return; }
tex_storage_set(t, levels, ifmt, f, w, h, d);
}
GL(glTextureStorage1D, void, GLuint name, GLsizei levels, GLenum ifmt, GLsizei w) {
(void)name; (void)levels; (void)ifmt; (void)w; RED1("glTextureStorage1D: 1D not implemented"); gl_error(GL_INVALID_OPERATION);
}
GL(glTextureStorage2DMultisample, void, GLuint name, GLsizei samples, GLenum ifmt, GLsizei w, GLsizei h, uint32_t fixed) {
(void)name; (void)samples; (void)ifmt; (void)w; (void)h; (void)fixed;
RED1("glTextureStorage2DMultisample: MS textures not implemented"); gl_error(GL_INVALID_OPERATION);
}
GL_SPLIT_STACK(glTextureStorage3DMultisample, void, 0, /* r207 (02-3): 7 args sin pila */ GLuint name, GLsizei samples, GLenum ifmt, GLsizei w, GLsizei h, GLsizei d, uint32_t fixed) {
(void)name; (void)samples; (void)ifmt; (void)w; (void)h; (void)d; (void)fixed;
RED1("glTextureStorage3DMultisample: MS textures not implemented"); gl_error(GL_INVALID_OPERATION);
}
GL_SPLIT_STACK(glTextureSubImage3D, void, 24, GLuint name, GLint level, GLint x, GLint y, GLint z, GLsizei w, GLsizei h, int64_t d, int64_t format, int64_t type, const void *pixels) {
TEX_DSA(name, h_glTexSubImage3D(tgt, level, x, y, z, w, h, (GLsizei)d, (GLenum)format, (GLenum)type, pixels))
}
GL(glCompressedTextureImage2D, void, GLuint name, GLint level, GLenum ifmt, GLsizei w, GLsizei h, GLint border, GLsizei size, const void *data) {
compressed_call((compressed_args){.format = ifmt, .level = level, .w = w, .h = h, .d = 1, .border = border, .size = size, .data = data, .dims = 2, .dsa = 1, .tex_name = name});
}
GL_SPLIT_STACK(glCompressedTextureImage3D, void, 8, GLuint name, GLint level, GLenum ifmt, GLsizei w, GLsizei h, GLsizei d, GLint border, GLsizei size, const void *data) {
compressed_call((compressed_args){.format = ifmt, .level = level, .w = w, .h = h, .d = d, .border = border, .size = size, .data = data, .dims = 3, .dsa = 1, .tex_name = name});
}
GL_SPLIT_STACK(glCompressedTextureSubImage3D, void, 24, GLuint name, GLint level, GLint x, GLint y, GLint z, GLsizei w, GLsizei h, int64_t d, int64_t format, int64_t size, const void *data) {
compressed_call((compressed_args){.format = (GLenum)format, .level = level, .x = x, .y = y, .z = z, .w = w, .h = h, .d = (GLsizei)d, .size = (GLsizei)size, .data = data, .sub = 1, .dims = 3, .dsa = 1, .tex_name = name});
}
GLB(glCopyTextureSubImage2D, void, /* r208 (02-3): 8 args sin pila y destino GLB; split no cambiaba a big-stack */ GLuint name, GLint level, GLint xo, GLint yo, GLint x, GLint y, GLsizei w, GLsizei h) {
TEX_DSA(name, h_glCopyTexSubImage2D(tgt, level, xo, yo, x, y, w, h))
}
GL_SPLIT_STACK(glCopyTextureSubImage3D, void, 8, /* r207 (02-3): 9 args y pila h = 8 */ GLuint name, GLint level, GLint xo, GLint yo, int64_t zo, int64_t x, int64_t y, int64_t w, int64_t h) {
TEX_DSA(name, h_glCopyTexSubImage3D(tgt, level, xo, yo, (GLint)zo, (GLint)x, (GLint)y, (GLsizei)w, (GLsizei)h))
}
GLB(glGetTextureImage, void, GLuint name, GLint level, GLenum format, GLenum type, void *data) { TEX_DSA(name, h_glGetTexImage(tgt, level, format, type, data)) }
GLB(glGetCompressedTextureImage, void, GLuint name, GLint level, void *data) { TEX_DSA(name, h_glGetCompressedTexImage(tgt, level, data)) }
GL(glGetTextureLevelParameteriv, void, GLuint name, GLint level, GLenum p, GLint *v) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *v); if (r132_n0 < 0 || !r132_snap_outz(&r132_s0, v, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 v = (__typeof__(v))r132_s0.host;
 TEX_DSA(name, h_glGetTexLevelParameteriv(tgt, level, p, v)) }
GL(glGetTextureLevelParameterfv, void, GLuint name, GLint level, GLenum p, GLfloat *v) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *v); if (r132_n0 < 0 || !r132_snap_outz(&r132_s0, v, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 v = (__typeof__(v))r132_s0.host;

if (!OUT_OK(v)) return;   /*r72*/
GLint iv = 0; h_glGetTextureLevelParameteriv(name, level, p, &iv); *v = (GLfloat)iv;
}
GL(glGetTexLevelParameterfv, void, GLenum target, GLint level, GLenum p, GLfloat *v) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *v); if (r132_n0 < 0 || !r132_snap_outz(&r132_s0, v, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 v = (__typeof__(v))r132_s0.host;

if (!OUT_OK(v)) return;   /*r72*/
GLint iv = 0; h_glGetTexLevelParameteriv(target, level, p, &iv); *v = (GLfloat)iv;
}
GL_SPLIT_STACK(glGetTextureSubImage, void, 32, /* r207 (02-2): 12 args y pila format/type/buf/data = 32; con 24 data salia sin copiar */ GLuint name, GLint level, GLint x, GLint y, GLint z, GLsizei w, GLsizei h, int64_t d, int64_t format, int64_t type, int64_t buf, void *data) {
/* r205 (02-2): d/buf de 32 bits en slots de 8 bytes; sin truncar,
 * la mitad alta decidía el signo y la cota del buffer. */
d = (int32_t)d; buf = (int32_t)buf;
tex_t *t = tex_of(name);
if (!t || !t->target || level < 0 || level >= MAXLV || buf < 0 || x < 0 || y < 0 || z < 0 || w < 0 || h < 0 || d < 0) { gl_error(GL_INVALID_VALUE); return; }
size_t need = pix_need(w, h, (GLenum)format, (GLenum)type);
if (need && d > 0 && !data && !S.pack_buf.obj) { gl_error(GL_INVALID_VALUE); return; }   /*r73*/
if (need == SIZE_MAX || (d > 1 && need > SIZE_MAX / (size_t)d) || need * (size_t)(d > 0 ? d : 1) > (size_t)buf) { gl_error(GL_INVALID_OPERATION); return; }
if (!x && !y && !z && w == (GLsizei)umax(1, t->w >> level) && h == (GLsizei)umax(1, t->h >> level) && d <= 1) { ((void (*)(GLuint, GLint, GLenum, GLenum, void *))(const void *)h_glGetTextureImage_bs)(name, level, (GLenum)format, (GLenum)type, data); return;   /* r208 (02-4): readback GLB por su stub big-stack, no en pila guest */ }
RED1("glGetTextureSubImage partial region not implemented"); gl_error(GL_INVALID_OPERATION);
}
GL_SPLIT_STACK(glGetCompressedTextureSubImage, void, 16, /* r207 (02-3): 10 args y pila buf/data = 16 */ GLuint name, GLint level, GLint x, GLint y, GLint z, GLsizei w, GLsizei h, int64_t d, int64_t buf, void *data) {
d = (int32_t)d; buf = (int32_t)buf;   /* r205 (02-2): idem */
tex_t *t = tex_of(name);
if (!t || !t->target || level < 0 || level >= MAXLV || buf < 0 || x < 0 || y < 0 || z < 0 || w < 0 || h < 0 || d < 0) { gl_error(GL_INVALID_VALUE); return; }
if (!x && !y && !z && w == (GLsizei)umax(1, t->w >> level) && h == (GLsizei)umax(1, t->h >> level) && d <= 1) {
    GLint sz = 0; h_glGetTextureLevelParameteriv(name, level, 0x86a0, &sz);
    if (sz > buf) { gl_error(GL_INVALID_OPERATION); return; }
    ((void (*)(GLuint, GLint, void *))(const void *)h_glGetCompressedTextureImage_bs)(name, level, data); return;   /* r208 (02-4): idem */
}
RED1("glGetCompressedTextureSubImage partial region not implemented"); gl_error(GL_INVALID_OPERATION);
}
GL_SPLIT_STACK(glTextureView, void, 0, /* r207 (02-3): 8 args sin pila */ GLuint name, GLenum target, GLuint orig, GLenum ifmt, GLuint minlev, GLuint nlev, GLuint minlay, GLuint nlay) {
{ tex_t *o = tex_of(orig); if (!o || !o->target || !name || tex_of(name)) { gl_error(GL_INVALID_OPERATION); return; }   /*r73*/
  if (target != GL_TEXTURE_2D && target != GL_TEXTURE_CUBE_MAP && target != GL_TEXTURE_3D && target != GL_TEXTURE_2D_ARRAY && !tex_tgt_unimpl(target)) { gl_error(GL_INVALID_ENUM); return; }
  if (!nlev || !nlay) { gl_error(GL_INVALID_VALUE); return; } (void)ifmt; (void)minlev; (void)minlay; }
RED1("glTextureView not implemented"); gl_error(GL_INVALID_OPERATION);
}
static void fbind_set(prog_t *p, const GLchar *name, GLint loc, GLint idx) {
int j = 0; while (j < p->nfbind && strcmp(p->fbind[j].name, name)) j++;
if (j == p->nfbind) {
    if (j == p->capfbind) { if (j > INT_MAX / 2) { gl_error(GL_OUT_OF_MEMORY); return; } int cap = j ? 2 * j : 8; abind_t *g = realloc(p->fbind, (size_t)cap * sizeof *g); if (!g) { gl_error(GL_OUT_OF_MEMORY); return; } p->fbind = g; p->capfbind = cap; }   /* r159 (02-4): 2*j sin cota int */
    abind_t *fb = &p->fbind[j];   /* r171 (02-5): p->fbind[j] recalculado al crear y al fijar el indice (tras el realloc) */
    fb->name = strdup(name); if (!fb->name) { gl_error(GL_OUT_OF_MEMORY); return; } p->nfbind++;   /* r171 (02-5) */
    fb->index = loc | idx << 16; return;   /* r171 (02-5) */
}
p->fbind[j].index = loc | idx << 16;
}
GL(glBindFragDataLocation, void, GLuint pr, GLuint loc, const GLchar *name) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 if (!r132_snap_str(&r132_s0, name, 4096)) { gl_error(GL_INVALID_VALUE); return; }
 name = (__typeof__(name))r132_s0.host;

if (!SP_CHECK(pr, 1) || !OUT_OK(name)) return;   /*r73*/
if (loc >= NGL_COLORS) { gl_error(GL_INVALID_VALUE); return; }
if (!strncmp(name, "gl_", 3)) { gl_error(GL_INVALID_OPERATION); return; }   /* r199 (02-2) */
fbind_set(prog_of(pr), name, (GLint)loc, 0);
}
GL(glBindFragDataLocationIndexed, void, GLuint pr, GLuint loc, GLuint idx, const GLchar *name) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 if (!r132_snap_str(&r132_s0, name, 4096)) { gl_error(GL_INVALID_VALUE); return; }
 name = (__typeof__(name))r132_s0.host;

if (!SP_CHECK(pr, 1) || !OUT_OK(name)) return;   /*r73*/
if (loc >= NGL_COLORS || idx > 1) { gl_error(GL_INVALID_VALUE); return; }
if (!strncmp(name, "gl_", 3)) { gl_error(GL_INVALID_OPERATION); return; }   /* r199 (02-2) */
fbind_set(prog_of(pr), name, (GLint)loc, (GLint)idx);
}
static int fbind_of(prog_t *p, const GLchar *name) {
if (!p || !name) return -1;
/* r154 (02-8): glGetFragDataLocation/Index escaneaban fbind por
 * llamada; ultimo acierto validado y el index se relee de la
 * tabla (fbind_set puede cambiarlo para el mismo nombre). */
static prog_t *last_p; static int last_j = -1; static char last_nm[128];
if (p == last_p && last_j >= 0 && last_j < p->nfbind && !strcmp(last_nm, name)
    && !strcmp(p->fbind[last_j].name, name)) return p->fbind[last_j].index;
for (int j = 0; j < p->nfbind; j++) if (!strcmp(p->fbind[j].name, name)) {
    if (strlen(name) < sizeof last_nm) { last_p = p; last_j = j; strlcpy(last_nm, name, sizeof last_nm); }
    return p->fbind[j].index;
}
return -1;
}
GL(glGetFragDataLocation, GLint, GLuint pr, const GLchar *name) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 if (!r132_snap_str(&r132_s0, name, 4096)) return -1;
 name = (__typeof__(name))r132_s0.host;

if (!SP_CHECK(pr, 1) || !OUT_OK(name)) return -1;   /*r73*/
prog_t *p = prog_of(pr); int b = fbind_of(p, name);
if (b >= 0) return b & 0xffff;
return p->linked && p->fs ? 0 : -1;   
}
GL(glGetFragDataIndex, GLint, GLuint pr, const GLchar *name) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 if (!r132_snap_str(&r132_s0, name, 4096)) return -1;
 name = (__typeof__(name))r132_s0.host;

if (!SP_CHECK(pr, 1) || !OUT_OK(name)) return -1;   /*r73*/
int b = fbind_of(prog_of(pr), name);
return b >= 0 ? b >> 16 : 0;
}
GL(glGetProgramResourceLocation, GLint, GLuint pr, GLenum iface, const GLchar *name) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 if (!r132_snap_str(&r132_s0, name, 4096)) return -1;
 name = (__typeof__(name))r132_s0.host;

if (!SP_CHECK(pr, 1) || !OUT_OK(name)) return -1;   /*r73*/
if (iface != RI_UNIFORM && iface != 0x92e4 && iface != RI_PROGRAM_INPUT) { gl_error(GL_INVALID_ENUM); return -1; }   /*r73*/
prog_t *p = prog_of(pr);
if (iface == RI_UNIFORM) return h_glGetUniformLocation(pr, name);
if (iface == 0x92e4) return h_glGetFragDataLocation(pr, name);   
if (iface == RI_PROGRAM_INPUT) return h_glGetAttribLocation(pr, name);   /* r154 (02-5): mismo escaneo duplicado, sin el ultimo acierto */
return -1;
}
GL(glGetProgramResourceLocationIndex, GLint, GLuint pr, GLenum iface, const GLchar *name) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 if (!r132_snap_str(&r132_s0, name, 4096)) return -1;
 name = (__typeof__(name))r132_s0.host;

if (iface == 0x92e4) return h_glGetFragDataIndex(pr, name);
return h_glGetProgramResourceLocation(pr, iface, name) >= 0 ? 0 : -1;
}
GL(glShaderStorageBlockBinding, void, GLuint pr, GLuint index, GLuint binding) {
if (!SP_CHECK(pr, 1)) return;
(void)index; (void)binding; RED1("glShaderStorageBlockBinding: SSBO not served"); gl_error(GL_INVALID_OPERATION);
}
GL(glGetActiveAtomicCounterBufferiv, void, GLuint pr, GLuint index, GLenum p, GLint *v) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *v); if (r132_n0 < 0 || !r132_snap_outz(&r132_s0, v, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 v = (__typeof__(v))r132_s0.host;

if (!OUT_OK(v) || !SP_CHECK(pr, 1)) return;   /*r72*/
(void)index; (void)p; RED1("glGetActiveAtomicCounterBufferiv: atomics not served"); *v = 0;
}
static int stage_ok(GLenum st) { return st == GL_VERTEX_SHADER || st == GL_FRAGMENT_SHADER || st == 0x8dd9 || st == 0x8e88 || st == 0x8e89 || st == 0x91b9; }   /*r73*/
GL(glGetSubroutineIndex, GLuint, GLuint pr, GLenum stage, const GLchar *name) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 if (!r132_snap_str(&r132_s0, name, 4096)) return 0xffffffffu;
 name = (__typeof__(name))r132_s0.host;

if (!SP_CHECK(pr, 1) || !OUT_OK(name)) return 0xffffffffu; if (!stage_ok(stage)) gl_error(GL_INVALID_ENUM); return 0xffffffffu;   /*r73*/
}
GL(glGetSubroutineUniformLocation, GLint, GLuint pr, GLenum stage, const GLchar *name) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 if (!r132_snap_str(&r132_s0, name, 4096)) return -1;
 name = (__typeof__(name))r132_s0.host;

if (!SP_CHECK(pr, 1) || !OUT_OK(name)) return -1; if (!stage_ok(stage)) gl_error(GL_INVALID_ENUM); return -1;   /*r73*/
}
GL(glGetActiveSubroutineUniformiv, void, GLuint pr, GLenum stage, GLuint index, GLenum p, GLint *v) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *v); if (r132_n0 < 0 || !r132_snap_outz(&r132_s0, v, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 v = (__typeof__(v))r132_s0.host;

(void)stage; (void)index; (void)p; if (OUT_OK(v) && SP_CHECK(pr, 1)) { gl_error(GL_INVALID_VALUE); *v = 0; }   /*r72*/
}
GL(glGetActiveSubroutineUniformName, void, GLuint pr, GLenum stage, GLuint index, GLsizei size, GLsizei *len, GLchar *name) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_snap_t r132_s1 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *len); if (r132_n0 < 0 || !r132_snap_outz(&r132_s0, len, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 { int64_t r132_n1 = (int64_t)(r132_bytes(size,sizeof *name,1<<20)); if (r132_n1 < 0 || !r132_snap_outz(&r132_s1, name, (size_t)r132_n1)) { gl_error(GL_INVALID_VALUE); return; } }
 len = (__typeof__(len))r132_s0.host;
 name = (__typeof__(name))r132_s1.host;

(void)stage; (void)index; if (size < 0) { gl_error(GL_INVALID_VALUE); return; } if (!SP_CHECK(pr, 1)) return;   /*r72*/
gl_error(GL_INVALID_VALUE); if (len) *len = 0; if (name && size > 0) name[0] = 0;
}
GL(glGetActiveSubroutineName, void, GLuint pr, GLenum stage, GLuint index, GLsizei size, GLsizei *len, GLchar *name) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_snap_t r132_s1 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *len); if (r132_n0 < 0 || !r132_snap_outz(&r132_s0, len, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 { int64_t r132_n1 = (int64_t)(r132_bytes(size,sizeof *name,1<<20)); if (r132_n1 < 0 || !r132_snap_outz(&r132_s1, name, (size_t)r132_n1)) { gl_error(GL_INVALID_VALUE); return; } }
 len = (__typeof__(len))r132_s0.host;
 name = (__typeof__(name))r132_s1.host;

h_glGetActiveSubroutineUniformName(pr, stage, index, size, len, name);
}
GL(glUniformSubroutinesuiv, void, GLenum stage, GLsizei count, const GLuint *indices) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(r132_bytes(count,sizeof *indices,1<<20)); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, indices, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 indices = (__typeof__(indices))r132_s0.host;

if (!stage_ok(stage)) { gl_error(GL_INVALID_ENUM); return; } if (count < 0 || (count && !indices)) { gl_error(GL_INVALID_VALUE); return; } if (count) gl_error(GL_INVALID_VALUE);   /*r73*/
}
GL(glGetUniformSubroutineuiv, void, GLenum stage, GLint loc, GLuint *v) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *v); if (r132_n0 < 0 || !r132_snap_outz(&r132_s0, v, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 v = (__typeof__(v))r132_s0.host;

(void)stage; (void)loc; gl_error(GL_INVALID_VALUE); if (v) *v = 0;   /*r72*/
}
GL(glGetProgramStageiv, void, GLuint pr, GLenum stage, GLenum p, GLint *v) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *v); if (r132_n0 < 0 || !r132_snap_outz(&r132_s0, v, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 v = (__typeof__(v))r132_s0.host;

if (!OUT_OK(v)) return; if (!SP_CHECK(pr, 1)) { *v = 0; return; }   /*r72*/
/* r202 (02-7): la etapa se ignoraba: una invalida
 * contestaba 0 con exito en vez de INVALID_ENUM, al
 * reves que el resto de getters por etapa. */
if (!stage_ok(stage)) { gl_error(GL_INVALID_ENUM); *v = 0; return; }
if (p >= 0x8de5 && p <= 0x8de9) { *v = 0; return; } 
gl_error(GL_INVALID_ENUM); *v = 0;
}
GL(glProgramParameteri, void, GLuint pr, GLenum p, GLint v) {
if (!SP_CHECK(pr, 1)) return;
prog_t *x = prog_of(pr);
if (p == 0x8258) x->separable = v != 0;
else if (p == 0x8257) x->bin_retr = v != 0;
else gl_error(GL_INVALID_ENUM);
}
GL(glGetProgramBinary, void, GLuint pr, GLsizei buf, GLsizei *len, GLenum *format, void *binary) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_snap_t r132_s1 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_snap_t r132_s2 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *len); if (r132_n0 < 0 || !r132_snap_outz(&r132_s0, len, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 { int64_t r132_n1 = (int64_t)(sizeof *format); if (r132_n1 < 0 || !r132_snap_outz(&r132_s1, format, (size_t)r132_n1)) { gl_error(GL_INVALID_VALUE); return; } }
 { int64_t r132_n2 = (int64_t)(r132_bytes(buf,1,1<<28)); if (r132_n2 < 0 || !r132_snap_outz(&r132_s2, binary, (size_t)r132_n2)) { gl_error(GL_INVALID_VALUE); return; } }
 len = (__typeof__(len))r132_s0.host;
 format = (__typeof__(format))r132_s1.host;
 binary = (__typeof__(binary))r132_s2.host;

(void)binary; if (buf < 0) { gl_error(GL_INVALID_VALUE); return; } if (!SP_CHECK(pr, 1)) return;   /*r72*/
if (len) *len = 0; if (format) *format = 0;   
}
GL(glProgramBinary, void, GLuint pr, GLenum format, const void *binary, GLsizei len) {
(void)format; (void)binary; if (SP_CHECK(pr, 1)) gl_error(len < 0 ? GL_INVALID_VALUE : GL_INVALID_ENUM);   /*r72*/
}
GLB(glCreateShaderProgramv, GLuint,   /* r208 (02-2): compila/enlaza (GLB) en pila guest */ GLenum type, GLsizei count, const GLchar *const *strings) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(r132_bytes(count,sizeof *strings,65536)); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, strings, (size_t)r132_n0)) return 0; }
 strings = (__typeof__(strings))r132_s0.host;

GLuint sh = h_glCreateShader(type);
if (!sh) return 0;
h_glShaderSource(sh, count, strings, NULL);
h_glCompileShader(sh);
GLuint pr = h_glCreateProgram();
if (pr) {
    prog_of(pr)->separable = 1;
    h_glAttachShader(pr, sh);
    h_glLinkProgram(pr);
    h_glDetachShader(pr, sh);
}
h_glDeleteShader(sh);
return pr;
}
GL(glCreateQueries, void, GLenum target, GLsizei n, GLuint *ids) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(r132_bytes(n,sizeof *ids,1<<20)); if (r132_n0 < 0 || !r132_snap_outz(&r132_s0, ids, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 ids = (__typeof__(ids))r132_s0.host;

if (target != GL_TIMESTAMP && target != GL_SAMPLES_PASSED && target != GL_ANY_SAMPLES_PASSED && target != GL_ANY_SAMPLES_PASSED_CONSERVATIVE &&
    target != 0x88bf && target != 0x8c87 && target != 0x8c88 && (target < 0x82ec || target > 0x82f7)) { gl_error(GL_INVALID_ENUM); return; }   /*r73*/
if (!GEN_OK(n,ids)) return;
for (GLsizei i = 0; i < n; i++) {
    ids[i] = name_new(NAME_TAB(g_queries, g_nqueries, g_capqueries), sizeof(gl_query_t));
    if (ids[i]) g_queries[ids[i]]->target = target;
}
}
GL(glIsQuery, uint32_t, GLuint name) { gl_query_t *q = query_of(name); return q && q->target != 0; }
static void query_buffer_write(GLuint name, GLuint buffer, GLenum p, GLintptr off, int bytes) {
buf_t *b = buf_of(buffer);
if (!b || !b->created || !b->mb || off < 0 || off % bytes || (size_t)off > b->size || (size_t)bytes > b->size - (size_t)off) { gl_error(GL_INVALID_VALUE); return; }
uint64_t r; if (!query_result(name, p, &r)) return;
uint64_t v = bytes == 4 ? (r > UINT32_MAX ? UINT32_MAX : r) : r;
memcpy((uint8_t *)b->mb.contents + off, &v, (size_t)bytes);
}
GLB(glGetQueryBufferObjectiv, void, GLuint name, GLuint buffer, GLenum p, GLintptr off) { query_buffer_write(name, buffer, p, off, 4); }
GLB(glGetQueryBufferObjectuiv, void, GLuint name, GLuint buffer, GLenum p, GLintptr off) { query_buffer_write(name, buffer, p, off, 4); }
GLB(glGetQueryBufferObjecti64v, void, GLuint name, GLuint buffer, GLenum p, GLintptr off) { query_buffer_write(name, buffer, p, off, 8); }
GLB(glGetQueryBufferObjectui64v, void, GLuint name, GLuint buffer, GLenum p, GLintptr off) { query_buffer_write(name, buffer, p, off, 8); }
GL(glGetDoublev, void, GLenum p, GLdouble *v) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(get_count(p)*sizeof *v); if (r132_n0 < 0 || !r132_snap_outz(&r132_s0, v, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 v = (__typeof__(v))r132_s0.host;
 if (!OUT_OK(v)) return;   /*r72*/
GLfloat f[28] = {0}; h_glGetFloatv(p, f); int n = get_count(p); if (n > 28) n = 28; for (int k = 0; k < n; k++) v[k] = f[k];   /* r198 (02-2) */
}
GL(glGetInteger64v, void, GLenum p, int64_t *v) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(get_count(p)*sizeof *v); if (r132_n0 < 0 || !r132_snap_outz(&r132_s0, v, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 v = (__typeof__(v))r132_s0.host;
 if (!OUT_OK(v)) return;   /*r72*/
if (p == 0x8e28) { struct timespec ts; clock_gettime(CLOCK_MONOTONIC, &ts); *v = ts.tv_sec * 1000000000ll + ts.tv_nsec; return; }   
if (p == 0x9111) { *v = 10000000000ll; return; }
if (p == 0x8d6b) { *v = 0xffffffffll; return; }   /*r70*/
GLint iv[28] = {0}; h_glGetIntegerv(p, iv); int n = get_count(p); if (n > 28) n = 28; for (int k = 0; k < n; k++) v[k] = iv[k];   /* r198 (02-2) */
}
GL(glGetFloati_v, void, GLenum target, GLuint index, GLfloat *v) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)((target==GL_VIEWPORT?4:2)*sizeof *v); if (r132_n0 < 0 || !r132_snap_outz(&r132_s0, v, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 v = (__typeof__(v))r132_s0.host;
 if (!OUT_OK(v)) return;   /*r72*/
if (index) { gl_error(GL_INVALID_VALUE); return; }
if (target == GL_VIEWPORT) { for (int k = 0; k < 4; k++) v[k] = (GLfloat)S.vp[k]; return; }
if (target == 0x0b70) { v[0] = S.dnear; v[1] = S.dfar; return; }
gl_error(GL_INVALID_ENUM);
}
GL(glGetDoublei_v, void, GLenum target, GLuint index, GLdouble *v) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)((target==GL_VIEWPORT?4:2)*sizeof *v); if (r132_n0 < 0 || !r132_snap_outz(&r132_s0, v, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 v = (__typeof__(v))r132_s0.host;
 if (!OUT_OK(v)) return;   /*r72*/
GLfloat f[4] = {0}; h_glGetFloati_v(target, index, f); int n = target == GL_VIEWPORT ? 4 : 2; for (int k = 0; k < n; k++) v[k] = f[k];
}
GL(glGetInteger64i_v, void, GLenum target, GLuint index, int64_t *v) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)((target==GL_SCISSOR_BOX||target==GL_VIEWPORT||target==0x0c23?4:target==0x0b70?2:1)*sizeof *v); if (r132_n0 < 0 || !r132_snap_outz(&r132_s0, v, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }   /* r199 (02-5); r200 (02-3) */
 v = (__typeof__(v))r132_s0.host;
 if (!OUT_OK(v)) return;   /*r72*/
if ((target == 0x8a29 || target == 0x8a2a) && index < NUBO) { *v = target == 0x8a29 ? S.ubo[index].off : S.ubo[index].size; return; }
GLint iv[4] = {0}; h_glGetIntegeri_v(target, index, iv); int n = target == GL_SCISSOR_BOX || target == GL_VIEWPORT || target == 0x0c23 ? 4 : target == 0x0b70 ? 2 : 1; for (int k = 0; k < n; k++) v[k] = iv[k];   /* r70; r199 (02-5); r200 (02-3) */
}
GL(glGetPointerv, void, GLenum p, void **v) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *v); if (r132_n0 < 0 || !r132_snap_outz(&r132_s0, v, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 v = (__typeof__(v))r132_s0.host;
 if (!OUT_OK(v)) return;   /*r72*/
int i = p == 0x808e ? 0 : p == 0x808f ? 2 : p == 0x8090 ? 3 : p == 0x8092 ? 8 + F.client_unit : -1;
if (i < 0) { *v = (void *)(p == 0x8091 ? F.idx_ptr : p == 0x8093 ? F.edge_ptr : p == 0x8456 ? F.fog_ptr : p == 0x845d ? F.sec_ptr : NULL);
if (!*v && p != 0x8091 && p != 0x8093 && p != 0x8456 && p != 0x845d) gl_error(GL_INVALID_ENUM); return; }   /* r68 */
vao_t *o = cur_vao(); *v = (void *)(uintptr_t)(vb_of(o, i)->off + o->a[i].rel);
}
GL(glPixelStoref, void, GLenum p, GLfloat v) { if (!(v >= -2147483648.0f && v <= 2147483647.0f)) { gl_error(GL_INVALID_VALUE); return; } h_glPixelStorei(p, (GLint)v); }   /*r73*/
GLB(glGetNamedBufferSubData, void, GLuint name, GLintptr off, GLsizeiptr size, void *data) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(r132_bytes(size,1,1<<28)); if (r132_n0 < 0 || !r132_snap_outz(&r132_s0, data, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 data = (__typeof__(data))r132_s0.host;

buf_t *b = buf_of(name);
if (!b || !b->created || !b->mb) { gl_error(GL_INVALID_OPERATION); return; }
if (off < 0 || size < 0 || (size_t)off > b->size || (size_t)size > b->size - (size_t)off) { gl_error(GL_INVALID_VALUE); return; }
if (size && b->write_use > atomic_load(&g_done) && !buf_wait_gpu(b, __func__, 0, off, size)) return;
if (size && !data) { gl_error(GL_INVALID_VALUE); return; }   /*r72: memcpy a NULL*/
    if (size) memcpy(data, (const uint8_t *)b->mb.contents + off, (size_t)size);
}
GL(glGetNamedBufferPointerv, void, GLuint name, GLenum p, void **v) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *v); if (r132_n0 < 0 || !r132_snap_outz(&r132_s0, v, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 v = (__typeof__(v))r132_s0.host;

if (!OUT_OK(v)) return;   /*r72*/
buf_t *b = buf_of(name);
if (!b || !b->created) { gl_error(GL_INVALID_OPERATION); return; }
if (p != 0x88bd) { gl_error(GL_INVALID_ENUM); return; }
*v = b->mapped ? b->map_ptr : NULL;
}
GLB(glFramebufferTexture, void, GLenum target, GLenum att, GLuint t, GLint level) { fb_attach(target, att, 1, t, t ? level : 0, 0); }
GL(glMemoryBarrierByRegion, void, GLbitfield barriers) { if (barriers & ~0x342cu) gl_error(GL_INVALID_VALUE); }   /*r72: subconjunto por region*/   
GL(glClampColor, void, GLenum target, GLenum clamp) {
if (target != 0x891c || (clamp != 0x891a && clamp != 1 && clamp != 0)) { gl_error(GL_INVALID_ENUM); return; }
if (clamp != 0x891a) RED1("glClampColor(%#x): readback is not clamped", clamp);   
}
GL(glPolygonOffsetClamp, void, GLfloat factor, GLfloat units, GLfloat clamp) {   /*r70*/
h_glPolygonOffset(factor, units); S.pclamp = fin_f(clamp);   /*r72*/
}
GL(glSpecializeShader, void, GLuint sh, const GLchar *entry, GLuint n, const GLuint *idx, const GLuint *vals) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 if (!r132_snap_str(&r132_s0, entry, 4096)) { gl_error(GL_INVALID_VALUE); return; }
 entry = (__typeof__(entry))r132_s0.host;

if (!OUT_OK(entry) || (n && (!idx || !vals))) { gl_error(GL_INVALID_VALUE); return; }   /*r73*/
if (SP_CHECK(sh, 0)) { RED1("glSpecializeShader not implemented"); gl_error(GL_INVALID_OPERATION); }
}
#define GL_1D(name) RED1(#name ": 1D not implemented"); gl_error(GL_INVALID_OPERATION)
GL(glTexImage1D, void, GLenum t, GLint l, GLint f, GLsizei w, GLint b, GLenum fmt, GLenum ty, const void *p) { (void)t;(void)l;(void)f;(void)w;(void)b;(void)fmt;(void)ty;(void)p; GL_1D(glTexImage1D); }
GL(glTexSubImage1D, void, GLenum t, GLint l, GLint x, GLsizei w, GLenum fmt, GLenum ty, const void *p) { (void)t;(void)l;(void)x;(void)w;(void)fmt;(void)ty;(void)p; GL_1D(glTexSubImage1D); }
GL(glTexStorage1D, void, GLenum t, GLsizei l, GLenum f, GLsizei w) { (void)t;(void)l;(void)f;(void)w; GL_1D(glTexStorage1D); }
GL(glCompressedTexImage1D, void, GLenum t, GLint l, GLenum f, GLsizei w, GLint b, GLsizei s, const void *d) { (void)t;(void)l;(void)f;(void)w;(void)b;(void)s;(void)d; GL_1D(glCompressedTexImage1D); }
GL(glCompressedTexSubImage1D, void, GLenum t, GLint l, GLint x, GLsizei w, GLenum f, GLsizei s, const void *d) { (void)t;(void)l;(void)x;(void)w;(void)f;(void)s;(void)d; GL_1D(glCompressedTexSubImage1D); }
GL(glCopyTexSubImage1D, void, GLenum t, GLint l, GLint xo, GLint x, GLint y, GLsizei w) { (void)t;(void)l;(void)xo;(void)x;(void)y;(void)w; GL_1D(glCopyTexSubImage1D); }
GL(glCopyTexImage1D, void, GLenum t, GLint l, GLenum f, GLint x, GLint y, GLsizei w, GLint b) { (void)t;(void)l;(void)f;(void)x;(void)y;(void)w;(void)b; GL_1D(glCopyTexImage1D); }   /* r68 */
GL(glCompressedTextureImage1D, void, GLuint n, GLint l, GLenum f, GLsizei w, GLsizei s, const void *d) { (void)n;(void)l;(void)f;(void)w;(void)s;(void)d; GL_1D(glCompressedTextureImage1D); }
GL(glCompressedTextureSubImage1D, void, GLuint n, GLint l, GLint x, GLsizei w, GLenum f, GLsizei s, const void *d) { (void)n;(void)l;(void)x;(void)w;(void)f;(void)s;(void)d; GL_1D(glCompressedTextureSubImage1D); }
GL(glCopyTextureSubImage1D, void, GLuint n, GLint l, GLint xo, GLint x, GLint y, GLsizei w) { (void)n;(void)l;(void)xo;(void)x;(void)y;(void)w; GL_1D(glCopyTextureSubImage1D); }
GL(glTextureSubImage1D, void, GLuint n, GLint l, GLint x, GLsizei w, GLenum fmt, GLenum ty, const void *p) { (void)n;(void)l;(void)x;(void)w;(void)fmt;(void)ty;(void)p; GL_1D(glTextureSubImage1D); }
/* r67: core/anunciado a nulo (clases nuevas); delega o sirve exacto. */
static void buf_clear(buf_t *b, GLintptr off, GLsizeiptr size, GLenum ifmt, GLenum format, GLenum type, const void *data, const char *fn) {
if (!b || !b->mb) { gl_error_at(GL_INVALID_OPERATION, fn); return; }
if (off < 0 || size < 0 || (size_t)off > b->size || (size_t)size > b->size - (size_t)off) { gl_error_at(GL_INVALID_VALUE, fn); return; }
if (b->immutable && !b->dynamic_storage) { gl_error_at(GL_INVALID_OPERATION, fn); return; }
uint8_t one[16] = {0}; int tb;
if (format == GL_RED_INTEGER || format == GL_RG_INTEGER || format == GL_RGBA_INTEGER) {
tb = ifmt == 0x8231 || ifmt == 0x8232 ? 1 : ifmt == 0x8233 || ifmt == GL_R16UI || ifmt == 0x8237 || ifmt == 0x8238 ? 2
: ifmt == 0x8235 || ifmt == 0x8236 || ifmt == 0x8239 || ifmt == 0x823a || ifmt == 0x8d8e || ifmt == 0x8d7c ? 4
: ifmt == 0x823b || ifmt == GL_RG32UI || ifmt == 0x8d88 || ifmt == 0x8d76 ? 8 : ifmt == 0x8d82 || ifmt == GL_RGBA32UI ? 16 : 0;
int comps = format == GL_RED_INTEGER ? 1 : format == GL_RG_INTEGER ? 2 : 4;
int sb = type == GL_BYTE || type == GL_UNSIGNED_BYTE ? 1 : type == GL_SHORT || type == GL_UNSIGNED_SHORT ? 2 : type == GL_INT || type == GL_UNSIGNED_INT ? 4 : 0;
if (!tb || !sb || comps * sb != tb) { RED1("%s ifmt %#x format %#x type %#x not implemented", fn, ifmt, format, type); gl_error_at(GL_INVALID_OPERATION, fn); return; }
if (data) memcpy(one, data, (size_t)tb);
} else {
int cv, f = fmt_pick((GLint)ifmt, 0, 0, &cv);
if (f < 0 || g_fmt[f].kind == K_BLOCK) { RED1("%s ifmt %#x not implemented", fn, ifmt); gl_error_at(GL_INVALID_ENUM, fn); return; }
tb = g_fmt[f].bytes; GLenum e = convert_pixel(f, format, type, data, one, 1);
if (e) { gl_error_at(e, fn); return; }
}
if (off % tb || size % tb) { gl_error_at(GL_INVALID_VALUE, fn); return; }
if (!size) return;
if ((b->use > atomic_load(&g_done) || b->write_use > atomic_load(&g_done)) && !buf_wait_gpu(b, fn, 0, off, size)) return;
uint8_t *dst = (uint8_t *)b->mb.contents + off; memcpy(dst, one, (size_t)tb);
for (GLsizeiptr done = tb; done < size; done *= 2) memcpy(dst + done, dst, (size_t)(size - done < done ? size - done : done));
}
GLB(glClearBufferData, void, GLenum t, GLenum ifmt, GLenum fmt, GLenum ty, const void *d) { buf_t *b = bound_buf(t); buf_clear(b, 0, b ? (GLsizeiptr)b->size : 0, ifmt, fmt, ty, d, __func__); }
GLB(glClearBufferSubData, void, GLenum t, GLenum ifmt, GLintptr off, GLsizeiptr size, GLenum fmt, GLenum ty, const void *d) { buf_clear(bound_buf(t), off, size, ifmt, fmt, ty, d, __func__); }
GLB(glClearNamedBufferData, void, GLuint n, GLenum ifmt, GLenum fmt, GLenum ty, const void *d) { buf_t *b = buf_of(n); if (!b || !b->created) { gl_error(GL_INVALID_OPERATION); return; } buf_clear(b, 0, (GLsizeiptr)b->size, ifmt, fmt, ty, d, __func__); }
GLB(glClearNamedBufferSubData, void, GLuint n, GLenum ifmt, GLintptr off, GLsizeiptr size, GLenum fmt, GLenum ty, const void *d) { buf_t *b = buf_of(n); if (!b || !b->created) { gl_error(GL_INVALID_OPERATION); return; } buf_clear(b, off, size, ifmt, fmt, ty, d, __func__); }
GL(glIsShader, uint32_t, GLuint sh) { return shader_of(sh) != NULL; }
GL(glGetAttachedShaders, void, GLuint pr, GLsizei max, GLsizei *count, GLuint *out) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_snap_t r132_s1 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *count); if (r132_n0 < 0 || !r132_snap_outz(&r132_s0, count, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 { int64_t r132_n1 = (int64_t)(r132_bytes(max,sizeof *out,65536)); if (r132_n1 < 0 || !r132_snap_outz(&r132_s1, out, (size_t)r132_n1)) { gl_error(GL_INVALID_VALUE); return; } }
 count = (__typeof__(count))r132_s0.host;
 out = (__typeof__(out))r132_s1.host;

if (!SP_CHECK(pr, 1)) return;
if (max < 0 || (max && !out)) { gl_error(GL_INVALID_VALUE); return; }   /*r73*/
prog_t *p = prog_of(pr); GLuint all[3] = {p->vs, p->fs, p->other}; GLsizei n = 0;
for (int i = 0; i < 3; i++) if (all[i]) { if (out && n < max) out[n] = all[i]; n++; }
if (count) *count = out && n > max ? max : n;
}
GL(glGetGraphicsResetStatus, GLenum, void) { return atomic_load(&g_gl_gpu_lost) ? 0x8255 /* GL_UNKNOWN_CONTEXT_RESET */ : GL_NO_ERROR; }   /* r261 (03-1): con la GPU revocada (g_gl_gpu_lost, front avisado) seguia contestando NO_ERROR: el guest que sondea el reset nunca se enteraba. ES3.2-compat anunciado */
static int palette_ok(GLenum t, GLenum fmt, GLenum ty) {
if (t != GL_COLOR_TABLE || ty != GL_UNSIGNED_BYTE || (fmt != GL_RGBA && fmt != GL_RGB)) { RED1("color table %#x/%#x/%#x not implemented", t, fmt, ty); gl_error(GL_INVALID_ENUM); return 0; }
return 1;
}
GL(glColorSubTable, void, GLenum t, GLsizei start, GLsizei count, GLenum fmt, GLenum ty, const void *data) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(r132_bytes(count,fmt==GL_RGBA?4:3,256)); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, data, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 data = (__typeof__(data))r132_s0.host;

if (!palette_ok(t, fmt, ty)) return; if (!OUT_OK(data)) return;   /*r73*/
if (start < 0 || count < 0 || start > 256 || count > 256 - start) { gl_error(GL_INVALID_VALUE); return; }
const uint8_t *s = data; int comps = fmt == GL_RGBA ? 4 : 3;
for (GLsizei i = 0; i < count; i++) { const uint8_t *e = s + comps * i; S.palette[start + i] = e[0] | e[1] << 8 | e[2] << 16 | (uint32_t)(comps == 4 ? e[3] : 255) << 24; }
if (start + count > S.npalette) S.npalette = start + count;
}
GL(glGetColorTable, void, GLenum t, GLenum fmt, GLenum ty, void *data) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)((int64_t)S.npalette*(fmt==GL_RGBA?4:3)); if (r132_n0 < 0 || !r132_snap_outz(&r132_s0, data, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 data = (__typeof__(data))r132_s0.host;

if (!palette_ok(t, fmt, ty)) return; if (!OUT_OK(data)) return;   /*r73*/
uint8_t *s = data; int comps = fmt == GL_RGBA ? 4 : 3;
for (int i = 0; i < S.npalette; i++) for (int k = 0; k < comps; k++) s[comps * i + k] = (uint8_t)(S.palette[i] >> (8 * k));
}
#define CT_PARAM(name, T, one) GL(name, void, GLenum t, GLenum p, const T *v) { \
if (t != GL_COLOR_TABLE) { gl_error(GL_INVALID_ENUM); return; } if (!OUT_OK(v)) return; r132_snap_t r132_s __attribute__((cleanup(r132_snap_done))) = {0}; if (!r132_snap_in(&r132_s, v, sizeof *v)) { gl_error(GL_INVALID_VALUE); return; } v = (__typeof__(v))r132_s.host; \
if (p == 0x80d6 || p == 0x80d7) { if (*v != (p == 0x80d6 ? one : 0)) RED1("color table scale/bias not implemented"); } \
else gl_error(GL_INVALID_ENUM); }
CT_PARAM(glColorTableParameteriv, GLint, 1) CT_PARAM(glColorTableParameterfv, GLfloat, 1)
#define CT_GET(name, T) GL(name, void, GLenum t, GLenum p, T *v) { \
if (t != GL_COLOR_TABLE) { gl_error(GL_INVALID_ENUM); return; } if (!OUT_OK(v)) return; \
T r132_o; switch (p) { case 0x80d6: r132_o = 1; break; case 0x80d7: r132_o = 0; break; case 0x80d8: r132_o = GL_RGBA; break; \
case 0x80d9: r132_o = S.npalette; break; case 0x80da: case 0x80db: case 0x80dc: case 0x80dd: r132_o = 8; break; \
case 0x80df: r132_o = 0; break; default: gl_error(GL_INVALID_ENUM); return; } \
if (plat_mem_write((uint64_t)(uintptr_t)v, &r132_o, sizeof r132_o)) gl_error(GL_INVALID_VALUE); }
CT_GET(glGetColorTableParameteriv, GLint) CT_GET(glGetColorTableParameterfv, GLfloat)
GL(glCopyColorTable, void, GLenum t, GLenum ifmt, GLint x, GLint y, GLsizei w) { (void)t; (void)ifmt; (void)x; (void)y; (void)w; RED1("glCopyColorTable not implemented"); gl_error(GL_INVALID_OPERATION); }
GL(glCopyColorSubTable, void, GLenum t, GLsizei start, GLint x, GLint y, GLsizei w) { (void)t; (void)start; (void)x; (void)y; (void)w; RED1("glCopyColorSubTable not implemented"); gl_error(GL_INVALID_OPERATION); }
static void mt_set(GLenum u, int n, const double *v) {
if (u < GL_TEXTURE0 || u >= GL_TEXTURE0 + FF_UNITS) { gl_error(GL_INVALID_ENUM); return; }
va_set(8 + (u - GL_TEXTURE0), n, v, 0);
}
#define MT1(name, T) GL(name, void, GLenum u, T s) { double v[1] = {s}; mt_set(u, 1, v); }
#define MT2(name, T) GL(name, void, GLenum u, T s, T t) { double v[2] = {s, t}; mt_set(u, 2, v); }
#define MT3(name, T) GL(name, void, GLenum u, T s, T t, T r) { double v[3] = {s, t, r}; mt_set(u, 3, v); }
#define MT4(name, T) GL(name, void, GLenum u, T s, T t, T r, T q) { double v[4] = {s, t, r, q}; mt_set(u, 4, v); }
#define MTV(name, T, n) GL(name, void, GLenum u, const T *p) { if (!p) { gl_error(GL_INVALID_VALUE); return; } r132_snap_t r132_s __attribute__((cleanup(r132_snap_done))) = {0}; if (!r132_snap_in(&r132_s, p, (size_t)n*sizeof *p)) { gl_error(GL_INVALID_VALUE); return; } p = (__typeof__(p))r132_s.host;  double v[4]; for (int i = 0; i < n; i++) v[i] = p[i]; mt_set(u, n, v); }
MT1(glMultiTexCoord1s, int16_t) MT2(glMultiTexCoord2s, int16_t) MT3(glMultiTexCoord3s, int16_t) MT4(glMultiTexCoord4s, int16_t)
MT1(glMultiTexCoord1i, GLint) MT2(glMultiTexCoord2i, GLint) MT3(glMultiTexCoord3i, GLint) MT4(glMultiTexCoord4i, GLint)
MT1(glMultiTexCoord1f, GLfloat) MT2(glMultiTexCoord2f, GLfloat) MT3(glMultiTexCoord3f, GLfloat) MT4(glMultiTexCoord4f, GLfloat)
MT1(glMultiTexCoord1d, GLdouble) MT2(glMultiTexCoord2d, GLdouble) MT3(glMultiTexCoord3d, GLdouble) MT4(glMultiTexCoord4d, GLdouble)
MTV(glMultiTexCoord1sv, int16_t, 1) MTV(glMultiTexCoord2sv, int16_t, 2) MTV(glMultiTexCoord3sv, int16_t, 3) MTV(glMultiTexCoord4sv, int16_t, 4)
MTV(glMultiTexCoord1iv, GLint, 1) MTV(glMultiTexCoord2iv, GLint, 2) MTV(glMultiTexCoord3iv, GLint, 3) MTV(glMultiTexCoord4iv, GLint, 4)
MTV(glMultiTexCoord1fv, GLfloat, 1) MTV(glMultiTexCoord2fv, GLfloat, 2) MTV(glMultiTexCoord3fv, GLfloat, 3) MTV(glMultiTexCoord4fv, GLfloat, 4)
MTV(glMultiTexCoord1dv, GLdouble, 1) MTV(glMultiTexCoord2dv, GLdouble, 2) MTV(glMultiTexCoord3dv, GLdouble, 3) MTV(glMultiTexCoord4dv, GLdouble, 4)
static void m_transpose(float *o, const float *m) { for (int c = 0; c < 4; c++) for (int k = 0; k < 4; k++) o[c * 4 + k] = m[k * 4 + c]; }
GL(glLoadTransposeMatrixf, void, const GLfloat *m) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(16*sizeof *m); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, m, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 m = (__typeof__(m))r132_s0.host;
 float t[16]; m_transpose(t, m); h_glLoadMatrixf(t); }
GL(glMultTransposeMatrixf, void, const GLfloat *m) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(16*sizeof *m); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, m, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 m = (__typeof__(m))r132_s0.host;
 float t[16]; m_transpose(t, m); h_glMultMatrixf(t); }
GL(glLoadMatrixd, void, const GLdouble *m) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(16*sizeof *m); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, m, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 m = (__typeof__(m))r132_s0.host;
 float t[16]; for (int i = 0; i < 16; i++) t[i] = (float)m[i]; h_glLoadMatrixf(t); }
GL(glMultMatrixd, void, const GLdouble *m) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(16*sizeof *m); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, m, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 m = (__typeof__(m))r132_s0.host;
 float t[16]; for (int i = 0; i < 16; i++) t[i] = (float)m[i]; h_glMultMatrixf(t); }
GL(glLoadTransposeMatrixd, void, const GLdouble *m) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(16*sizeof *m); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, m, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 m = (__typeof__(m))r132_s0.host;
 float t[16], u[16]; for (int i = 0; i < 16; i++) t[i] = (float)m[i]; m_transpose(u, t); h_glLoadMatrixf(u); }
GL(glMultTransposeMatrixd, void, const GLdouble *m) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(16*sizeof *m); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, m, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 m = (__typeof__(m))r132_s0.host;
 float t[16], u[16]; for (int i = 0; i < 16; i++) t[i] = (float)m[i]; m_transpose(u, t); h_glMultMatrixf(u); }
GL(glRotated, void, GLdouble a, GLdouble x, GLdouble y, GLdouble z) {
    /* r251 (03-2): el cast a float perdia el angulo y el eje
     * antes de normalizar: 360000000.5 grados quedaba en
     * 360000000 (sin la fraccion que si gira) y un eje de
     * 1e300 o 1e-300 pasaba a inf o a cero y no rotaba.
     * Reducir el angulo y escalar el eje en double; la
     * direccion y el resto modulo 360 si caben en float. */
    if (!fin_d(a) || !fin_d(x) || !fin_d(y) || !fin_d(z)) return;
    double m = fmax(fabs(x), fmax(fabs(y), fabs(z)));
    if (m == 0) return;
    h_glRotatef((GLfloat)fmod(a, 360.0), (GLfloat)(x / m), (GLfloat)(y / m), (GLfloat)(z / m));
}
GL(glTranslated, void, GLdouble x, GLdouble y, GLdouble z) { h_glTranslatef((GLfloat)x, (GLfloat)y, (GLfloat)z); }
GL(glScaled, void, GLdouble x, GLdouble y, GLdouble z) { h_glScalef((GLfloat)x, (GLfloat)y, (GLfloat)z); }
GL(glVertexAttribLPointer, void, GLuint i, GLint size, GLenum type, GLsizei stride, const void *ptr) {
if (type != GL_DOUBLE) { gl_error(GL_INVALID_ENUM); return; }
if (size < 1 || size > 4) { gl_error(GL_INVALID_VALUE); return; }
RED1("glVertexAttribLPointer: Metal reads no double vertex attribute");
va_pointer(i, size, type, 0, stride, ptr);
}
GL(glGetVertexAttribdv, void, GLuint i, GLenum p, GLdouble *v) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)((p==0x8626?4:1)*sizeof *v); if (r132_n0 < 0 || !r132_snap_outz(&r132_s0, v, (size_t)r132_n0)) { gl_error(GL_INVALID_VALUE); return; } }
 v = (__typeof__(v))r132_s0.host;
 h_glGetVertexAttribLdv(i, p, v); }
// ---------- EGL ----------
#define EGL_TRUE 1
#define EGL_FALSE 0
static struct { int init; int surface; uint32_t w, h; } g_egl;
static __thread EGLint t_egl_error = 0x3000;
static __thread EGLenum t_egl_api;
/* r204 (02-4): el display se ignoraba en toda la capa EGL y
 * eglTerminate no desinicializaba: un display inventado o usar la
 * capa sin eglInitialize (o tras terminar) funcionaba como si
 * nada, contra EGL 1.5 (BAD_DISPLAY). Destruir recursos y
 * desvincular el contexto siguen valiendo tras terminar. */
static int egl_dpy_ok(EGLDisplay d, int need_init) {
    if (d != (EGLDisplay)&g_egl || (need_init && !g_egl.init)) {
        t_egl_error = 0x3008;   // BAD_DISPLAY
        return 0;
    }
    return 1;
}
static uint64_t g_frames;
// Every 300 frames: draws, passes, uploads; every 1800: memory (the process footprint, Metal's allocations, the GL objects alive), as the NVN layer's memory report
static void frame_end(void) {
    static uint64_t pd, pp, pu, pb, pc;
    uint64_t f = ++g_frames, dr = g_n_draw, pa = g_n_pass, up = g_n_up, bl = g_n_blit, cb = g_n_cb;
    uint64_t sp = g_sk_prog, sq = g_sk_pass, sa = g_sk_attr, so = g_sk_pso;
    static uint64_t pd2, pq, pa2, po;
    if (f <= 3 || f % 300 == 0) {
        GLOG("frame %llu: draws %llu, passes %llu, uploads %llu (%llu by blit), command buffers %llu (since the last record, %llu frames); pipelines so far %llu",
             (unsigned long long)f, (unsigned long long)(dr - pd), (unsigned long long)(pa - pp), (unsigned long long)(up - pu), (unsigned long long)(bl - pb),
             (unsigned long long)(cb - pc), (unsigned long long)(f <= 3 ? 1 : 300), (unsigned long long)g_n_pso);
        pd = dr; pp = pa; pu = up; pb = bl; pc = cb;
        if (sp || sq || sa || so) { GLOG("frame %llu: dropped draws since the last record: %llu no program, %llu no pass, %llu no attribute buffer, %llu no pipeline",
             (unsigned long long)f, (unsigned long long)(sp - pd2), (unsigned long long)(sq - pq), (unsigned long long)(sa - pa2), (unsigned long long)(so - po));
            pd2 = sp; pq = sq; pa2 = sa; po = so; }
    }
    if (f % 1800 == 0) {
        task_vm_info_data_t vi; mach_msg_type_number_t n = TASK_VM_INFO_COUNT;
        uint64_t foot = task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&vi, &n) == KERN_SUCCESS ? vi.phys_footprint : 0;
        uint32_t nt = 0, nb = 0; uint64_t bb = 0;
        for (uint32_t i = 1; i < g_ntexs; i++) nt += g_texs[i] && g_texs[i]->tex != nil;
        for (uint32_t i = 1; i < g_nbufs; i++) if (g_bufs[i] && g_bufs[i]->mb) { nb++; bb += g_bufs[i]->mb.length; }
        GLOG("memory at frame %llu: footprint %.0f MB, Metal allocated %.0f MB; %u textures, %u buffers (%.0f MB), %d transient blocks",
             (unsigned long long)f, foot / 1048576.0, g_dev.currentAllocatedSize / 1048576.0, nt, nb, bb / 1048576.0, g_narena);
    }
    dm_guest_frame_tick();
}
EGL(eglGetDisplay, EGLDisplay, void *native) { (void)native; dev_init(); return (EGLDisplay)&g_egl; }
EGL(eglInitialize, EGLBoolean, EGLDisplay d, EGLint *major, EGLint *minor) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_snap_t r132_s1 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *major); if (r132_n0 < 0 || !r132_snap_outz(&r132_s0, major, (size_t)r132_n0)) return EGL_FALSE; }
 { int64_t r132_n1 = (int64_t)(sizeof *minor); if (r132_n1 < 0 || !r132_snap_outz(&r132_s1, minor, (size_t)r132_n1)) return EGL_FALSE; }
 major = (__typeof__(major))r132_s0.host;
 minor = (__typeof__(minor))r132_s1.host;
 if (!egl_dpy_ok(d, 0)) return EGL_FALSE; dev_init(); g_egl.init = 1; if (major) *major = 1; if (minor) *minor = 5; return EGL_TRUE; }
static void egl_terminate_resources(void);   /* r218 (02-1): definida con los contextos/superficies, abajo */
EGL(eglTerminate, EGLBoolean, EGLDisplay d) { if (!egl_dpy_ok(d, 1)) return EGL_FALSE; g_egl.init = 0; g_egl.surface = 0; egl_terminate_resources(); return EGL_TRUE; }
enum { EGL_OPENGL_ES_API = 0x30a0, EGL_OPENGL_API = 0x30a2, EGL_RENDERABLE_TYPE = 0x3040,
       EGL_GL_BIT = 0x8, EGL_ES_BITS = 0x45 };
static void *const gl_config = (EGLConfig)(uintptr_t)1, *const es_config = (EGLConfig)(uintptr_t)2;
static int egl_cfg_ok(EGLConfig c) { return c == gl_config || c == es_config; }   /*r73; r204 (02-9): NULL tambien pasaba y crear contexto/superficie sin config funcionaba, contra BAD_CONFIG*/
EGL(eglBindAPI, EGLBoolean, EGLenum api) {
    if (api == 0) return EGL_TRUE;   // SDL can rebind before choosing its API
    if (api != EGL_OPENGL_API && api != EGL_OPENGL_ES_API) { t_egl_error = 0x300c; return EGL_FALSE; }
    t_egl_api = api;
    return EGL_TRUE;
}
// Both client APIs use the same colour and depth/stencil formats. Keep the
// requested API with the config for loaders that do not call eglBindAPI.
EGL(eglChooseConfig, EGLBoolean, EGLDisplay d, const EGLint *attr, EGLConfig *cfg, EGLint n, EGLint *num) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_snap_t r132_s1 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_snap_t r132_s2 __attribute__((cleanup(r132_snap_done))) = {0};
 if (!r132_snap_attr(&r132_s0, attr, 64)) return EGL_FALSE;
 { int64_t r132_n1 = (int64_t)(r132_bytes(n,sizeof *cfg,65536)); if (r132_n1 < 0 || !r132_snap_outz(&r132_s1, cfg, (size_t)r132_n1)) return EGL_FALSE; }
 { int64_t r132_n2 = (int64_t)(sizeof *num); if (r132_n2 < 0 || !r132_snap_outz(&r132_s2, num, (size_t)r132_n2)) return EGL_FALSE; }
 attr = (__typeof__(attr))r132_s0.host;
 cfg = (__typeof__(cfg))r132_s1.host;
 num = (__typeof__(num))r132_s2.host;

    if (!egl_dpy_ok(d, 1)) return EGL_FALSE;
    if (!num || n < 0) { t_egl_error = 0x300c; return EGL_FALSE; }   /*r72: num NULL/n<0*/
    /* r204 (02-2/02-3): solo se leia RENDERABLE_TYPE; un atributo
     * desconocido se ignoraba en silencio (BAD_ATTRIBUTE en EGL) y
     * los criterios de casado tampoco se miraban: pedir SAMPLES=4,
     * RED_SIZE=16 o SURFACE_TYPE=PIXMAP devolvia la config de
     * siempre como si casara. Se valida la lista y se casa contra
     * las dos configs reales (8888/24/8, sin muestras, ventana y
     * pbuffer); sin casado, num=0 y TRUE, como manda EGL. */
    EGLint renderable = 0, conformant = 0, config_id = 0;
    int casa = 1;
    for (int i = 0; attr && i < 128 && attr[i] != 0x3038; i += 2) {
        EGLint a = attr[i], v = attr[i + 1];
        if (v == -1 && a != 0x3035 && a != 0x3036 && a != 0x3037)
            continue;   // DONT_CARE
        switch (a) {
            case 0x3020: if (v > 32) casa = 0; break;          // BUFFER_SIZE (minimo)
            case 0x3021: case 0x3022: case 0x3023: case 0x3024:
                if (v > WIN_COLOR_BITS) casa = 0; break;       // ALPHA/BLUE/GREEN/RED_SIZE
            case 0x3025: if (v > WIN_DEPTH_BITS) casa = 0; break;
            case 0x3026: if (v > WIN_STENCIL_BITS) casa = 0; break;
            case 0x3027: if (v != 0x3038) casa = 0; break;     // CONFIG_CAVEAT: NONE
            case 0x3028: config_id = v; if (v != 1 && v != 2) casa = 0; break; // CONFIG_ID
            case 0x3029: if (v != 0) casa = 0; break;          // LEVEL
            case 0x302a: case 0x302b: if (v > 16384) casa = 0; break;  // MAX_PBUFFER_WIDTH/HEIGHT
            case 0x302c: if (v > 16384 * 16384) casa = 0; break;       // MAX_PBUFFER_PIXELS
            case 0x302d: if (v) casa = 0; break;               // NATIVE_RENDERABLE: no
            case 0x302e: case 0x302f: if (v) casa = 0; break;  // NATIVE_VISUAL_ID/TYPE
            case 0x3031: case 0x3032: if (v > 0) casa = 0; break;  // SAMPLES/SAMPLE_BUFFERS
            case 0x3033: if (v & ~0x5) casa = 0; break;        // SURFACE_TYPE: PBUFFER|WINDOW
            case 0x3034: if (v != 0x3038) casa = 0; break;     // TRANSPARENT_TYPE: NONE
            case 0x3035: case 0x3036: case 0x3037: break;      // TRANSPARENT_RED/GREEN/BLUE
            case 0x3039: case 0x303a: if (v) casa = 0; break;  // BIND_TO_TEXTURE_RGB/RGBA: no
            case 0x303b: if (v > 0) casa = 0; break;           // MIN_SWAP_INTERVAL
            case 0x303c: if (v < 4) casa = 0; break;           // MAX_SWAP_INTERVAL
            case 0x303d: case 0x303e: if (v > 0) casa = 0; break;  // LUMINANCE/ALPHA_MASK_SIZE
            case 0x303f: if (v != 0x308e) casa = 0; break;     // COLOR_BUFFER_TYPE: RGB
            case EGL_RENDERABLE_TYPE: renderable = v; break;
            case 0x3041: break;                                // MATCH_NATIVE_PIXMAP
            case 0x3042: conformant = v; break;                // CONFORMANT
            default: t_egl_error = 0x3004; return EGL_FALSE;    // BAD_ATTRIBUTE
        }
        if ((a >= 0x3020 && a <= 0x3026) || a == 0x3031 || a == 0x3032 ||
            a == 0x303d || a == 0x303e) {
            if (v < 0) { t_egl_error = 0x300c; return EGL_FALSE; }
        }
    }
    EGLConfig chosen = es_config;
    if ((renderable & EGL_GL_BIT) || (!(renderable & EGL_ES_BITS) && t_egl_api != EGL_OPENGL_ES_API)) chosen = gl_config;
    if (config_id) chosen = config_id == 1 ? gl_config : es_config;
    if (renderable & ~(chosen == es_config ? EGL_ES_BITS : EGL_GL_BIT)) casa = 0;
    if (conformant & ~(chosen == es_config ? EGL_ES_BITS : EGL_GL_BIT)) casa = 0;
    if (!casa) { *num = 0; return EGL_TRUE; }
    if (cfg && n > 0) cfg[0] = chosen;
    *num = 1;
    return EGL_TRUE;
}
// Both configurations (desktop GL and OpenGL ES) per EGL 1.5 §3.4.1.
EGL(eglGetConfigs, EGLBoolean, EGLDisplay d, EGLConfig *cfg, EGLint n, EGLint *num) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_snap_t r132_s1 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(r132_bytes(n,sizeof *cfg,65536)); if (r132_n0 < 0 || !r132_snap_outz(&r132_s0, cfg, (size_t)r132_n0)) return EGL_FALSE; }
 { int64_t r132_n1 = (int64_t)(sizeof *num); if (r132_n1 < 0 || !r132_snap_outz(&r132_s1, num, (size_t)r132_n1)) return EGL_FALSE; }
 cfg = (__typeof__(cfg))r132_s0.host;
 num = (__typeof__(num))r132_s1.host;

    if (!egl_dpy_ok(d, 1)) return EGL_FALSE;
    if (!num || n < 0) { t_egl_error = 0x300c; return EGL_FALSE; }   /*r72: n<0 devolvia TRUE/0*/
    const EGLConfig all[] = {gl_config, es_config};
    if (!cfg) { *num = 2; return EGL_TRUE; }
    EGLint count = n > 2 ? 2 : n;
    for (EGLint i = 0; i < count; i++) cfg[i] = all[i];
    *num = count;
    return EGL_TRUE;
}
// The one configuration's attributes (SDL reads them back after eglChooseConfig): what eglChooseConfig says it is
EGL(eglGetConfigAttrib, EGLBoolean, EGLDisplay d, EGLConfig cfg, EGLint attr, EGLint *v) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *v); if (r132_n0 < 0 || !r132_snap_outz(&r132_s0, v, (size_t)r132_n0)) return EGL_FALSE; }
 v = (__typeof__(v))r132_s0.host;

    if (!egl_dpy_ok(d, 1)) return EGL_FALSE;
    if (!v || (cfg != gl_config && cfg != es_config)) { t_egl_error = !v ? 0x300c : 0x3005; return EGL_FALSE; }   /*r72: v NULL/config inventada*/
    switch (attr) {
        case 0x3020: *v = 4 * WIN_COLOR_BITS; break;   // BUFFER_SIZE
        case 0x3021: case 0x3022: case 0x3023: case 0x3024: *v = WIN_COLOR_BITS; break;   // ALPHA / BLUE / GREEN / RED_SIZE
        case 0x3025: *v = WIN_DEPTH_BITS; break;   // DEPTH_SIZE
        case 0x3026: *v = WIN_STENCIL_BITS; break;   // STENCIL_SIZE
        case 0x3028: *v = cfg == es_config ? 2 : 1; break;   // CONFIG_ID
        case 0x3031: case 0x3032: *v = 0; break;   // SAMPLES, SAMPLE_BUFFERS
        case 0x302e: *v = 0; break;   // NATIVE_VISUAL_ID
        case 0x3033: *v = 0x5; break;   // SURFACE_TYPE: PBUFFER | WINDOW
        case EGL_RENDERABLE_TYPE: case 0x3042: *v = cfg == es_config ? EGL_ES_BITS : EGL_GL_BIT; break;
        case 0x3027: *v = 0x3038; break;   // CONFIG_CAVEAT: NONE
        /* r204 (02-1): el resto de atributos estandar de config
         * caia a BAD_ATTRIBUTE como si no existiera; SDL y los
         * loaders los leen tras eglChooseConfig. Valores de las
         * dos configs reales, los mismos que casa eglChooseConfig. */
        case 0x3029: *v = 0; break;        // LEVEL
        case 0x302a: case 0x302b: *v = 16384; break;   // MAX_PBUFFER_WIDTH/HEIGHT
        case 0x302c: *v = 16384 * 16384; break;        // MAX_PBUFFER_PIXELS
        case 0x302d: *v = 0; break;        // NATIVE_RENDERABLE
        case 0x302f: *v = 0; break;        // NATIVE_VISUAL_TYPE
        case 0x3034: *v = 0x3038; break;   // TRANSPARENT_TYPE: NONE
        case 0x3035: case 0x3036: case 0x3037: *v = 0; break;  // TRANSPARENT_RED/GREEN/BLUE
        case 0x3039: case 0x303a: *v = 0; break;       // BIND_TO_TEXTURE_RGB/RGBA
        case 0x303b: *v = 0; break;        // MIN_SWAP_INTERVAL
        case 0x303c: *v = 4; break;        // MAX_SWAP_INTERVAL (el clamp de eglSwapInterval)
        case 0x303d: case 0x303e: *v = 0; break;       // LUMINANCE_SIZE, ALPHA_MASK_SIZE
        case 0x303f: *v = 0x308e; break;   // COLOR_BUFFER_TYPE: RGB
        default: RED1("eglGetConfigAttrib(%#x) not implemented", attr); t_egl_error = 0x3004; return EGL_FALSE;   /*r72: TRUE/0 en vez de BAD_ATTRIBUTE*/
    }
    return EGL_TRUE;
}
EGL(eglQueryString, const char *, EGLDisplay d, EGLint name) {
    if (d && !egl_dpy_ok(d, 0)) return NULL;   /* r204 (02-4); sin display, CLIENT_APIS/VERSION/EXTENSIONS valen */
    switch (name) { case 0x3053: return "NVIDIA"; case 0x3054: return "1.5"; case 0x3055: return "EGL_KHR_create_context"; case 0x308d: return "OpenGL OpenGL_ES"; }   // VENDOR, VERSION, EXTENSIONS, CLIENT_APIS
    t_egl_error = 0x300c; return NULL;   /*r72: nombre invalido sin error*/
}
EGL(eglGetError, EGLint, void) { EGLint e = t_egl_error; t_egl_error = 0x3000; return e; }
EGL(eglQueryAPI, EGLenum, void) { return t_egl_api ? t_egl_api : EGL_OPENGL_ES_API; }
EGL(eglWaitNative, EGLBoolean, EGLint engine) { if (engine != 0x305b) { t_egl_error = 0x300c; return EGL_FALSE; } return EGL_TRUE; }   /*r72: solo CORE_NATIVE_ENGINE*/
EGL(eglWaitGL, EGLBoolean, void) { h_glFinish(); return EGL_TRUE; }   /* r68: antes no esperaba */
// Context-local container names and bindings. Textures, renderbuffers,
// buffers, programs, samplers and syncs live in the share group.
#define GL_LOCAL_TABLES(X) \
    X(g_fbs) X(g_nfbs) X(g_capfbs) X(g_fbs_live) X(g_fbs_nfree) X(g_fbs_capfree) X(g_fbs_free) \
    X(g_vaos) X(g_nvaos) X(g_capvaos) X(g_vaos_live) X(g_vaos_nfree) X(g_vaos_capfree) X(g_vaos_free) \
    X(g_queries) X(g_nqueries) X(g_capqueries) X(g_queries_live) X(g_queries_nfree) X(g_queries_capfree) X(g_queries_free)
#define GL_SHARED_TABLES(X) \
    X(g_texs) X(g_ntexs) X(g_captexs) X(g_texs_live) X(g_texs_nfree) X(g_texs_capfree) X(g_texs_free) \
    X(g_bufs) X(g_nbufs) X(g_capbufs) X(g_bufs_live) X(g_bufs_nfree) X(g_bufs_capfree) X(g_bufs_free) \
    X(g_sos) X(g_nsos) X(g_capsos) X(g_sos_live) X(g_sos_nfree) X(g_sos_capfree) X(g_sos_free) \
    X(g_rbs) X(g_nrbs) X(g_caprbs) X(g_rbs_live) X(g_rbs_nfree) X(g_rbs_capfree) X(g_rbs_free) \
    X(g_sps) X(g_nsps) X(g_capsps) X(g_sps_live) X(g_sps_nfree) X(g_sps_capfree) X(g_sps_free) X(g_syncs)
#define GL_FIELD(name) __typeof__(name) name;
enum { EGL_SURF_WINDOW = 1, EGL_SURF_PBUFFER = 2 };
typedef struct egl_surface {
    EGLSurface handle;
    int kind, destroyed;
    EGLint config_id;
    uint32_t w, h;
    struct egl_surface *next;
} egl_surface;
typedef struct {
    GL_SHARED_TABLES(GL_FIELD)
    unsigned users;
} gl_share;
typedef struct gl_context {
    GL_LOCAL_TABLES(GL_FIELD)
    gl_state state;
    __typeof__(F) fixed;
    vao_t vao0;
    gl_query_t *active_query[3];
    /* r229 (02-5): pilas y pares por contexto (debug/attrib/client,
     * inmediato y lista en grabacion) eran globales: un push en un
     * contexto lo popeaba otro y el getter del segundo leia la
     * profundidad del primero; grabar en uno seguia en el otro. */
    int dbg_depth, attrib_depth, client_depth;
    float *im; int im_n, im_cap, im_mode, list_rec, list_exec;
    GLenum error;
    int use_fixed, profile, sized, destroyed;
    EGLint config_id, major, minor;   /* r204 (02-5): lo pedido al crear, para eglQueryContext */
    const gl_es_version *es;
    EGLContext handle;
    egl_surface *draw, *read;
    pthread_t owner;
    gl_share *share;
    struct gl_context *next;
} gl_context;
#undef GL_FIELD

static gl_share g_default_share;
static gl_context g_default_context = {
    .state = GL_STATE_DEFAULT, .profile = 1, .share = &g_default_share, .im_mode = -1,   /* r229 (02-5) */
};
static gl_context *g_contexts, *g_loaded_context = &g_default_context;
static egl_surface *g_surfaces;
static __thread struct { EGLDisplay dpy; gl_context *ctx; EGLSurface draw, read; } t_cur;
static pthread_mutex_t g_gl_mu = PTHREAD_MUTEX_INITIALIZER;
static __thread unsigned t_gl_depth;
static __thread void *t_gl_pool;   /* r81: pool por llamada GL exterior (ver gl_enter) */
void *objc_autoreleasePoolPush(void); void objc_autoreleasePoolPop(void *);
static pthread_key_t g_cur_key;
static pthread_once_t g_cur_once = PTHREAD_ONCE_INIT;
static int g_cur_key_ok;
static int program_current(GLuint name) {
    if (S.prog == name) return 1;
    for (gl_context *c = g_contexts; c; c = c->next)
        if (c != g_loaded_context && c->share == g_loaded_context->share && c->state.prog == name) return 1;
    return 0;
}

static void context_flush_impl(void) __attribute__((used));
BIGSTUB(context_flush_impl);
static void context_flush_impl(void) {
    if (g_pend_clear.bits) clears_flush();
    dm_gfx_enter(); cb_commit(); dm_gfx_leave();
}
static void context_flush(void) {
    // Even a state-only GL call can switch contexts with work still pending.
    if (g_pend_clear.bits || g_cb) ((void (*)(void))(const void *)context_flush_impl_bs)();
}
static void context_activate(gl_context *next) {
    gl_context *old = g_loaded_context;
    if (old == next) return;
    context_flush();
    old->state = S; S = next->state;
    old->fixed = F; F = next->fixed;
    old->vao0 = g_vao0; g_vao0 = next->vao0;
    old->error = g_gl_error; g_gl_error = next->error;
    memcpy(old->active_query, g_active_query, sizeof g_active_query);
    memcpy(g_active_query, next->active_query, sizeof g_active_query);
    old->dbg_depth = g_dbg_depth; g_dbg_depth = next->dbg_depth;   /* r229 (02-5) */
    old->attrib_depth = g_attrib_depth; g_attrib_depth = next->attrib_depth;
    old->client_depth = g_client_depth; g_client_depth = next->client_depth;
    old->im = g_im; g_im = next->im; old->im_n = g_im_n; g_im_n = next->im_n;
    old->im_cap = g_im_cap; g_im_cap = next->im_cap; old->im_mode = g_im_mode; g_im_mode = next->im_mode;
    old->list_rec = g_list_rec; g_list_rec = next->list_rec; old->list_exec = g_list_exec; g_list_exec = next->list_exec;
#define GL_SWAP_LOCAL(name) old->name = name; name = next->name;
    GL_LOCAL_TABLES(GL_SWAP_LOCAL)
#undef GL_SWAP_LOCAL
    if (old->share != next->share) {
#define GL_SWAP_SHARED(name) old->share->name = name; name = next->share->name;
        GL_SHARED_TABLES(GL_SWAP_SHARED)
#undef GL_SWAP_SHARED
    }
    g_ctx_fixed = next->use_fixed;
    g_ctx_profile = next->profile;
    g_ctx_es = next->es;
    g_loaded_context = next;
}
static void gl_enter(void) {
    if (t_gl_depth++ != 0) return;
    /* r81: el hilo guest no tiene runloop que drene pools; sin pool por llamada los
       temporales autoreleased de Metal/ObjC se acumulaban toda la sesión */
    t_gl_pool = objc_autoreleasePoolPush();
    pthread_mutex_lock(&g_gl_mu);
    context_activate(t_cur.ctx ? t_cur.ctx : &g_default_context);
}
static void gl_leave(void) {
    if (--t_gl_depth == 0) { pthread_mutex_unlock(&g_gl_mu); objc_autoreleasePoolPop(t_gl_pool); t_gl_pool = NULL; }
}
// A client wait may depend on another context submitting work. It has
// already taken a snapshot of the event and value it needs.
static void gl_wait_begin(void) {
    if (t_gl_depth == 1) pthread_mutex_unlock(&g_gl_mu);
}
static void gl_wait_end(void) {
    if (t_gl_depth != 1) return;
    pthread_mutex_lock(&g_gl_mu);
    context_activate(t_cur.ctx ? t_cur.ctx : &g_default_context);
}
static gl_context *context_find(EGLContext handle) {
    for (gl_context *c = g_contexts; c; c = c->next)
        if (c->handle == handle && !c->destroyed) return c;
    return NULL;
}
static egl_surface *surface_find(EGLSurface handle) {
    for (egl_surface *s = g_surfaces; s; s = s->next)
        if (s->handle == handle && !s->destroyed) return s;
    return NULL;
}
static egl_surface *surface_new(int kind, EGLConfig cfg, uint32_t w, uint32_t h) {
    /* r43: crear superficies/contextos en bucle acumulaba la lista sin tope (y context_find/surface_find la barren) */
    int live = 0; for (egl_surface *p = g_surfaces; p && live < 1024; p = p->next) live++;
    if (live >= 1024) { RED1("1024 live EGL surfaces: no more"); return NULL; }
    static uintptr_t next_surface = 3;
    egl_surface *s = zalloc(sizeof *s);
    s->handle = (EGLSurface)next_surface++;
    s->kind = kind;
    s->config_id = cfg == es_config ? 2 : 1;
    s->w = w; s->h = h;
    s->next = g_surfaces; g_surfaces = s;
    return s;
}
static int surface_in_use(const egl_surface *s) {
    for (gl_context *c = g_contexts; c; c = c->next)
        if (c->owner && (c->draw == s || c->read == s)) return 1;
    return 0;
}
static void surface_free_if_unused(egl_surface *s) {
    if (!s || !s->destroyed || surface_in_use(s)) return;
    egl_surface **link = &g_surfaces;
    while (*link && *link != s) link = &(*link)->next;
    if (*link == s) *link = s->next;
    free(s);
}
static void context_free(gl_context *c) {
    gl_context *keep = g_loaded_context == c ? &g_default_context : g_loaded_context;
    context_activate(c);
    free(g_im); g_im = NULL; g_im_n = g_im_cap = 0; g_im_mode = -1; g_list_rec = 0;   /* r229 (02-5): el buffer inmediato es del contexto que muere */
    h_glUseProgram(0);
    state_release_objects(&S);
    vao_release_buffers(&g_vao0);
    for (uint32_t i = 1; i < g_nfbs; i++) if (g_fbs[i]) { fb_release_attachments(g_fbs[i]); free(g_fbs[i]); }
    for (uint32_t i = 1; i < g_nvaos; i++) if (g_vaos[i]) { vao_release_buffers(g_vaos[i]); free(g_vaos[i]); }
    for (uint32_t i = 1; i < g_nqueries; i++) if (g_queries[i]) query_free(g_queries[i]);
    /* r232 (02-1): una query activa borrada con glDeleteQueries
     * ya no esta en g_queries (solo la recuerda g_active_query,
     * con deleted=1 esperando glEndQuery): si el contexto muere
     * sin EndQuery, el bloque y su array passes se fugaban. Las
     * activas no borradas ya salieron por la tabla; limpiar los
     * tres huecos para que la copia del contexto muerto no
     * guarde punteros liberados. */
    for (int i = 0; i < 3; i++) {
        if (g_active_query[i] && g_active_query[i]->deleted) query_free(g_active_query[i]);
        g_active_query[i] = NULL;
    }
    free(g_fbs); free(g_vaos); free(g_queries);
    free(g_fbs_free); free(g_vaos_free); free(g_queries_free);   /* r43: free-lists y contadores viajan con la tabla */
    g_fbs = NULL; g_vaos = NULL; g_queries = NULL;
    g_fbs_free = NULL; g_vaos_free = NULL; g_queries_free = NULL;
    g_nfbs = g_capfbs = g_fbs_live = g_fbs_nfree = g_fbs_capfree = 0;
    g_nvaos = g_capvaos = g_vaos_live = g_vaos_nfree = g_vaos_capfree = 0;
    g_nqueries = g_capqueries = g_queries_live = g_queries_nfree = g_queries_capfree = 0;
    gl_share *share = c->share;
    int last = --share->users == 0;
    if (last) {
        for (GLuint i = 1; i < g_nsps; i++) if (prog_of(i)) prog_free(i);
        for (GLuint i = 1; i < g_nsps; i++) if (shader_of(i)) shader_free(i);
        for (GLuint i = 1; i < g_ntexs; i++) h_glDeleteTextures(1, &i);
        for (GLuint i = 1; i < g_nrbs; i++) h_glDeleteRenderbuffers(1, &i);
        for (GLuint i = 1; i < g_nbufs; i++) h_glDeleteBuffers(1, &i);
        for (GLuint i = 1; i < g_nsos; i++) h_glDeleteSamplers(1, &i);
        free(g_sps); free(g_texs); free(g_rbs); free(g_bufs); free(g_sos);
        free(g_sps_free); free(g_texs_free); free(g_rbs_free); free(g_bufs_free); free(g_sos_free);
        g_sps = NULL; g_texs = NULL; g_rbs = NULL; g_bufs = NULL; g_sos = NULL;
        g_sps_free = NULL; g_texs_free = NULL; g_rbs_free = NULL; g_bufs_free = NULL; g_sos_free = NULL;
        g_nsps = g_capsps = g_sps_live = g_sps_nfree = g_sps_capfree = 0;
        g_ntexs = g_captexs = g_texs_live = g_texs_nfree = g_texs_capfree = 0;
        g_nrbs = g_caprbs = g_rbs_live = g_rbs_nfree = g_rbs_capfree = 0;
        g_nbufs = g_capbufs = g_bufs_live = g_bufs_nfree = g_bufs_capfree = 0;
        g_nsos = g_capsos = g_sos_live = g_sos_nfree = g_sos_capfree = 0;
        if (g_syncs) {
            CFSetApplyFunction(g_syncs, sync_free, NULL);
            CFRelease(g_syncs);
            g_syncs = NULL;
        }
    }
    context_activate(keep);
    gl_context **link = &g_contexts;
    while (*link != c) link = &(*link)->next;
    *link = c->next;
    if (last) free(share);
    free(c);
}
static void context_release(gl_context *c) {
    if (!c) return;
    egl_surface *old_draw = c->draw, *old_read = c->read;
    c->owner = NULL;
    c->draw = c->read = NULL;
    if (g_loaded_context == c) context_flush();
    surface_free_if_unused(old_draw);
    if (old_read != old_draw) surface_free_if_unused(old_read);
    if (c->destroyed) context_free(c);
}
static void cur_release(void *binding) {
    pthread_mutex_lock(&g_gl_mu);
    context_release(binding);
    pthread_mutex_unlock(&g_gl_mu);
}
static void cur_key_init(void) { g_cur_key_ok = pthread_key_create(&g_cur_key, cur_release) == 0; }
/* r218 (02-1): eglTerminate solo bajaba g_egl.init: los contextos
 * y superficies seguían vivos y, tras re-inicializar el display,
 * el guest podía volver a vincular un contexto de la sesión
 * anterior con todo su estado GL (EGL 1.5: terminate marca los
 * recursos para borrarlos; el corriente sigue hasta desvincular).
 * Como eglDestroyContext/Surface en bloque: marcados destroyed,
 * los sin dueño se liberan ya y los corrientes al desvincular
 * (context_release/surface_free_if_unused ya lo hacen). */
static void egl_terminate_resources(void) {
    for (gl_context *c = g_contexts; c; c = c->next) c->destroyed = 1;
    for (;;) {
        gl_context *dead = NULL;
        for (gl_context *c = g_contexts; c; c = c->next) if (!c->owner) { dead = c; break; }
        if (!dead) break;
        context_free(dead);   /* sale de g_contexts */
    }
    for (egl_surface *s = g_surfaces; s; s = s->next) s->destroyed = 1;
    for (egl_surface *s = g_surfaces; s;) {
        egl_surface *next = s->next;
        surface_free_if_unused(s);   /* puede salir de g_surfaces */
        s = next;
    }
}
EGL(eglDestroyContext, EGLBoolean, EGLDisplay d, EGLContext handle) {
    if (!egl_dpy_ok(d, 0)) return EGL_FALSE;   /* r204 (02-4) */
    gl_context *c = context_find(handle);
    if (!c) { t_egl_error = 0x3006; return EGL_FALSE; }
    c->destroyed = 1;
    if (!c->owner) context_free(c);
    return EGL_TRUE;
}
EGL(eglCreatePbufferSurface, EGLSurface, EGLDisplay d, EGLConfig cfg, const EGLint *attr) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 if (!r132_snap_attr(&r132_s0, attr, 32)) return 0;
 attr = (__typeof__(attr))r132_s0.host;

    if (!egl_dpy_ok(d, 1)) return NULL;
    if (!egl_cfg_ok(cfg)) { t_egl_error = 0x3005; return NULL; }   /*r73*/
    EGLint w = 0, h = 0;
    for (int i = 0; attr && i < 64 && attr[i] != 0x3038; i += 2) {
        /* r204 (02-7): los valores no se miraban: un TEXTURE_FORMAT
         * o un colorspace inventado se aceptaba y la superficie
         * salia como si lo pedido existiera. Enum invalido,
         * BAD_ATTRIBUTE; valido no servido, el RED de abajo. */
        EGLint a = attr[i], v = attr[i + 1];
        if (a == 0x3057) w = v;        // EGL_WIDTH
        else if (a == 0x3056) h = v;   // EGL_HEIGHT
        else if (a == 0x3058 || a == 0x3082) { if (v != 0 && v != 1) { t_egl_error = 0x300c; return NULL; } }   // LARGEST_PBUFFER, MIPMAP_TEXTURE
        else if (a == 0x3080) { if (v != 0x305c && v != 0x305d && v != 0x305e) { t_egl_error = 0x300c; return NULL; } }   // TEXTURE_FORMAT
        else if (a == 0x3087 || a == 0x309d) { if (v != 0x3089 && v != 0x308a) { t_egl_error = 0x300c; return NULL; } }   // VG/GL_COLORSPACE
        else if (a == 0x3088) { if (v != 0x308b && v != 0x308c) { t_egl_error = 0x300c; return NULL; } }   // VG_ALPHA_FORMAT
        else if (a != 0x3081) { t_egl_error = 0x3004; return NULL; }   /*r73; TEXTURE_TARGET: solo se dice en el RED*/
    }
    if (w < 0 || h < 0 || w > 16384 || h > 16384) { t_egl_error = 0x300c; return NULL; }   /*r73*/
    RED1("eglCreatePbufferSurface: drawing into it is not implemented");
    egl_surface *s = surface_new(EGL_SURF_PBUFFER, cfg, (uint32_t)w, (uint32_t)h);
    if (!s) { t_egl_error = 0x3003; return NULL; }   // BAD_ALLOC
    return s->handle;
}
EGL(eglCreateContext, EGLContext, EGLDisplay d, EGLConfig cfg, EGLContext share, const EGLint *attr) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 if (!r132_snap_attr(&r132_s0, attr, 16)) return 0;
 attr = (__typeof__(attr))r132_s0.host;

    if (!egl_dpy_ok(d, 1)) return NULL;
    if (!egl_cfg_ok(cfg)) { t_egl_error = 0x3005; return NULL; }   /*r73*/
    int major = 1, minor = 0, profile = 1, flags = 0;
    for (int i = 0; attr && i < 32 && attr[i] != 0x3038; i += 2) {
        if (attr[i] == 0x3098) major = attr[i + 1];
        else if (attr[i] == 0x30fb) minor = attr[i + 1];
        else if (attr[i] == 0x30fc) flags = attr[i + 1];
        else if (attr[i] == 0x30fd) profile = attr[i + 1];
        else if (attr[i] != 0x31bd && attr[i] != 0x31b2 && attr[i] != 0x31b3) { t_egl_error = 0x3004; return NULL; }   /*r73*/
    }
    /* r204 (02-6): profile 0 o 3 (ninguno o los dos) pasaba, y
     * los valores de reset-notification/no-error/robust no se
     * miraban: contexto creado como si lo pedido valiera. */
    if ((profile != 1 && profile != 2) || (flags & ~7)) { t_egl_error = 0x3004; return NULL; }   /*r73*/
    for (int i = 0; attr && i < 32 && attr[i] != 0x3038; i += 2) {
        if (attr[i] == 0x31bd && attr[i + 1] != 0x31be && attr[i + 1] != 0x31bf) { t_egl_error = 0x3004; return NULL; }
        if ((attr[i] == 0x31b2 || attr[i] == 0x31b3) && attr[i + 1] != 0 && attr[i + 1] != 1) { t_egl_error = 0x3004; return NULL; }
    }
    // 3.1 removed fixed function. A forward-compatible 3.0 context also omits it; profile selection starts at 3.2.
    int compat = (major > 3 || (major == 3 && minor >= 2)) && profile == 2;
    gl_context *parent = share ? context_find(share) : NULL;
    if (share && !parent) { t_egl_error = 0x3006; return NULL; }
    int use_es = t_egl_api ? t_egl_api == EGL_OPENGL_ES_API : cfg ? cfg == es_config : parent && parent->es;
    if (!use_es && (major < 1 || major > 4 || minor < 0 || minor > (major == 4 ? 6 : major == 3 ? 3 : major == 2 ? 1 : 5))) { t_egl_error = 0x3009; return NULL; }   /*r73*/
    if (parent && !!parent->es != use_es) { t_egl_error = 0x3009; return NULL; }
    const gl_es_version *es = NULL;
    if (use_es) {
        for (unsigned i = 0; i < sizeof g_es_versions / sizeof *g_es_versions; i++)
            if (g_es_versions[i].major == major && g_es_versions[i].minor == minor) { es = &g_es_versions[i]; break; }
        if (!es) { t_egl_error = 0x3009; return NULL; }
    }
    int live = 0; for (gl_context *p = g_contexts; p && live < 1024; p = p->next) live++;
    if (live >= 1024) { t_egl_error = 0x3003; return NULL; }   // BAD_ALLOC, r43 como las superficies
    gl_context *c = zalloc(sizeof *c); c->im_mode = -1;   /* r229 (02-5): zalloc lo dejaba en modo 0 (GL_POINTS) */
    c->share = parent ? parent->share : zalloc(sizeof *c->share);
    c->share->users++;
    c->state = (gl_state)GL_STATE_DEFAULT;
    c->es = es;
    c->config_id = cfg == es_config ? 2 : 1; c->major = major; c->minor = minor;   /* r204 (02-5) */
    c->use_fixed = es ? major == 1 : major < 3 || (major == 3 && minor == 0 && !(flags & 2)) || compat;
    c->profile = c->use_fixed ? 2 : 1;
    // Initialize the compatibility matrices and current values in the new context.
    if (c->use_fixed) ff_init(&c->fixed);
    static uintptr_t next_handle = 2;
    c->handle = (EGLContext)next_handle++;
    c->next = g_contexts; g_contexts = c;
    GLOG("EGL context: OpenGL%s %d.%d%s%s", es ? " ES" : "", major, minor, c->use_fixed ? " (with fixed function)" : "", parent ? ", shared" : "");
    return c->handle;
}
EGL(eglCreateWindowSurface, EGLSurface, EGLDisplay d, EGLConfig cfg, void *win, const EGLint *attr) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 if (!r132_snap_attr(&r132_s0, attr, 32)) return 0;
 attr = (__typeof__(attr))r132_s0.host;

    (void)win;
    if (!egl_dpy_ok(d, 1)) return NULL;
    if (!egl_cfg_ok(cfg)) { t_egl_error = 0x3005; return NULL; }   /*r73*/
    for (int i = 0; attr && i < 64 && attr[i] != 0x3038; i += 2) {
        /* r204 (02-7): valores sin mirar, como en el pbuffer; lo
         * valido no servido (single buffer, swap preservado,
         * resolve box, sRGB) se dice en RED y eglQuerySurface
         * sigue diciendo lo real, no lo pedido. */
        EGLint a = attr[i], v = attr[i + 1];
        int ok = (a == 0x3086 && (v == 0x3084 || v == 0x3085)) ||
                 ((a == 0x3087 || a == 0x309d) && (v == 0x3089 || v == 0x308a)) ||
                 (a == 0x3088 && (v == 0x308b || v == 0x308c)) ||
                 (a == 0x3093 && (v == 0x3094 || v == 0x3095)) ||
                 (a == 0x3099 && (v == 0x309a || v == 0x309b));
        if (!ok) { t_egl_error = a == 0x3086 || a == 0x3087 || a == 0x3088 || a == 0x3093 || a == 0x3099 || a == 0x309d ? 0x300c : 0x3004; return NULL; }   /*r73*/
        if ((a == 0x3086 && v != 0x3084) || (a == 0x3093 && v != 0x3095) ||
            (a == 0x3099 && v != 0x309a) || ((a == 0x3087 || a == 0x309d) && v != 0x308a) ||
            (a == 0x3088 && v != 0x308b))
            RED1("eglCreateWindowSurface attribute %#x=%#x not implemented; the surface reports what it is", a, v);
    }
    dev_init();
    int w, h; dm_vi_layer_size(&w, &h); if (w <= 0 || h <= 0) { w = 1280; h = 720; }
    if (P.open) pass_end();
    if (g_win.made && (g_win.w != (uint32_t)w || g_win.h != (uint32_t)h)) g_win.made = 0;
    if (!g_win.made) win_make(w, h);
    g_egl.surface = 1;
    egl_surface *s = surface_new(EGL_SURF_WINDOW, cfg, (uint32_t)w, (uint32_t)h);
    if (!s) { t_egl_error = 0x3003; return NULL; }   // BAD_ALLOC
    return s->handle;
}
// Query tracked EGL surface attributes (EGL 1.5 §3.5.6): window dimensions follow g_win, pbuffers report their own.
EGL(eglQuerySurface, EGLBoolean, EGLDisplay d, EGLSurface handle, EGLint attr, EGLint *v) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *v); if (r132_n0 < 0 || !r132_snap_outz(&r132_s0, v, (size_t)r132_n0)) return EGL_FALSE; }
 v = (__typeof__(v))r132_s0.host;

    if (!egl_dpy_ok(d, 1)) return EGL_FALSE;
    egl_surface *s = surface_find(handle);
    if (!s) { t_egl_error = 0x300d; return EGL_FALSE; }   // BAD_SURFACE
    if (!v) { t_egl_error = 0x300c; return EGL_FALSE; }   // BAD_PARAMETER
    uint32_t w = s->kind == EGL_SURF_WINDOW && g_win.made ? g_win.w : s->w;
    uint32_t h = s->kind == EGL_SURF_WINDOW && g_win.made ? g_win.h : s->h;
    switch (attr) {
        case 0x3057: *v = (EGLint)w; return EGL_TRUE;   // WIDTH
        case 0x3056: *v = (EGLint)h; return EGL_TRUE;   // HEIGHT
        case 0x3028: *v = s->config_id; return EGL_TRUE;   // CONFIG_ID
        case 0x3086: *v = 0x3084; return EGL_TRUE;   // RENDER_BUFFER: BACK_BUFFER
        case 0x3093: *v = 0x3095; return EGL_TRUE;   // SWAP_BEHAVIOR: BUFFER_DESTROYED
        case 0x3099: *v = 0x309a; return EGL_TRUE;   // MULTISAMPLE_RESOLVE: DEFAULT
        case 0x3090: case 0x3091: case 0x3092: *v = -1; return EGL_TRUE;   // HORIZONTAL/VERTICAL_RESOLUTION, PIXEL_ASPECT_RATIO: UNKNOWN
        case 0x3058: *v = EGL_FALSE; return EGL_TRUE;   /*r73: en ventana devolvia TRUE sin escribir *v*/
        case 0x3080: case 0x3081: *v = 0x305c; return EGL_TRUE;   // TEXTURE_FORMAT, TEXTURE_TARGET: NO_TEXTURE
        case 0x3082: *v = EGL_FALSE; return EGL_TRUE;   // MIPMAP_TEXTURE
        case 0x3083: *v = 0; return EGL_TRUE;   // MIPMAP_LEVEL
        case 0x3087: case 0x309d: *v = 0x308a; return EGL_TRUE;   // VG_COLORSPACE, GL_COLORSPACE: LINEAR
        case 0x3088: *v = 0x308b; return EGL_TRUE;   // VG_ALPHA_FORMAT: NONPRE
        default:
            RED1("eglQuerySurface(%#x) not implemented", attr);
            t_egl_error = 0x3004;   // BAD_ATTRIBUTE
            return EGL_FALSE;
    }
}
EGL(eglDestroySurface, EGLBoolean, EGLDisplay d, EGLSurface handle) {
    if (!egl_dpy_ok(d, 0)) return EGL_FALSE;   /* r204 (02-4) */
    egl_surface *s = surface_find(handle);
    if (!s) { t_egl_error = 0x300d; return EGL_FALSE; }   // BAD_SURFACE
    s->destroyed = 1;
    surface_free_if_unused(s);
    return EGL_TRUE;
}
EGL(eglMakeCurrent, EGLBoolean, EGLDisplay d, EGLSurface dr, EGLSurface rd, EGLContext handle) {
    /* r204 (02-4): desvincular (sin contexto) vale tras terminar;
     * vincular exige display inicializado. */
    if (!egl_dpy_ok(d, handle != NULL)) return EGL_FALSE;
    pthread_once(&g_cur_once, cur_key_init);
    if (!g_cur_key_ok) { t_egl_error = 0x3003; return EGL_FALSE; }   // BAD_ALLOC
    gl_context *c = handle ? context_find(handle) : NULL;
    if (handle && !c) { t_egl_error = 0x3006; return EGL_FALSE; }    // BAD_CONTEXT
    if (!c && (dr || rd)) { t_egl_error = 0x3009; return EGL_FALSE; }   // BAD_MATCH
    egl_surface *draw = dr ? surface_find(dr) : NULL;
    egl_surface *read = rd ? surface_find(rd) : NULL;
    if ((dr && !draw) || (rd && !read)) { t_egl_error = 0x300d; return EGL_FALSE; }   // BAD_SURFACE
    if (c && !!draw != !!read) { t_egl_error = 0x3009; return EGL_FALSE; }   // BAD_MATCH
    /* r204 (02-9): contexto y superficie de configs distintas (GL
     * con superficie ES o al reves, draw y read de distinta
     * config) se vinculaban igual; EGL manda BAD_MATCH. */
    if (c && draw && c->config_id && draw->config_id != c->config_id) { t_egl_error = 0x3009; return EGL_FALSE; }
    if (draw && read && draw->config_id != read->config_id) { t_egl_error = 0x3009; return EGL_FALSE; }
    if (c && c->owner && c != t_cur.ctx) { t_egl_error = 0x3002; return EGL_FALSE; }   // BAD_ACCESS
    if (c && (draw || read)) {
        for (gl_context *other = g_contexts; other; other = other->next) {
            if (!other->owner || other == c || other == t_cur.ctx) continue;
            if ((draw && (draw == other->draw || draw == other->read)) ||
                (read && (read == other->draw || read == other->read))) {
                t_egl_error = 0x3002; return EGL_FALSE;
            }
        }
    }
    if (pthread_setspecific(g_cur_key, c)) { t_egl_error = 0x3003; return EGL_FALSE; }
    egl_surface *old_draw = NULL, *old_read = NULL;
    if (t_cur.ctx != c) context_release(t_cur.ctx);
    else if (c) { old_draw = c->draw; old_read = c->read; }
    t_cur.ctx = c;
    t_cur.dpy = c ? d : NULL; t_cur.draw = c ? dr : NULL; t_cur.read = c ? rd : NULL;
    context_activate(c ? c : &g_default_context);
    if (c) {
        c->owner = pthread_self();
        c->draw = draw; c->read = read;
        if (draw && !c->sized && (draw->kind == EGL_SURF_PBUFFER || g_win.made)) {
            c->sized = 1;
            S.vp[2] = S.sc[2] = (GLint)(draw->kind == EGL_SURF_WINDOW ? g_win.w : draw->w);
            S.vp[3] = S.sc[3] = (GLint)(draw->kind == EGL_SURF_WINDOW ? g_win.h : draw->h);
        }
    }
    surface_free_if_unused(old_draw);
    if (old_read != old_draw) surface_free_if_unused(old_read);
    return EGL_TRUE;
}
EGL(eglReleaseThread, EGLBoolean, void) { if (t_cur.ctx) h_eglMakeCurrent((EGLDisplay)&g_egl, NULL, NULL, NULL);   /* r204 (02-4): NULL ya no es display valido */ t_egl_api = 0; t_egl_error = 0x3000; return EGL_TRUE; }
EGL(eglGetCurrentContext, EGLContext, void) { return t_cur.ctx ? t_cur.ctx->handle : NULL; }
EGL(eglGetCurrentDisplay, EGLDisplay, void) { return t_cur.dpy; }
EGL(eglGetCurrentSurface, EGLSurface, EGLint which) { if (which != 0x3059 && which != 0x305a) t_egl_error = 0x300c; return which == 0x3059 ? t_cur.draw : which == 0x305a ? t_cur.read : NULL; }   /*r72*/   // DRAW, READ
EGL(eglSwapInterval, EGLBoolean, EGLDisplay d, EGLint n) { if (!egl_dpy_ok(d, 1)) return EGL_FALSE; if (!t_cur.ctx) { t_egl_error = 0x3006; return EGL_FALSE; } n = n < 0 ? 0 : n > 4 ? 4 : n; if (n != S.swap_interval) { GLOG("swap interval %d", n); S.swap_interval = n; } return EGL_TRUE; }   /*r73*/
// DM_GL_RENDERPROGS=<job file> (the NSP script's shader capture, dm/gfx/tools/idtech4_programs.py): id Tech 4's BFG renderer converts a render program to GLSL only when it first uses
// it, so a capture run that only plays the game gets the ones it drew with. The job names the renderer's own FindVertexShader / FindFragmentShader (this, name) in main, the slot
// of its manager, and every render program of the game's containers; each is called once per program at the first swap after the game has compiled shaders of its own (its
// manager compiles its built-in programs while the renderer starts, before the first frame), at that frame boundary on the thread that renders, and the game converts and
// compiles them all as it would on first use: the capture gets its own text. The calls come back into this layer (glCreateShader …), which a big-stack entry takes on the host
// stack it already runs on
static void renderprogs_job(void) {
    static int done; char path_buf[4096];
    const char *path = gl_env_path("DM_GL_RENDERPROGS", path_buf, sizeof path_buf);   /* r142 (03-9): vacio/espacios consumia el job (done=1) sin abrir nada */
    if (done || !path || !g_compiles) return;
    done = 1;
    const module_t *m = NULL; for (int i = 0; i < g_nmod; i++) if (!strcmp(g_mod[i].name, "main")) m = &g_mod[i];
    /* r199 (03-4): fopen sobre un FIFO plantado colgaba el swap, el
     * sscanf %llx de un valor enorme era UB y aceptaba basura tras
     * los numeros, una linea de mas de 511 se ejecutaba en trozos
     * (el resto como otro programa) y no habia cota de lineas que
     * llaman al juego. Solo regular sin bloquear, hex acotado
     * exacto, filas enteras y tope total del job. */
    int jfd = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC);
    struct stat jst; FILE *f = jfd >= 0 && !fstat(jfd, &jst) && S_ISREG(jst.st_mode) ? fdopen(jfd, "r") : NULL;
    if (!f && jfd >= 0) close(jfd);
    char line[512]; unsigned long long fv = 0, ff = 0, slot = 0;
    int head_ok = 0;
    if (f && pn_bounded_row(f, line, sizeof line, NULL, &head_ok) == 1 && !head_ok) {
        const char *q = line; head_ok = !strncmp(q, "renderprogs ", 12); q += 12;
        unsigned long long *dst[3] = {&fv, &ff, &slot};
        for (int i = 0; head_ok && i < 3; i++) {
            if (i) { if (*q != ' ') { head_ok = 0; break; } q++; }
            if (!*q || *q == ' ') { head_ok = 0; break; }
            unsigned long long v = 0;
            for (; *q; q++) {
                int d = *q >= '0' && *q <= '9' ? *q - '0' : *q >= 'a' && *q <= 'f' ? *q - 'a' + 10 : *q >= 'A' && *q <= 'F' ? *q - 'A' + 10 : -1;
                if (d < 0) break;
                if (v > (~0ull - (unsigned)d) / 16) { head_ok = 0; break; }
                v = v * 16 + (unsigned)d;
            }
            *dst[i] = v;
        }
        while (*q == ' ' || *q == '\t' || *q == '\r' || *q == '\n') q++;
        if (*q) head_ok = 0;
    } else head_ok = 0;
    /* r138 (03-8): solo slot se acotaba (y slot+8 envolvia con un
     * slot enorme); fv/ff se llamaban a base+offset sin mirar si
     * caian en el codigo de main. Los tres dentro, fv/ff alineados
     * a instruccion, y la ruta ya no se ecoa en el log. */
    if (!m || !f || !head_ok ||
        fv >= m->text_end || ff >= m->text_end || (fv & 3) || (ff & 3) || slot > m->size || m->size - slot < 8) {
        GLOG("[RED] DM_GL_RENDERPROGS: no job (main %s)", m ? "found" : "missing"); if (f) fclose(f); return;
    }
    void *mgr = *(void **)(m->base + slot);
    /* r200 (03-10): manager aun nulo en el primer swap: el job se
     * consumia (done=1) y el log decia «converted 0» como un job
     * vacio, sin rojo. Se dice; el job no se reintenta, como antes. */
    if (!mgr) { GLOG("[RED] DM_GL_RENDERPROGS: the program manager slot is still null; the job was not run"); fclose(f); return; }
    int (*find_v)(void *, const char *) = (int (*)(void *, const char *))(void *)(m->base + fv), (*find_f)(void *, const char *) = (int (*)(void *, const char *))(void *)(m->base + ff);
    int nv = 0, nf = 0;
    size_t job_total = 0;
    while (mgr) {
        size_t got = 0; int row_bad = 0;
        int rc = pn_bounded_row(f, line, sizeof line, &got, &row_bad);
        if (rc <= 0) { if (rc < 0) GLOG("[RED] DM_GL_RENDERPROGS: read error; the rest was not run"); break; }
        if (got > (16u << 20) || job_total > (16u << 20) - got) { GLOG("[RED] DM_GL_RENDERPROGS: job over %d bytes, the rest was not run", 16 << 20); break; }
        job_total += got;
        if (row_bad) { GLOG("[RED] DM_GL_RENDERPROGS: line over %zu bytes or with an embedded NUL dropped", sizeof line); continue; }
        line[strcspn(line, "\r\n")] = 0;
        if (!strncmp(line, "v ", 2)) { find_v(mgr, line + 2); nv++; } else if (!strncmp(line, "f ", 2)) { find_f(mgr, line + 2); nf++; }
    }
    fclose(f);
    GLOG("render programs: the game converted %d vertex and %d fragment programs (DM_GL_RENDERPROGS, manager %p)", nv, nf, mgr);
}
static uint64_t g_next_swap;   // pacing without the display link: the earliest time of the next swap
EGL(eglSwapBuffers, EGLBoolean, EGLDisplay d, EGLSurface s) {
    if (!egl_dpy_ok(d, 1)) return EGL_FALSE;
    egl_surface *surf = surface_find(s);
    if (!surf) { t_egl_error = 0x300d; return EGL_FALSE; }   /*r73*/
    if (!t_cur.ctx) { t_egl_error = 0x3006; return EGL_FALSE; }   /*r73*/
    /* r204 (02-8): swap de un pbuffer o de una ventana que no es
     * la superficie draw vigente presentaba la ventana del juego
     * igual (frame adelantado y pacing consumido). Pbuffer: no
     * hay nada que presentar. Ventana ajena: BAD_SURFACE. */
    if (surf->kind == EGL_SURF_PBUFFER) return EGL_TRUE;
    if (s != t_cur.draw) { t_egl_error = 0x300d; return EGL_FALSE; }
    dm_gfx_enter();
    @autoreleasepool {
        if (!g_win.made) { int w, h; dm_vi_layer_size(&w, &h); win_make(w > 0 ? w : 1280, h > 0 ? h : 720); }
        if (g_pend_clear.bits) clears_flush();
        uint64_t v = cb_commit();
        int si = S.swap_interval;   /* r179 (02-4): swap_interval leido en la cota y dos veces al pacer, por swap */
        int vs = si < 1 ? 1 : si > 4 ? 4 : si;
        int k = g_win.cur;
        g_win.ticket[k] = mtl_present_ext(g_win.serial[k], vs / 60.0, (__bridge void *)g_ev, v, NULL, 1);   // bottom row first
        /* r239 (02-4): ticket 0 (sin capa, serial 0 tras un
         * win_make sin memoria, present rechazado) se tragaba:
         * swap «correcto», cur rotaba y frame_end contaba un
         * fotograma que nunca llego, sin rastro en el log (el
         * present VK si lo dice y restaura held). El contenido
         * ya se commiteo y rotar es la semantica del swap, asi
         * que no se devuelve error al guest: se dice una vez. */
        if (!g_win.ticket[k]) RED1("eglSwapBuffers present ticket 0 (window made %d, serial %llu): frame dropped", g_win.made, (unsigned long long)g_win.serial[k]);
        g_win.cur = (k + 1) % NWIN;
        if (g_win.ticket[g_win.cur]) mtl_present_wait(g_win.ticket[g_win.cur]);   // its previous present has been shown, so drawing into it again is safe
        // Paced by the display link when it runs, as the Vulkan layer's acquire: the swap interval in vsyncs
        uint64_t period = 1000000000ull * vs / 60, now = now_ns();
        if (si > 0 && mtl_link_active() && mtl_link_wait_tick(vs, 2 * period)) g_next_swap = now_ns() + period;   /* r179 (02-4) */
        else if (si > 0) {
            if (g_next_swap > now) { uint64_t w = g_next_swap - now; struct timespec ts = {(time_t)(w / 1000000000ull), (long)(w % 1000000000ull)}; while (nanosleep(&ts, &ts) && errno == EINTR) {} }   /* r201 (03-8): una senal acortaba el pacing y el swap salia antes de su slot */
            now = now_ns(); g_next_swap = g_next_swap && now < g_next_swap + period ? g_next_swap + period : now + period;
        }
    }
    dm_gfx_leave();
    frame_end();
    renderprogs_job();
    return EGL_TRUE;
}
/* r67: EGL 1.5 anunciado (1.5 en eglQueryString) sin sync/platform/image. */
EGL(eglCreateSync, void *, EGLDisplay d, EGLenum type, const EGLint *attr) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 if (!r132_snap_attr(&r132_s0, attr, 1)) return NULL;
 attr = (__typeof__(attr))r132_s0.host;

if (!egl_dpy_ok(d, 1)) return NULL;
if (attr && attr[0] != 0x3038) { t_egl_error = 0x3004; return NULL; }   /*r72: fence sin atributos*/
if (type != 0x30f9) { t_egl_error = 0x3004; return NULL; }   // solo EGL_SYNC_FENCE
if (g_pend_clear.bits) clears_flush();
if (g_q) cb_get();
void *sy = sync_new(g_serial, 0);
if (!sy) t_egl_error = 0x3003;
return sy;
}
EGL(eglDestroySync, EGLBoolean, EGLDisplay d, void *sy) {
if (!egl_dpy_ok(d, 0)) return EGL_FALSE;
if (!sync_live(sy)) { t_egl_error = 0x300c; return EGL_FALSE; }
h_glDeleteSync(sy); return EGL_TRUE;
}
EGL(eglClientWaitSync, EGLint, EGLDisplay d, void *sy, EGLint flags, uint64_t timeout) {
if (!egl_dpy_ok(d, 1)) return EGL_FALSE;
if (flags & ~1) { t_egl_error = 0x300c; return EGL_FALSE; }   /*r72: solo SYNC_FLUSH_COMMANDS_BIT*/
if (!sync_live(sy)) { t_egl_error = 0x300c; return EGL_FALSE; }
GLenum r = h_glClientWaitSync(sy, (flags & 1) ? GL_SYNC_FLUSH_COMMANDS_BIT : 0, timeout);
/* r264 (03-2): WAIT_FAILED caia en CONDITION_SATISFIED. */
if (r == 0x911d) { t_egl_error = 0x3003; return EGL_FALSE; }
return r == GL_TIMEOUT_EXPIRED ? 0x30f5 : 0x30f6;   // TIMEOUT_EXPIRED / CONDITION_SATISFIED
}
EGL(eglWaitSync, EGLBoolean, EGLDisplay d, void *sy, EGLint flags) {
if (!egl_dpy_ok(d, 1)) return EGL_FALSE;
if (flags) { t_egl_error = 0x300c; return EGL_FALSE; }   /*r72*/
if (!sync_live(sy)) { t_egl_error = 0x300c; return EGL_FALSE; }
h_glWaitSync(sy, 0, UINT64_MAX);
/* r264 (03-2): sin evento NVN nada quedo ordenado y aun asi
 * salia EGL_TRUE; el error GL ya quedo registrado arriba. */
{ const sync_t *s = sy; if (s->from_nvn && s->serial && !mtl_nvn_event()) { t_egl_error = 0x3003; return EGL_FALSE; } }
return EGL_TRUE;
}
EGL(eglGetSyncAttrib, EGLBoolean, EGLDisplay d, void *sy, EGLint attr, EGLint *v) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *v); if (r132_n0 < 0 || !r132_snap_outz(&r132_s0, v, (size_t)r132_n0)) return EGL_FALSE; }
 v = (__typeof__(v))r132_s0.host;

if (!egl_dpy_ok(d, 1)) return EGL_FALSE;
if (!sync_live(sy) || !v) { t_egl_error = 0x300c; return EGL_FALSE; }
if (attr == 0x30f7) { *v = 0x30f9; return EGL_TRUE; }          // SYNC_TYPE = SYNC_FENCE
if (attr == 0x30f8) { *v = 0x30f0; return EGL_TRUE; }          // CONDITION = PRIOR_COMMANDS_COMPLETE
if (attr == 0x30f1) { GLint st = 0; h_glGetSynciv(sy, GL_SYNC_STATUS, 1, NULL, &st); *v = st == GL_SIGNALED ? 0x30f2 : 0x30f3; return EGL_TRUE; }
t_egl_error = 0x3004; return EGL_FALSE;
}
EGL(eglGetPlatformDisplay, EGLDisplay, EGLenum platform, void *native, const EGLint *attr) { (void)attr; if (platform != 0x313f && platform != 0x3141 && platform != 0x31d5 && platform != 0x31d7 && platform != 0x31d8 && platform != 0x31dd) { t_egl_error = 0x300c; return NULL; } return h_eglGetDisplay(native); }   /*r73*/
EGL(eglCreatePlatformWindowSurface, EGLSurface, EGLDisplay d, EGLConfig cfg, void *win, const EGLint *attr) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 if (!r132_snap_attr(&r132_s0, attr, 32)) return 0;
 attr = (__typeof__(attr))r132_s0.host;
 return h_eglCreateWindowSurface(d, cfg, win, attr); }
EGL(eglCreatePlatformPixmapSurface, EGLSurface, EGLDisplay d, EGLConfig cfg, void *pix, const EGLint *attr) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 if (!r132_snap_attr(&r132_s0, attr, 32)) return 0;
 attr = (__typeof__(attr))r132_s0.host;

(void)pix; RED1("eglCreatePlatformPixmapSurface: pixmap drawing not implemented, pbuffer instead");
return h_eglCreatePbufferSurface(d, cfg, attr);
}
EGL(eglCreatePixmapSurface, EGLSurface, EGLDisplay d, EGLConfig cfg, void *pix, const EGLint *attr) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 if (!r132_snap_attr(&r132_s0, attr, 32)) return 0;
 attr = (__typeof__(attr))r132_s0.host;
 return h_eglCreatePlatformPixmapSurface(d, cfg, pix, attr); }
static CFMutableSetRef g_egl_images_set;   /*r72: DestroyImage liberaba cualquier puntero guest*/
EGL(eglCreateImage, void *, EGLDisplay d, EGLContext ctx, EGLenum target, void *buffer, const EGLint *attr) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 if (!r132_snap_attr(&r132_s0, attr, 32)) return NULL;
 attr = (__typeof__(attr))r132_s0.host;

(void)buffer;
if (!egl_dpy_ok(d, 1)) return NULL;
/* r204 (02-10): 0x30b0 no es un target (es el hueco antes de
 * GL_TEXTURE_2D 0x30b1) y pasaba; el contexto y la lista de
 * atributos tampoco se miraban. Target real, contexto vivo si
 * el target es de GL, y atributos conocidos con valor valido. */
if ((target < 0x30b1 || target > 0x30b9) && target != 0x3270) { t_egl_error = 0x300c; return NULL; }   /*r73*/
if (target != 0x3270 && !context_find(ctx)) { t_egl_error = 0x3006; return NULL; }   // BAD_CONTEXT
for (int i = 0; attr && i < 64 && attr[i] != 0x3038; i += 2) {
    EGLint a = attr[i], v = attr[i + 1];
    if (a == 0x30bc) { if (v < 0) { t_egl_error = 0x300c; return NULL; } }        // GL_TEXTURE_LEVEL
    else if (a == 0x30d2) { if (v != 0 && v != 1) { t_egl_error = 0x300c; return NULL; } }   // IMAGE_PRESERVED
    else if (a != 0x3271 && a != 0x3272 && a != 0x3273 && a != 0x3274 && a != 0x3275 && a != 0x3276) { t_egl_error = 0x3004; return NULL; }   // DMA-BUF planes/offsets/pitches
}
if (g_egl_images_set && CFSetGetCount(g_egl_images_set) >= 65536) { t_egl_error = 0x3003; return NULL; }
RED1("eglCreateImage(target %#x): image binding not implemented", target);
void *im = zalloc(16);
if (im) { if (!g_egl_images_set) g_egl_images_set = CFSetCreateMutable(NULL, 0, NULL); CFSetAddValue(g_egl_images_set, im); }
return im;
}
EGL(eglDestroyImage, EGLBoolean, EGLDisplay d, void *im) {
if (!egl_dpy_ok(d, 0)) return EGL_FALSE;
const void *own = NULL;
if (!im || !g_egl_images_set || !CFSetGetValueIfPresent(g_egl_images_set, im, &own)) { t_egl_error = 0x300c; return EGL_FALSE; }   /*r72*/
CFSetRemoveValue(g_egl_images_set, own);
/* r221 (02-9): idem sync: cuarentena acotada contra el ABA del handle-puntero */
static void *quar[8192]; static unsigned quar_next;
free(quar[quar_next]); quar[quar_next] = (void *)own; quar_next = (quar_next + 1) & 8191;
return EGL_TRUE;
}
EGL(eglSurfaceAttrib, EGLBoolean, EGLDisplay d, EGLSurface handle, EGLint attr, EGLint v) {
if (!egl_dpy_ok(d, 1)) return EGL_FALSE;
if (!surface_find(handle)) { t_egl_error = 0x300d; return EGL_FALSE; }
if (attr == 0x3083 || attr == 0x3093 || attr == 0x3099) {   // MIPMAP_LEVEL / SWAP_BEHAVIOR / MULTISAMPLE_RESOLVE
if ((attr == 0x3083 && v < 0) || (attr == 0x3093 && v != 0x3094 && v != 0x3095) || (attr == 0x3099 && v != 0x309a && v != 0x309b)) { t_egl_error = 0x300c; return EGL_FALSE; }   /*r73*/
if (v) RED1("eglSurfaceAttrib(%#x, %d) not implemented", attr, v);
return EGL_TRUE;
}
t_egl_error = 0x3004; return EGL_FALSE;
}
EGL(eglBindTexImage, EGLBoolean, EGLDisplay d, EGLSurface handle, EGLint buffer) {
if (!egl_dpy_ok(d, 1)) return EGL_FALSE;
if (!surface_find(handle)) { t_egl_error = 0x300d; return EGL_FALSE; }
if (buffer != 0x3084) { t_egl_error = 0x300c; return EGL_FALSE; }   /*r73*/
RED1("eglBindTexImage not implemented"); t_egl_error = 0x3009; return EGL_FALSE;
}
EGL(eglReleaseTexImage, EGLBoolean, EGLDisplay d, EGLSurface handle, EGLint buffer) {
if (!egl_dpy_ok(d, 1)) return EGL_FALSE;
if (!surface_find(handle)) { t_egl_error = 0x300d; return EGL_FALSE; }
if (buffer != 0x3084) { t_egl_error = 0x300c; return EGL_FALSE; }   /*r73*/
return EGL_TRUE;
}
EGL(eglQueryContext, EGLBoolean, EGLDisplay d, EGLContext handle, EGLint attr, EGLint *v) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *v); if (r132_n0 < 0 || !r132_snap_outz(&r132_s0, v, (size_t)r132_n0)) return EGL_FALSE; }
 v = (__typeof__(v))r132_s0.host;

if (!egl_dpy_ok(d, 1)) return EGL_FALSE;
gl_context *c = context_find(handle);
if (!c) { t_egl_error = 0x3006; return EGL_FALSE; }
if (!v) { t_egl_error = 0x300c; return EGL_FALSE; }
switch (attr) {
case 0x3028: *v = c->config_id ? c->config_id : c->es ? 2 : 1; return EGL_TRUE;   // CONFIG_ID, el de crear (r204 02-5: se derivaba del API)
case 0x3097: *v = c->es ? EGL_OPENGL_ES_API : EGL_OPENGL_API; return EGL_TRUE;
case 0x3098: *v = c->major ? c->major : c->es ? c->es->major : 4; return EGL_TRUE;   // CLIENT_VERSION, el pedido (antes siempre 4 en GL)
case 0x3086: *v = 0x3084; return EGL_TRUE;                           // RENDER_BUFFER = BACK_BUFFER
default: t_egl_error = 0x3004; return EGL_FALSE;
}
}
EGL(eglCopyBuffers, EGLBoolean, EGLDisplay d, EGLSurface handle, void *target) {
(void)target;
if (!egl_dpy_ok(d, 1)) return EGL_FALSE;
if (!surface_find(handle)) { t_egl_error = 0x300d; return EGL_FALSE; }
RED1("eglCopyBuffers not implemented"); t_egl_error = 0x3009; return EGL_FALSE;
}
EGL(eglWaitClient, EGLBoolean, void) { return h_eglWaitGL(); }   /* r68 */
EGL(eglCreatePbufferFromClientBuffer, EGLSurface, EGLDisplay d, EGLenum t, void *b, EGLConfig cfg, const EGLint *attr) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 if (!r132_snap_attr(&r132_s0, attr, 32)) return 0;
 attr = (__typeof__(attr))r132_s0.host;

(void)b; RED1("eglCreatePbufferFromClientBuffer type %#x: pbuffer instead", t); return h_eglCreatePbufferSurface(d, cfg, attr); }
// eglGetProcAddress: GL and EGL names from the same table as direct imports; anything else is null (the game's loader asks for every name it knows).
// An extension's name of a function GL already has gets that function's entry when the registry says the two are the same (gl_aliases.h, written by
// dm/gfx/tools/gl_aliases.py from Khronos gl.xml and a reviewed GL ES list): DOOM 3's renderer asks for its buffer, multitexture and vertex attribute functions only by their
// ARB names (glBindBufferARB), Fate/hollow ataraxia REMASTERED for its framebuffer functions by their EXT names (glGenFramebuffersEXT). A suffix is not stripped on its own:
// glVertexAttribPointerNV takes other arguments than glVertexAttribPointer, glGetProgramivARB asks about an ARB assembly program
static void *gl_entry(const char *name) {
    static const hle_ent *sec; static unsigned long sz;
    if (!sec) sec = (const hle_ent *)getsectiondata(DM_HOST_IMAGE, "__DATA", "swhle", &sz);
    for (unsigned long i = 0; i < sz / sizeof *sec; i++) if (!strcmp(sec[i].name, name)) return sec[i].fn;
    return NULL;
}
static void *gl_lookup(const char *name) {
    void *fn = gl_entry(name);
    for (size_t lo = 0, hi = sizeof gl_aliases / sizeof *gl_aliases; !fn && lo < hi;) {
        size_t mid = (lo + hi) / 2; int c = strcmp(name, gl_aliases[mid].name);
        if (!c) { fn = gl_entry(gl_aliases[mid].same); break; }
        if (c < 0) hi = mid; else lo = mid + 1;
    }
    return fn;
}
// DM_GL_STUBS=1 (bring-up): a GL name the layer does not implement gets a stub of its own instead of a null pointer, which reports its first call and returns 0; a game that calls
// such a function then says which one instead of jumping to address 0. Off by default: a loader may take a name's null pointer to mean "not there"
#define NSTUB 4096
static const char *g_stub_name[NSTUB]; static uint8_t g_stub_seen[NSTUB]; static int g_nstub;
static const char *gl_log_name(const char *name, char buf[128]);   /* r226 (02-1): definido abajo */
uint64_t gl_stub_c(uint64_t k, uint64_t x0, uint64_t x1, uint64_t x2) {
    /* r226 (02-1): el nombre guest del stub iba crudo al log
     * (salto/ESC forjaban lineas), residual de gl_log_name r138. */
    if (k < NSTUB && !g_stub_seen[k]++) { char nb[128]; GLOG("[RED] %s called: not implemented, returns 0 (x0=%#llx x1=%#llx x2=%#llx)", gl_log_name(g_stub_name[k], nb), x0, x1, x2); }
    return 0;
}
__asm__(".text\n.p2align 2\ngl_stub_entry:\n    mov x3, x2\n    mov x2, x1\n    mov x1, x0\n    mov x0, x9\n    b _gl_stub_c\n"
        ".p2align 3\n.globl _gl_stubs\n.private_extern _gl_stubs\n_gl_stubs:\n.set gl_stub_k, 0\n.rept 4096\n    mov x9, #gl_stub_k\n    b gl_stub_entry\n.set gl_stub_k, gl_stub_k + 1\n.endr\n");
extern const char gl_stubs[];   // 8 bytes a stub
static void *gl_stub(const char *name) {
    static int on = -1; if (on < 0) on = gl_env_bool("DM_GL_STUBS");   /* r138 (03-7) */
    if (!on) return NULL;
    /* r154 (02-9): el mismo nombre pedido otra vez creaba otro
     * stub y otro strdup, hasta llenar los 4096 y devolver NULL
     * para nombres nuevos; un stub por nombre, como note_miss. */
    for (int i = 0; i < g_nstub; i++) if (!strcmp(g_stub_name[i], name)) return (void *)(gl_stubs + 8 * i);
    if (g_nstub == NSTUB) return NULL;
    const char *copy = strdup(name); g_stub_name[g_nstub] = copy ? copy : "(sin memoria)";   /* r37: strdup NULL en el log */ // a copy: a loader may put each name together in one buffer (Fate/hollow ataraxia REMASTERED), which the next name overwrites
    return (void *)(gl_stubs + 8 * g_nstub++);
}
// A name the loader asks for and the layer does not implement gets a null pointer, which is the documented meaning of "not there" (many loaders ask for the
// whole GL 4.6 list and only call a few). The cost is that calling one jumps to address 0 with nothing in the log to say which: `[RED] CRASH sig=11 addr=0
// pc=0 lr=<the blr's return address>` is that mistake. DM_GL_MISSES=1 prints every missing name once, and DM_GL_STUBS=1 replaces them with stubs that report
// their first call, which names the one the game actually calls (GameMaker's runner asks for 215 names it does not implement and calls glFlush).
static const char *g_miss_name[512]; static int g_nmiss;
/* r138 (03-6): el nombre que pide el juego se ecoaba crudo en el
 * log (salto/ESC forjaban lineas), y DM_GL_MISSES=0 encendia por
 * presencia. Nombre saneado y acotado, bool exacto. */
static const char *gl_log_name(const char *name, char buf[128]) {
    size_t i = 0; for (; name && name[i] && i < 127; i++) { unsigned char c = (unsigned char)name[i]; buf[i] = c < 0x20 || c == 0x7f ? ' ' : c >= 0x80 ? '?' : (char)c; }   /* r226 (02-1): byte no ASCII crudo dejaba el log no UTF-8, como vk_name_log/ctl_log */
    buf[i] = 0; return buf;
}
static void note_miss(const char *name) {
    for (int i = 0; i < g_nmiss; i++) if (!strcmp(g_miss_name[i], name)) return;   // by text: a loader may put every name together in one buffer
    if (g_nmiss < 512) { const char *copy = strdup(name); if (copy) g_miss_name[g_nmiss++] = copy; }   /* r37: un NULL en la tabla rompía el strcmp siguiente */
    { static int on = -1; if (on < 0) on = gl_env_bool("DM_GL_MISSES");   /* r138 (03-6) */
      if (on) { char nb[128]; GLOG("[RED] eglGetProcAddress(%s): not implemented, the game gets a null pointer", gl_log_name(name, nb)); } }
}
EGL(eglGetProcAddress, void *, const char *name) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 if (!r132_snap_str(&r132_s0, name, 4096)) return NULL;
 name = (__typeof__(name))r132_s0.host;

    static int asked, found; static pthread_mutex_t mu = PTHREAD_MUTEX_INITIALIZER;
    int ours = name && (!strncmp(name, "gl", 2) || !strncmp(name, "egl", 3));   // EGL 1.5 answers its own functions too (a glad loader asks for eglGetCurrentDisplay)
    void *fn = ours ? gl_lookup(name) : NULL;
    pthread_mutex_lock(&mu);
    /* r205 (02-7): contadores int sin cota; desbordar con signo es
     * UB y el log de cada 500 salía negativo. Saturar. */
    if (asked < INT_MAX) asked++;
    if (fn && found < INT_MAX) found++;
    if (!fn && ours) note_miss(name);
    if (asked % 500 == 0 || (fn && atomic_load(&g_log))) { char nb[128]; GLOG("eglGetProcAddress: %d names asked, %d implemented, %d not implemented (last %s)", asked, found, g_nmiss, gl_log_name(name, nb)); }   /* r138 (03-6) */
    if (!fn && ours) fn = gl_stub(name);
    pthread_mutex_unlock(&mu);
    return fn;
}
