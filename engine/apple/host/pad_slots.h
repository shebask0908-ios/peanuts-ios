/* Unión de los dos pad_slots.h (tanda 30, CI #69): el de Peanuts
 * (peanuts/host: pressed, pad_slot_first/fill/back/swap para el
 * launcher Android) y el de nxnative (dm/host: pad_slot_take_lowest
 * para DM_PAD_PRESS_TO_JOIN, que usa DmGamepad.m). DmGamepad.m
 * incluye "pad_slots.h" y ganaba el de Peanuts por orden de
 * búsqueda (apple/host va antes que peanuts/host), sin
 * take_lowest: 2 errores en CI #69. Este incluye el de Peanuts y
 * añade solo lo de nxnative, idéntico al original salvo pressed[p]
 * = 0, el invariante del struct de Peanuts (take/free lo limpian;
 * sin esto el slot reusado heredaba la hora de pulsación del
 * anterior y pad_slot_fill podría elegirlo como el último en
 * pulsar). No viajan pad_slot_ready/hold_until_release/reset ni
 * held[] de nxnative: DmGamepad.m no los usa. */
#pragma once
#include "../../peanuts/host/pad_slots.h"

// DM_PAD_PRESS_TO_JOIN=1 (front_mac.m, DmGamepad.m): a controller takes the lowest free slot at its first button press, whatever slot its name held before
static int pad_slot_take_lowest(pad_slots *s, const void *owner, const char *name) {
    /* r119-20: sin s, pad_slot_of daba -1 y el bucle
     * desreferenciaba NULL (pad_slot_take si lo mira);
     * y snprintf a last[64] partia un UTF-8 de un
     * nombre saneado de hasta 95 (r118-16). */
    if (!s) return -1;
    int p = pad_slot_of(s, owner); if (p >= 0 || !owner) return p;
    for (int i = 0; i < DM_PLAYERS; i++) if (!s->owner[i]) {
        s->owner[i] = owner;
        { const char *nm = name ? name : ""; size_t nl = strnlen(nm, sizeof s->last[i]);   /* r195 (04-3): snprintf escaneaba un nombre enorme entero por 63 bytes (take ya acota, r193) */
          memcpy(s->last[i], nm, nl < sizeof s->last[i] - 1 ? nl : sizeof s->last[i] - 1);
          s->last[i][nl < sizeof s->last[i] - 1 ? nl : sizeof s->last[i] - 1] = 0; }
        /* r124-18: el nombre viajaba crudo a last[]
         * (identidad y log): un salto/ESC inyectaba
         * lineas/ANSI como en el resto de saneados. */
        for (char *p = s->last[i]; *p; p++)
            if ((unsigned char)*p < 0x20
                    || (unsigned char)*p == 0x7f) *p = ' ';
        size_t ln = strlen(s->last[i]);
        size_t k = ln;
        while (k > 0 && ln - k < 3
               && ((unsigned char)s->last[i][k - 1] & 0xC0) == 0x80) k--;
        if (k > 0 && ((unsigned char)s->last[i][k - 1] & 0xC0) == 0xC0) {
            unsigned char lead = (unsigned char)s->last[i][k - 1];
            size_t want = lead >= 0xF0 ? 4 : lead >= 0xE0 ? 3 : 2;
            if (ln - (k - 1) < want) s->last[i][k - 1] = 0;
        }
        s->pressed[i] = 0; return i;
    }
    return -1;
}
