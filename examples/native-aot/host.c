#include <stdint.h>
#include <stdio.h>

typedef int32_t (*tick_fn)(int32_t, int32_t);

#ifdef LINKED_HOST
extern int32_t script_tick(int32_t position, int32_t delta);

int main(void)
{
    const int32_t position = script_tick(40, 2);
    printf("linked: script_tick(40, 2) = %d\n", position);
    return position != 42;
}
#else
#include <dlfcn.h>

int main(int argc, char **argv)
{
    if (argc != 2) {
        fprintf(stderr, "usage: %s /path/to/ScriptPlugin.so-or-dylib\n", argv[0]);
        return 1;
    }
    void *library = dlopen(argv[1], RTLD_NOW | RTLD_LOCAL);
    if (library == NULL) {
        fprintf(stderr, "%s\n", dlerror());
        return 1;
    }
    tick_fn tick = (tick_fn)dlsym(library, "script_tick");
    if (tick == NULL) {
        fprintf(stderr, "%s\n", dlerror());
        return 1;
    }
    const int32_t position = tick(40, 2);
    printf("loaded: script_tick(40, 2) = %d\n", position);
    // NativeAOT 库的生命周期覆盖整个宿主进程。
    return position != 42;
}
#endif
