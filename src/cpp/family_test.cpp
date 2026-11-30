// A family's C++: each game's types as one type, so code's written once for every game. Built with
// warnings as errors.

#include "family_schema.hpp"

#include <variant>

// Written once, for any game's types
template <class G>
constexpr size_t minimap_size() {
    if constexpr (G::has::Minimap) return sizeof(typename G::Minimap);
    return 0;
}

static_assert(minimap_size<Kai::types>() == 0);
static_assert(minimap_size<Kuro::types>() == 4);
static_assert(Kuro::types::id == Trails::Kuro && Kuro::types::name == "Kuro");
static_assert(offsetof(Kuro::types::Camera, fov) == 0x20);
static_assert(Trails_all[0].name == "Old" && Trails_all[0].pointer_size == 4 && Trails_all[1].pointer_size == 0);

// The games this build has, as a list to pick from
template <class List>
struct Count;
template <class... G>
struct Count<sal::TypeList<G...>> {
    static constexpr size_t n = sizeof...(G);
};
static_assert(Count<Trails_games>::n == (sizeof(void *) == 8 ? 2 : 3));

extern "C" size_t cpp_family_minimap(void) { return minimap_size<Kuro::types>(); }
