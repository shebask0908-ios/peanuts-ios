// Game arguments added at run time: DM_GAME_ARGS_ADD's words, split at spaces, go after those of the command line or the game profile (main.c). The Android launcher passes
// an engine's own settings this way (profile key scene_arg: Star Fox's Viper engine takes -<cvar with '.' as '_'>=<value> for any of its settings).
#pragma once
/* r191 (04-9): strtok_r (abajo) no se declara con -std=c11
 * estricto sin feature macros. */
#ifndef _POSIX_C_SOURCE
#define _POSIX_C_SOURCE 200809L
#endif
#ifndef _DARWIN_C_SOURCE
#define _DARWIN_C_SOURCE 1
#endif
#include <string.h>
#if defined(__unix__) || defined(__APPLE__)
char *strtok_r(char *str, const char *delim, char **saveptr);   /* r191 (04-5): si string.h entro antes sin feature macros, la macro de arriba llega tarde */
#endif

// Appends the words of s (split in place at spaces and tabs) to argv[argc..max-1] and returns the new count; words past max are dropped. argv[max] stays free for a NULL.
static inline int game_args_add(char **argv, int argc, int max, char *s) {
    /* r31: a negative argc wrote before argv[0] and a NULL argv with
     * room crashed; the count is only ever appended to within range. */
    if (!argv || !s || argc < 0 || max < 0) return argc < 0 ? 0 : argc;
    if (argc >= max) return max;   /* r229 (04-1): lleno, el strtok_r inicial escaneaba y mutaba s aunque toda palabra se descartaba (r194 solo cerro el incremento) */
    /* r140 (04-3): un DM_GAME_ARGS_ADD de env.txt con CRLF dejaba
     * el \r pegado a la ultima palabra ("-b=2\r" no es el cvar). */
    /* r191 (04-9): strtok guarda estado global: dos hilos partiendo
     * argumentos a la vez se pisaban la continuacion. */
    char *save = NULL;
    /* r194 (04-9): el incremento del for llamaba a strtok_r una vez mas tras llenar max, escaneando la palabra siguiente entera aunque se descartaba */
    for (char *t = strtok_r(s, " \t\r\n", &save); t && argc < max; ) { argv[argc++] = t; if (argc < max) t = strtok_r(NULL, " \t\r\n", &save); }
    return argc;
}
