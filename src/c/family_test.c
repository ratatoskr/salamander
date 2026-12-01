/* A family's C: X-macros over its games, for code written once for each. Built with warnings as errors. */

#include <stddef.h>

#include "family_schema.h"

/* Written once, stamped out for each game this build has */
#define CAMERA_FOV_AT(G) \
    __attribute__((unused)) static size_t G##_camera_fov_at(void) { return offsetof(G##_Camera, fov); }
Trails_EACH_GAME(CAMERA_FOV_AT)

#define COUNT(G) +1
enum { built_games = 0 Trails_EACH_GAME(COUNT) };
_Static_assert(built_games == (sizeof(void *) == 8 ? 2 : 3), "the games this build has");

#define NEEDS(NAME, SIZE) +(SIZE == 4)
enum { x86_only = 0 Trails_EACH_ALL(NEEDS) };
_Static_assert(x86_only == 1, "Old is x86 only");

_Static_assert(Trails_Kai_Camera_party == 0x19 && Trails_Kuro_Camera_party == 0x11 && Trails_Kai_Camera_modes == 3, "each game's constants");

size_t c_family_kuro_fov(void) { return Trails_Kuro_camera_fov_at() + (Trails_Kuro_has_Minimap ? 0 : 1000) + Trails_Kai_camera_fov_at() * 0; }
