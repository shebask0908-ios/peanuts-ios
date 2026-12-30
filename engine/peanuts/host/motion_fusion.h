// Controller motion (gyro + accelerometer) for the six-axis sensor (hle_hid.c). Pure C, no host state, so tests/t_motion.c checks it on any machine.
// Input: what the front end reads from GameController (GCMotion), in the controller's own frame as Apple reports it: acceleration in G (gravity direction, as CoreMotion:
// (0, 0, -1) lying face up), rotation rate in rad/s. Output: the Switch's SixAxisSensorState fields: acceleration in G, angular velocity in revolutions/s, angle in revolutions,
// direction = the controller's three axes in the world (rows). Switch frame: x right, y forward (away from the player), z up out of the face; flat at rest acc = (0, 0, -1).
// The frame map (DM_MOTION_AXES, default "x,y,z") is a signed permutation from Apple's axes to the Switch's, applied to acceleration and rotation alike (rotation times its
// determinant, so a mirror stays a proper rotation); DM_MOTION_ACC_SIGN=-1 flips only the acceleration, for a source that reports the specific force (+1 G up at rest).
// Orientation: the gyro is integrated (R = R exp(w dt)), and tilt drift is pulled back toward the measured gravity (Mahony, gain k) while |acc| is near 1 G; yaw is free to drift,
// as on the console without a recenter.
#pragma once
#include <math.h>
#ifndef M_PI
#define M_PI 3.14159265358979323846   /* r190 (04-6): no es C11; -std=c11 estricto no lo declara */
#endif
#include <string.h>
#include <stdlib.h>
#if defined(__unix__) || defined(__APPLE__)
size_t strnlen(const char *, size_t);   /* r196 (04-6): -std=c11 estricto no la declara sin feature macros */
#endif

typedef struct { int src[3]; float sign[3]; float acc_sign; float det; } motion_map;
typedef struct {
    float R[3][3];        // controller -> world (columns = the controller's axes in the world)
    float angle[3];       // integrated revolutions per axis
    float acc[3], gyro[3];// latest mapped sample: G, revolutions / s
    int primed;
} motion_state;

