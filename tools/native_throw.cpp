#include <cstdio>
#include <stdexcept>

using Callback = void (*)();
using ManagedProbe = int (*)(Callback);

static void throw_from_native()
{
    std::fputs("[exception] C++ callback entered\n", stderr);
    std::fflush(stderr);
    throw std::runtime_error("native callback threw");
}

extern "C" int probe_native_throw(ManagedProbe invoke) noexcept
{
    try
    {
        return invoke(throw_from_native);
    }
    catch (const std::runtime_error& error)
    {
        std::fprintf(stderr, "[exception] C++ catch: %s\n", error.what());
        return 2;
    }
}
