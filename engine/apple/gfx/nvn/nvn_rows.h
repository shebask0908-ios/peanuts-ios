// The memory behind a texture buffer's 2D rows (nvn_mtl.m tbuf_as_2d) when the last row ends past the pool's buffer; used by nvn_mtl.m and tests/t_tbuf2d.m
#pragma once
#import <Metal/Metal.h>
#include <mach/mach.h>
#include <stddef.h>   /* tanda 38: size_t propio */
#include <stdint.h>
#include <sys/mman.h>
#include <unistd.h>
#ifdef __cplusplus
extern "C" {   /* r270 (02-3): gemelo de r269 (02-1/02-2); un includer C++ manglaba getpagesize y no enlazaba con libSystem */
#endif
int getpagesize(void);   // tanda 23 (CI #47): _XOPEN_SOURCE=700 lo esconde en unistd.h de Darwin; el símbolo está en libSystem (como plat.h)
#ifdef __cplusplus
}   /* r270 (02-3) */
#endif
// A buffer over the same pages as [off, end of src), followed by zero pages up to need bytes from off; *at is where off lies in it. The pages are mapped a second time, not copied, so what
// the CPU or the GPU writes to the pool is read here too. For reading only. nil when src has no page-aligned CPU mapping (private storage) or the system refuses one
static inline id<MTLBuffer> nvn_rows_alias(id<MTLDevice> dev, id<MTLBuffer> src, size_t off, size_t need, size_t *at) {
    if (at) *at = 0;   /* r194 (03-1): un fallo dejaba *at con el offset del alias anterior */
    if (!dev || !src || !need || !at || src.storageMode == MTLStorageModePrivate) return nil;
    NSUInteger src_len = src.length;   /* r167 (02-8): src.length pedido tres veces */
    if (off >= src_len) return nil;
    long pgs = getpagesize(); if (pgs <= 0 || (pgs & (pgs - 1))) return nil;   // r32: pg 0 wrapped the mask, a non-power-of-two masked wrong
    size_t pg = (size_t)pgs, lo = off & ~(pg - 1), rel = off - lo;
    if (rel > SIZE_MAX - need || rel + need > SIZE_MAX - (pg - 1) || src_len - lo > SIZE_MAX - (pg - 1)) return nil;
    size_t real = (src_len - lo + pg - 1) & ~(pg - 1), len = (rel + need + pg - 1) & ~(pg - 1);
    uintptr_t from = (uintptr_t)src.contents;
    if (!from || from % pg) return nil;
    if (real > len) real = len;
    vm_address_t base = 0, to; vm_prot_t cur = 0, max = 0;
    if (vm_allocate(mach_task_self(), &base, len, VM_FLAGS_ANYWHERE) != KERN_SUCCESS) return nil;
    to = base;
    id<MTLBuffer> b = nil;
    /* r102: era PROT_READ|PROT_WRITE entero, incluidas las páginas que
     * el dirty tracker protege en el mapping original: una escritura
     * CPU por el alias no faultaba y el tracker no la veía (textura
     * vieja). La vista es «for reading only»: mapping de solo lectura,
     * que además deja en paz la protección del mapping original. Si
     * algún llamante necesitara escribir por el alias, esto lo hace
     * faultar en vez de corromper en silencio: habría que stampar
     * dirty explícitamente (conflicto a registrar, no a esconder). */
    if (vm_remap(mach_task_self(), &to, real, 0, VM_FLAGS_FIXED | VM_FLAGS_OVERWRITE, mach_task_self(), (vm_address_t)(from + lo), FALSE, &cur, &max, VM_INHERIT_NONE) == KERN_SUCCESS
        && !mprotect((void *)base, len, PROT_READ))
        b = [dev newBufferWithBytesNoCopy:(void *)base length:len options:src.resourceOptions deallocator:^(void *p, NSUInteger n) { vm_deallocate(mach_task_self(), (vm_address_t)p, n); }];
    if (!b) { vm_deallocate(mach_task_self(), base, len); return nil; }
    *at = rel;
    return b;
}
