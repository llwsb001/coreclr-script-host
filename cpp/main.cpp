#include <coreclr_delegates.h>
#include <hostfxr.h>
#include <nethost.h>

#include <array>
#include <charconv>
#include <chrono>
#include <cstddef>
#include <cstdint>
#include <cstdlib>
#include <dlfcn.h>
#include <filesystem>
#include <iomanip>
#include <iostream>
#include <memory>
#include <stdexcept>
#include <string>
#include <string_view>

namespace {

namespace fs = std::filesystem;
using Clock = std::chrono::steady_clock;
using Tick = void (*)(std::int32_t, float);

struct HostApi {
    void (*log)(const std::uint8_t*, std::int32_t);
    double (*elapsed)();
    std::int32_t (*register_script)(std::int32_t, void*);
    void (*report_error)(std::int32_t, const std::uint8_t*, std::int32_t);
    std::int64_t (*touch)(std::int64_t);
};

const auto started = Clock::now();
Tick static_tick = nullptr;

extern "C" void host_log(const std::uint8_t* msg, std::int32_t length) {
    std::cout.write(reinterpret_cast<const char*>(msg), length) << '\n';
}

extern "C" double host_elapsed() {
    return std::chrono::duration<double>(Clock::now() - started).count();
}

extern "C" std::int32_t host_register(std::int32_t id, void* address) {
    if (id != 1) return 0;
    if (!address || static_tick) return -1;
    static_tick = reinterpret_cast<Tick>(address);
    return 1;
}

extern "C" void host_report_error(std::int32_t, const std::uint8_t* msg, std::int32_t length) {
    std::cerr.write(reinterpret_cast<const char*>(msg), length) << '\n';
}

extern "C" std::int64_t host_touch(std::int64_t value) {
    return value + 1; // HostCallBench 的入参来自 32 位循环索引。
}

struct CloseLibrary {
    void operator()(void* library) const { dlclose(library); }
};

class Host {
public:
    Host(const fs::path& assembly, const fs::path& config) : assembly_(assembly) {
        std::array<char_t, 4096> hostfxr_path{};
        std::size_t size = hostfxr_path.size();
        get_hostfxr_parameters parameters{sizeof(parameters), nullptr, std::getenv("DOTNET_ROOT")};
        check("get_hostfxr_path", get_hostfxr_path(hostfxr_path.data(), &size, &parameters));
        library_.reset(dlopen(hostfxr_path.data(), RTLD_NOW | RTLD_LOCAL));
        if (!library_) throw std::runtime_error(dlerror());

        const auto init = symbol<hostfxr_initialize_for_runtime_config_fn>("hostfxr_initialize_for_runtime_config");
        const auto get_delegate = symbol<hostfxr_get_runtime_delegate_fn>("hostfxr_get_runtime_delegate");
        const auto close = symbol<hostfxr_close_fn>("hostfxr_close");
        hostfxr_handle context = nullptr;
        const auto status = init(config.c_str(), nullptr, &context);
        std::unique_ptr<void, hostfxr_close_fn> owned_context(context, close);
        if (status != 1) check("hostfxr_initialize_for_runtime_config", status);
        if (!context) throw std::runtime_error("hostfxr returned an empty context");
        void* delegate = nullptr;
        check("hostfxr_get_runtime_delegate", get_delegate(context, hdt_load_assembly_and_get_function_pointer, &delegate));
        if (!delegate) throw std::runtime_error("hostfxr returned an empty runtime delegate");
        load_ = reinterpret_cast<load_assembly_and_get_function_pointer_fn>(delegate);
    }

    template <typename Function>
    Function bootstrap(const char_t* method) const {
        void* address = nullptr;
        check(method, load_(assembly_.c_str(), "ScriptCore.Bootstrap, GameScripts", method,
                            UNMANAGEDCALLERSONLY_METHOD, nullptr, &address));
        if (!address) throw std::runtime_error(std::string(method) + " returned an empty entry point");
        return reinterpret_cast<Function>(address);
    }

private:
    template <typename Function>
    Function symbol(const char* name) const {
        auto* address = dlsym(library_.get(), name);
        if (!address) throw std::runtime_error(dlerror());
        return reinterpret_cast<Function>(address);
    }

