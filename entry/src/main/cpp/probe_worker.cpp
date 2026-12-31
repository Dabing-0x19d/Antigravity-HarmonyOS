#include <cstdint>
#include <unistd.h>

extern "C" __attribute__((visibility("default")))
uint32_t ProbeWorkerRun(int* out_pid) {
    if (out_pid) {
        *out_pid = static_cast<int>(getpid());
    }
    return 0x2026A670u;
}