// "x,y,z" with optional '-' per entry, e.g. "x,-z,y". Returns 0 and the identity on a malformed string
static inline int motion_map_parse(motion_map *m, const char *s) {
    if (!m) return 0;   // r29
    motion_map id = {{0, 1, 2}, {1, 1, 1}, 1, 1};
    *m = id;
    if (!s) return 1;
    if (strnlen(s, 257) > 256) return 0;   /* r196 (04-6): los recortes escaneaban un env enorme de espacios por un "x,y,z" */
    { const char *q = s; while (*q == ' ' || *q == '\t' || *q == '\r' || *q == '\n') q++; if (!*q) return 1; }   /* r192 (04-8): solo-espacios es no puesto (identidad valida), no malformado */
    motion_map r = id; int used = 0;
    for (int i = 0; i < 3; i++) {
        while (*s == ' ' || *s == '\t' || *s == '\r' || *s == '\n') s++;   // r139 (04-3): tabuladores de env.txt; r172 (04-3): el CRLF de cabeza (tras la entrada ya se saltaba) rechazaba el mapa y quedaba identidad
        float sg = 1; if (*s == '-') { sg = -1; s++; } else if (*s == '+') s++;
        int a = *s == 'x' || *s == 'X' ? 0 : *s == 'y' || *s == 'Y' ? 1 : *s == 'z' || *s == 'Z' ? 2 : -1;
        if (a < 0 || used >> a & 1) return 0;
        used |= 1 << a; r.src[i] = a; r.sign[i] = sg; s++;
        while (*s == ' ' || *s == '\t' || *s == '\r' || *s == '\n') s++;   // r139 (04-3)
        if (i < 2) { if (*s != ',') return 0; s++; }
    }
    if (*s) return 0;
    // determinant of the signed permutation: sign product times the permutation's parity
    int inv = (r.src[0] > r.src[1]) + (r.src[0] > r.src[2]) + (r.src[1] > r.src[2]);
    r.det = r.sign[0] * r.sign[1] * r.sign[2] * (inv & 1 ? -1.f : 1.f);
    *m = r;
    return 1;
}
static inline void motion_map_apply(const motion_map *m, const float in[3], float out[3], float scale) {
    if (!m || !in || !out) return;
    for (int i = 0; i < 3; i++) if (m->src[i] < 0 || m->src[i] > 2 || !isfinite(m->sign[i])) return;   // r77
    float t[3] = {in[0], in[1], in[2]};   // r75: in == out corrupted the permutation
    for (int i = 0; i < 3; i++) out[i] = m->sign[i] * t[m->src[i]] * scale;
}
static inline void motion_reset(motion_state *s) {
    if (!s) return;
    memset(s, 0, sizeof *s);
    for (int i = 0; i < 3; i++) s->R[i][i] = 1;
    s->acc[2] = -1;
}
static inline void m3_mul(float o[3][3], const float a[3][3], const float b[3][3]) {
    float t[3][3];
    for (int i = 0; i < 3; i++) for (int j = 0; j < 3; j++) t[i][j] = a[i][0] * b[0][j] + a[i][1] * b[1][j] + a[i][2] * b[2][j];
    memcpy(o, t, sizeof t);
}
static inline void m3_orthonormalize(float R[3][3]) {   // Gram-Schmidt on the columns
    if (!R) return;   // r77
    float c[3][3]; for (int i = 0; i < 3; i++) for (int j = 0; j < 3; j++) c[j][i] = R[i][j];
    for (int k = 0; k < 3; k++) {
        /* r196 (04-7): una columna enorme (1e30) desbordaba el cuadrado a inf y salia cero; una minuscula (1e-30) caia al eje base perdiendo su direccion. Escalar por el maximo antes de proyectar (la direccion no cambia). */
        { float mx = 0; for (int i = 0; i < 3; i++) { if (!isfinite(c[k][i])) mx = -1; else if (mx >= 0 && fabsf(c[k][i]) > mx) mx = fabsf(c[k][i]); }
          if (mx > 0) { for (int i = 0; i < 3; i++) c[k][i] /= mx; } else if (mx < 0) { for (int i = 0; i < 3; i++) c[k][i] = 0; } }
        for (int p = 0; p < k; p++) { float d = c[k][0] * c[p][0] + c[k][1] * c[p][1] + c[k][2] * c[p][2]; for (int i = 0; i < 3; i++) c[k][i] -= d * c[p][i]; }
        float n = sqrtf(c[k][0] * c[k][0] + c[k][1] * c[k][1] + c[k][2] * c[k][2]);
        if (!(n >= 1e-6f)) {   /* r77; r190 (04-1): e_k puede coincidir con una columna anterior ya fijada (c0=e1, c1 degenerada -> e1 otra vez) y R dejaba de ser ortonormal. Eje base menos alineado con las anteriores, proyectado fuera de ellas. */
            int best = 0; float bestd = 2;
            for (int a = 0; a < 3; a++) { float md = 0; for (int q = 0; q < k; q++) { float d = c[q][a] < 0 ? -c[q][a] : c[q][a]; if (d > md) md = d; } if (md < bestd) { bestd = md; best = a; } }
            for (int i = 0; i < 3; i++) c[k][i] = i == best;
            for (int q = 0; q < k; q++) { float d = c[k][0] * c[q][0] + c[k][1] * c[q][1] + c[k][2] * c[q][2]; for (int i = 0; i < 3; i++) c[k][i] -= d * c[q][i]; }
            n = sqrtf(c[k][0] * c[k][0] + c[k][1] * c[k][1] + c[k][2] * c[k][2]);
            if (!(n >= 1e-6f)) { for (int i = 0; i < 3; i++) c[k][i] = i == k; continue; }
        }
        for (int i = 0; i < 3; i++) c[k][i] /= n;
    }
    for (int i = 0; i < 3; i++) for (int j = 0; j < 3; j++) R[i][j] = c[j][i];
}
// The player's tuning of a rotation rate (rad/s, any frame): a dead zone first (rates under dz read 0, rates over it lose dz, so there is no step at its edge), then the sensitivity
// factor. A phone held at a point is never still: its tremor and the sensor's noise are rates of a few hundredths of rad/s, which a game reads as aim moving by itself
static inline void motion_shape(float w[3], float sens, float dz) {
    /* r27: a NaN/Inf sample or sensitivity poisoned the fused state
     * for good (primed, R NaN, never reset while samples arrive). */
    if (!w) return;
    if (!isfinite(sens) || sens <= 0 || !isfinite(dz) || dz < 0 ||
        !isfinite(w[0]) || !isfinite(w[1]) || !isfinite(w[2])) {
        w[0] = w[1] = w[2] = 0;
        return;
    }
    /* r238 (10-3): una sensibilidad extrema aceptada (env o
     * panel, hasta FLT_MAX) desbordaba cada componente a inf
     * y el gyro moria a 0 en silencio; se satura a 10, muy
     * por encima de los pasos de la UI (0,10-1,50), sin tocar
     * ningun valor normal. Las entradas (motion_env y
     * dm_motion_sens) acotan igual y lo dicen. */
    if (sens > 10) sens = 10;
    float n = hypotf(hypotf(w[0], w[1]), w[2]);   // r28: squares overflowed to inf for huge finite rates
    float f = isfinite(n) && n > dz && n > 0 ? (n - dz) / n : 0;
    for (int i = 0; i < 3; i++) {
        w[i] *= f * sens;
        if (!isfinite(w[i])) w[i] = 0;
    }
}
// One sample: raw Apple acceleration (G) and rotation rate (rad/s), dt in seconds since the previous one (0 for the first). k = tilt correction gain (rad/s per unit error)
static inline void motion_update(motion_state *s, const motion_map *m, const float acc_raw[3], const float rot_raw[3], float dt, float k) {
    /* r29: a hand-built map with an out-of-range source axis read
     * past the sample arrays. */
    if (!s || !m || !acc_raw || !rot_raw || !isfinite(dt) || !isfinite(k) ||
        m->src[0] < 0 || m->src[0] > 2 || m->src[1] < 0 || m->src[1] > 2 ||
        m->src[2] < 0 || m->src[2] > 2 || !isfinite(m->acc_sign) || !isfinite(m->det) ||
        !isfinite(m->sign[0]) || !isfinite(m->sign[1]) || !isfinite(m->sign[2]) ||   // r30: a NaN sign stored NaN acc/gyro

        !isfinite(acc_raw[0]) || !isfinite(acc_raw[1]) || !isfinite(acc_raw[2]) ||
        !isfinite(rot_raw[0]) || !isfinite(rot_raw[1]) || !isfinite(rot_raw[2]))
        return;
    float a[3], w[3];
    motion_map_apply(m, acc_raw, a, m->acc_sign);
    motion_map_apply(m, rot_raw, w, m->det);           // rad/s in the Switch frame
    int era_primed = s->primed;   /* r135 (04-2): ver el angulo abajo */
    if (!s->primed || dt <= 0 || dt > 0.25f) {         // first sample or a gap: no integration step
        if (!s->primed) {                              // start level with the measured gravity, facing forward
            float n = hypotf(hypotf(a[0], a[1]), a[2]);   // r28: huge finite acc overflowed the squares to inf/NaN and poisoned R
            if (n > 0.5f && n < 1.5f) {
                // world down (0,0,-1) = R g_body  ->  R's third row = -g_body / |g|
                float z[3] = {-a[0] / n, -a[1] / n, -a[2] / n}, y0[3] = {0, 1, 0};
                // Upright phones have gravity along y: choose another heading reference before projecting it onto the level plane.
                if (fabsf(z[1]) > 0.99f) { y0[0] = 1; y0[1] = 0; }
                float d = y0[0] * z[0] + y0[1] * z[1] + y0[2] * z[2];
                float y[3] = {y0[0] - d * z[0], y0[1] - d * z[1], y0[2] - d * z[2]};
                float yn = sqrtf(y[0] * y[0] + y[1] * y[1] + y[2] * y[2]);
                if (yn > 1e-3f) {
                    for (int i = 0; i < 3; i++) y[i] /= yn;
                    float x[3] = {y[1] * z[2] - y[2] * z[1], y[2] * z[0] - y[0] * z[2], y[0] * z[1] - y[1] * z[0]};
                    for (int j = 0; j < 3; j++) { s->R[0][j] = x[j]; s->R[1][j] = y[j]; s->R[2][j] = z[j]; }
                }
            }
            s->primed = 1;
        }
    } else {
        // tilt correction: predicted gravity in the body = R^T (0,0,-1) = -(third row of R)
        float n = hypotf(hypotf(a[0], a[1]), a[2]);
        // The accelerometer reads gravity plus the hand's own acceleration: the further |acc| is from 1 G, the less it is trusted (full weight at 1 G, none at 0.9 or 1.1 G), so a
        // hand that moves while aiming does not pull the pitch with it
        float wt = 1 - fabsf(n - 1) / 0.1f;
        if (k > 0 && wt > 0) {
            float gm[3] = {a[0] / n, a[1] / n, a[2] / n}, gp[3] = {-s->R[2][0], -s->R[2][1], -s->R[2][2]};
            float e[3] = {gm[1] * gp[2] - gm[2] * gp[1], gm[2] * gp[0] - gm[0] * gp[2], gm[0] * gp[1] - gm[1] * gp[0]};
            for (int i = 0; i < 3; i++) w[i] += k * wt * e[i];
        }
        float th = hypotf(hypotf(w[0], w[1]), w[2]) * dt;
        if (isfinite(th) && th > 1e-9f) {   // r28: a huge finite rate made th inf and cosf(th) NaN, poisoning R
            float u[3] = {w[0] * dt / th, w[1] * dt / th, w[2] * dt / th}, c = cosf(th), sn = sinf(th), v = 1 - c;
            float E[3][3] = {
                {c + u[0] * u[0] * v,        u[0] * u[1] * v - u[2] * sn, u[0] * u[2] * v + u[1] * sn},
                {u[1] * u[0] * v + u[2] * sn, c + u[1] * u[1] * v,        u[1] * u[2] * v - u[0] * sn},
                {u[2] * u[0] * v - u[1] * sn, u[2] * u[1] * v + u[0] * sn, c + u[2] * u[2] * v}};
            m3_mul(s->R, s->R, E);
            m3_orthonormalize(s->R);
        }
    }
    // reported angular velocity: the gyro itself (revolutions / s), without the tilt correction term
    float wraw[3]; motion_map_apply(m, rot_raw, wraw, m->det / (2 * (float)M_PI));
    for (int i = 0; i < 3; i++) {
        s->gyro[i] = isfinite(wraw[i]) ? wraw[i] : 0; s->acc[i] = isfinite(a[i]) ? a[i] : 0;   // r75: a huge sign/scale overflowed to inf
        /* r135 (04-2): la primera muestra no integra R pero si integraba
         * el angulo con un dt que no cubre (el hueco desde ninguna
         * muestra): angulo y orientacion se desalineaban desde el inicio. */
        if (era_primed && dt > 0 && dt <= 0.25f) {
            float next = s->angle[i] + wraw[i] * dt;
            if (isfinite(next)) s->angle[i] = next;   // r28: a huge finite rate made angle inf for good
        }
    }
}
// The SixAxisSensorState fields from the state: acc[3], gyro[3], angle[3], dir[9] (rows = the controller's x, y, z axes in the world)
static inline void motion_fill(const motion_state *s, float acc[3], float gyro[3], float angle[3], float dir[9]) {
    if (!s || !acc || !gyro || !angle || !dir) return;
    /* r230 (04-9): una salida sobre el estado (acc==s->R[0]) pisaba
     * R antes de volcar dir. Foto del estado antes de escribir. */
    motion_state sv = *s; s = &sv;
    for (int i = 0; i < 3; i++) { acc[i] = isfinite(s->acc[i]) ? s->acc[i] : 0; gyro[i] = isfinite(s->gyro[i]) ? s->gyro[i] : 0; angle[i] = isfinite(s->angle[i]) ? s->angle[i] : 0; }   /* r194 (04-4): estado corrupto no finito llegaba crudo al guest */
    int rok = 1; for (int i = 0; i < 3; i++) for (int j = 0; j < 3; j++) rok &= isfinite(s->R[j][i]) != 0;
    for (int i = 0; i < 3; i++) for (int j = 0; j < 3; j++) dir[3 * i + j] = rok ? s->R[j][i] : (i == j ? 1.f : 0.f);
}
// The phone's own sensors (CoreMotion: x to the right of the screen in portrait, y to its top, z out of the screen) in the Switch frame for how the screen is turned, so a phone
// held like a Switch in handheld (or mounted in a controller) is the console: x to the right of the picture, y to its top, z toward the player. orient = UIInterfaceOrientation:
// 1 portrait, 2 upside down, 3 landscape right (home indicator right: the phone's top to the left), 4 landscape left (the phone's top to the right). Proper rotations only,
// so the same map serves acceleration and rotation rate
static inline void motion_phone_to_switch(int orient, const float in[3], float out[3]) {
    if (!in || !out) return;
    float t[3] = {in[0], in[1], in[2]}; in = t;   // r75: in == out
    switch (orient) {
    case 3: out[0] = -in[1]; out[1] = in[0]; out[2] = in[2]; break;
    case 4: out[0] = in[1]; out[1] = -in[0]; out[2] = in[2]; break;
    case 2: out[0] = -in[0]; out[1] = -in[1]; out[2] = in[2]; break;
    default: out[0] = in[0]; out[1] = in[1]; out[2] = in[2]; break;
    }
}