    static void check(const char* operation, std::int32_t status) {
        if (status != 0) {
            throw std::runtime_error(std::string(operation) + " failed with code " + std::to_string(status));
        }
    }

    fs::path assembly_;
    std::unique_ptr<void, CloseLibrary> library_;
    load_assembly_and_get_function_pointer_fn load_ = nullptr;
};

void check_abi(const Host& host) {
    const std::array layout{sizeof(HostApi), offsetof(HostApi, log), offsetof(HostApi, elapsed),
                            offsetof(HostApi, register_script), offsetof(HostApi, report_error),
                            offsetof(HostApi, touch)};
    const auto check = host.bootstrap<std::int32_t (*)(const std::size_t*, std::int32_t)>("CheckHostApiLayout");
    if (check(layout.data(), layout.size()) != 0) throw std::runtime_error("C++ 与 C# 的 HostApi 布局不一致");
}

void print_sample(Clock::duration elapsed_time, std::int32_t iterations) {
    const auto ns = std::chrono::duration<double, std::nano>(elapsed_time).count() / iterations;
    std::cout << "boundary_ns=" << std::fixed << std::setprecision(6) << ns << '\n';
}

void measure(const Host& host, std::string_view phase, std::int32_t iterations) {
    HostApi api{host_log, host_elapsed, host_register, host_report_error, host_touch};
    const auto init = host.bootstrap<std::int32_t (*)(HostApi*)>("Init");
    if (init(&api) != 0 || !static_tick) throw std::runtime_error("Init 未注册 StaticTick");

    if (phase == "hostcall") {
        const auto call = host.bootstrap<std::int64_t (*)(std::int32_t)>("HostCallBench");
        call(100'000);
        const auto start = Clock::now();
        const auto sum = call(iterations);
        const auto elapsed_time = Clock::now() - start;
        const std::int64_t n = iterations;
        if (sum != n * (n + 1) / 2) throw std::runtime_error("反向调用校验和不符");
        print_sample(elapsed_time, iterations);
    } else {
        const auto entry = static_tick;
        for (int i = 0; i < 100'000; ++i) entry(1, 0.016f);
        const auto start = Clock::now();
        for (int i = 0; i < iterations; ++i) entry(1, 0.016f);
        print_sample(Clock::now() - start, iterations);
    }
}

} // namespace

int main(int argc, char** argv) {
    try {
        const bool abi_only = argc == 2 && std::string_view(argv[1]) == "--check-abi";
        std::string_view phase;
        std::int32_t iterations = 0;
        if (!abi_only) {
            if (argc != 4 || std::string_view(argv[1]) != "--boundary") {
                throw std::runtime_error("用法：script-host --check-abi | --boundary static|hostcall ITERATIONS");
            }
            phase = argv[2];
            const std::string_view count = argv[3];
            const auto [end, error] = std::from_chars(count.data(), count.data() + count.size(), iterations);
            if ((phase != "static" && phase != "hostcall") || error != std::errc{} ||
                end != count.data() + count.size() || iterations <= 0) {
                throw std::runtime_error("--boundary 需要 static 或 hostcall 以及一个正的 32 位调用次数");
            }
        }
        const auto* override_assembly = std::getenv("SCRIPTHOST_ASSEMBLY");
        const auto* override_config = std::getenv("SCRIPTHOST_RUNTIMECONFIG");
        const auto assembly = fs::absolute(override_assembly ? override_assembly : "shared/dotnet/bin/Release/net10.0/GameScripts.dll");
        auto config = assembly;
        config.replace_extension(".runtimeconfig.json");
        if (override_config) config = fs::absolute(override_config);
        const Host host(assembly, config);
        check_abi(host);
        if (abi_only) {
            std::cout << "C++ / C# HostApi 大小和字段偏移一致\n";
        } else {
            measure(host, phase, iterations);
        }
        return 0;
    } catch (const std::exception& error) {
        std::cerr << error.what() << '\n';
        return 1;
    }
}
