#pragma once
// Runtime SPIR-V -> Metal Shading Language fallback for dm/gfx/vk/hle_vk.m.
// Used only when vkCreateShaderModule receives a SPIR-V module absent from the offline vk_shaders.metallib.
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// Mirrors shres in hle_vk.m: resource kind u/b/t/s/c/p (discrete) or U/B/T/S/o/q (argument-buffer).
typedef struct {
    char kind;
    uint8_t set, slot;
    uint16_t count, binding, arg_id;
} vk_spirv_res;

typedef struct {
    char entry_key[17];     // sha256(entry_name)[:16] for multi-entry modules; empty for single-entry
    char metal_key[52];     // Metal function suffix after "vk_": "<key>" or "<key>_<model>_<entry_key>"
    int stage;              // 0=vert, 1=frag, 2=comp
    uint16_t wg[3];         // compute local workgroup size
    vk_spirv_res *res;
    int nres;
    char *msl;              // translated MSL source (malloc'd)
    char *msl_dual;         // optional dual-source variant vk_<metal_key>_d (malloc'd, or NULL)
} vk_spirv_entry;

typedef struct {
    vk_spirv_entry *entries;
    int count;
    char error[256];
} vk_spirv_result;

// Translate a SPIR-V module (code / code_size bytes, 16-hex-char sha256 key) to MSL and Metal resource bindings.
// Returns 1 on success (out->count >= 1), 0 on failure or unsupported stage (out->error populated).
// r244 (03-3): success with out->error non-empty is a partial success: some entry
// points failed to translate and are missing from out->entries; the caller must
// not cache the module as complete (hle_vk retries it like a Metal partial).
// Caller frees out with vk_spirv_free().
int vk_spirv_translate(const void *code, size_t code_size, const char *key, vk_spirv_result *out);
void vk_spirv_free(vk_spirv_result *out);

// Packer entry (r23): raw SPIRV-Cross step for the iOS packer, which calls it
// by ctypes on the app binary (the SPIRV-Cross C++ already ships in the app for
// vk_spirv_translate; this is the C ABI the packer was missing). The contract
// is the one PackerBackend.c declares weak and tools/pack_ios.py writes:
//   job_json: path of a JSON file holding a list of jobs
//     {"key": "...", "spv": "<path>", "output": "<path>",
//      "mode": "msl" | "glsl", "options": ["--msl", ...]}
//   out_dir:  the packer's work folder; a relative spv/output resolves
//             against it (the packer passes absolute paths today)
//   log_path: appended with one "key: reason" line per failed job (may be NULL)
// Mode "msl" is CompilerMSL with exactly the dmsh chain options the job names
// (--msl, --msl-version NNNNN, --msl-argument-buffers,
// --msl-texture-buffer-native, --msl-pad-fragment-output; platform/tier stay
// the CLI defaults, macOS/Tier1). Mode "glsl" is CompilerGLSL (--version 450,
// the geometry slice). An option this entry does not implement fails the job
// instead of being silently dropped, which would write a wrong library.
// This is only the raw SPIRV-Cross step: the dmsh_* rewrites and reflection
// stay in the packer's Python, so a .metal written here is not yet a route-B
// library. Output is written to a temporary beside the target and renamed, so
// a failed or cancelled job never leaves a partial file that looks good.
// Returns 0 only when every job succeeded, else the number of failed jobs
// (1 when the job file itself cannot be read or parsed). No subprocess, no
// callback into Python, no retained pointers, no state between calls: safe to
// call repeatedly from any thread (the packer serializes its calls).
int pn_spv_msl_main(const char *job_json, const char *out_dir, const char *log_path);

#ifdef __cplusplus
}
#endif
