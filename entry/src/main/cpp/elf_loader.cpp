#include "elf_loader.h"

#include <cerrno>
#include <csignal>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <elf.h>
#include <fcntl.h>
#include <sys/auxv.h>
#include <sys/mman.h>
#include <sys/prctl.h>
#include <unistd.h>
#include <vector>

extern "C" int64_t OhosRtldMmapShim(uint64_t addr, uint64_t len, int64_t prot,
                                    int64_t flags, int64_t fd, uint64_t offset);
extern "C" void OhosSigsysHandler(int sig, siginfo_t* info, void* uctx_void);

namespace {

constexpr uint64_t kPageSize = 4096;

uint64_t PageDown(uint64_t v) { return v & ~(kPageSize - 1); }
uint64_t PageUp(uint64_t v) { return (v + kPageSize - 1) & ~(kPageSize - 1); }

int ElfFlagsToProt(uint32_t pf) {
    int p = 0;
    if (pf & PF_R) p |= PROT_READ;
    if (pf & PF_W) p |= PROT_WRITE;
    if (pf & PF_X) p |= PROT_EXEC;
    return p;
}

bool PreadExact(int fd, void* dst, size_t len, off_t off) {
    auto* out = reinterpret_cast<uint8_t*>(dst);
    size_t done = 0;
    while (done < len) {
        ssize_t r = pread(fd, out + done, len - done, off + static_cast<off_t>(done));
        if (r < 0 && errno == EINTR) continue;
        if (r <= 0) return false;
        done += static_cast<size_t>(r);
    }
    return true;
}

} // namespace

std::string ExecViaPatchedLdSo(const std::string& ld_so_path,
                               const std::vector<std::string>& argv,
                               const std::vector<std::string>& envp) {
    // Enable OHOS anonymous JIT memory if supported (harmless on standard Linux)
    prctl(0x6a6974, 0, 0, 0, 0);

    // Unblock all signals (especially SIGSYS) and install freestanding SIGSYS -> -ENOSYS handler
    sigset_t empty_mask;
    sigemptyset(&empty_mask);
    sigprocmask(SIG_SETMASK, &empty_mask, nullptr);

    struct sigaction sa{};
    sa.sa_sigaction = OhosSigsysHandler;
    sigemptyset(&sa.sa_mask);
    sa.sa_flags = SA_SIGINFO;
    sigaction(SIGSYS, &sa, nullptr);

    int fd = open(ld_so_path.c_str(), O_RDONLY);
    if (fd < 0) {
        return "open ld.so failed: " + std::string(strerror(errno));
    }

    Elf64_Ehdr ehdr{};
    if (!PreadExact(fd, &ehdr, sizeof(ehdr), 0)) {
        close(fd);
        return "read Elf64_Ehdr failed";
    }
    if (memcmp(ehdr.e_ident, ELFMAG, SELFMAG) != 0 ||
        ehdr.e_ident[EI_CLASS] != ELFCLASS64 ||
        ehdr.e_machine != EM_AARCH64) {
        close(fd);
        return "invalid aarch64 ELF header in ld.so";
    }

    std::vector<Elf64_Phdr> phdrs(ehdr.e_phnum);
    if (!PreadExact(fd, phdrs.data(), phdrs.size() * sizeof(Elf64_Phdr),
                    static_cast<off_t>(ehdr.e_phoff))) {
        close(fd);
        return "read phdrs failed";
    }

    uint64_t min_vaddr = UINT64_MAX;
    uint64_t max_vaddr = 0;
    for (const auto& ph : phdrs) {
        if (ph.p_type != PT_LOAD) continue;
        uint64_t s = PageDown(ph.p_vaddr);
        uint64_t e = PageUp(ph.p_vaddr + ph.p_memsz);
        if (s < min_vaddr) min_vaddr = s;
        if (e > max_vaddr) max_vaddr = e;
    }
    if (min_vaddr >= max_vaddr) {
        close(fd);
        return "no PT_LOAD in ld.so";
    }

    uint64_t span = max_vaddr - min_vaddr;
    // Extra 64KB page right after ld.so for our trampoline (always within +/-128MB of bl)
    uint64_t total_reserve = span + 0x10000ULL;
    void* reserve = mmap(nullptr, total_reserve, PROT_NONE,
                         MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    if (reserve == MAP_FAILED) {
        close(fd);
        return "reserve mmap failed: " + std::string(strerror(errno));
    }

    uint8_t* ld_base = reinterpret_cast<uint8_t*>(reserve) - min_vaddr;

    // Load all PT_LOAD segments into anonymous RW memory first
    for (const auto& ph : phdrs) {
        if (ph.p_type != PT_LOAD) continue;
        uint64_t seg_start = PageDown(ph.p_vaddr);
        uint64_t seg_end = PageUp(ph.p_vaddr + ph.p_memsz);
        void* seg_mem = mmap(ld_base + seg_start, seg_end - seg_start,
                             PROT_READ | PROT_WRITE,
                             MAP_PRIVATE | MAP_ANONYMOUS | MAP_FIXED, -1, 0);
        if (seg_mem == MAP_FAILED) {
            close(fd);
            return "segment mmap failed: " + std::string(strerror(errno));
        }
        if (ph.p_filesz > 0) {
            if (!PreadExact(fd, ld_base + ph.p_vaddr, ph.p_filesz,
                            static_cast<off_t>(ph.p_offset))) {
                close(fd);
                return "segment pread failed";
            }
        }
    }
    close(fd);

    // Map trampoline page at reserve + span
    uint8_t* tramp_page = reinterpret_cast<uint8_t*>(reserve) + span;
    if (mmap(tramp_page, kPageSize, PROT_READ | PROT_WRITE,
             MAP_PRIVATE | MAP_ANONYMOUS | MAP_FIXED, -1, 0) == MAP_FAILED) {
        return "trampoline mmap failed: " + std::string(strerror(errno));
    }

    // Write 16-byte absolute jump trampoline to OhosRtldMmapShim
    auto* tramp_words = reinterpret_cast<uint32_t*>(tramp_page);
    tramp_words[0] = 0x58000050u; // ldr x16, #8
    tramp_words[1] = 0xd61f0200u; // br x16
    uint64_t shim_addr = reinterpret_cast<uint64_t>(&OhosRtldMmapShim);
    memcpy(&tramp_words[2], &shim_addr, sizeof(shim_addr));

    // Patch all (mov x8, #0xde; svc #0) mmap syscall sites in ld.so executable segments
    int patched = 0;
    for (const auto& ph : phdrs) {
        if (ph.p_type != PT_LOAD || !(ph.p_flags & PF_X)) continue;
        auto* words = reinterpret_cast<uint32_t*>(ld_base + ph.p_vaddr);
        size_t nwords = ph.p_filesz / 4;
        for (size_t i = 0; i + 1 < nwords; ++i) {
            if (words[i] == 0xd2801bc8u && words[i + 1] == 0xd4000001u) {
                int64_t pc = reinterpret_cast<int64_t>(&words[i]);
                int64_t target = reinterpret_cast<int64_t>(tramp_page);
                int64_t delta = target - pc;
                if (delta < -(1LL << 27) || delta >= (1LL << 27)) {
                    return "trampoline out of bl range";
                }
                uint32_t imm26 = static_cast<uint32_t>((delta >> 2) & 0x03ffffff);
                words[i] = 0x94000000u | imm26; // bl tramp_page
                words[i + 1] = 0xd503201fu;     // nop
                patched++;
            }
        }
    }
    if (patched == 0) {
        return "failed to locate mmap syscall site in ld.so";
    }

    // Apply final protections and flush icache
    for (const auto& ph : phdrs) {
        if (ph.p_type != PT_LOAD) continue;
        uint64_t seg_start = PageDown(ph.p_vaddr);
        uint64_t seg_end = PageUp(ph.p_vaddr + ph.p_memsz);
        int prot = ElfFlagsToProt(ph.p_flags);
        if (mprotect(ld_base + seg_start, seg_end - seg_start, prot) != 0) {
            return "segment mprotect failed: " + std::string(strerror(errno));
        }
        if (prot & PROT_EXEC) {
            __builtin___clear_cache(reinterpret_cast<char*>(ld_base + seg_start),
                                    reinterpret_cast<char*>(ld_base + seg_end));
        }
    }
    if (mprotect(tramp_page, kPageSize, PROT_READ | PROT_EXEC) != 0) {
        return "trampoline mprotect failed: " + std::string(strerror(errno));
    }
    __builtin___clear_cache(reinterpret_cast<char*>(tramp_page),
                            reinterpret_cast<char*>(tramp_page + 64));

    // Allocate fresh 8 MB stack for target program
    constexpr size_t kStackSize = 8 * 1024 * 1024;
    void* stack_mem = mmap(nullptr, kStackSize, PROT_READ | PROT_WRITE,
                           MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    if (stack_mem == MAP_FAILED) {
        return "stack mmap failed";
    }
    uint8_t* sp = reinterpret_cast<uint8_t*>(stack_mem) + kStackSize - 64;

    auto push_bytes = [&](const void* data, size_t n) -> uint64_t {
        sp -= n;
        memcpy(sp, data, n);
        return reinterpret_cast<uint64_t>(sp);
    };

    // Push 16 random bytes for AT_RANDOM
    uint8_t rand_bytes[16] = {
        0x13, 0x37, 0x55, 0xaa, 0xde, 0xad, 0xbe, 0xef,
        0x42, 0x24, 0x99, 0x66, 0x01, 0x23, 0x45, 0x67
    };
    int urand = open("/dev/urandom", O_RDONLY);
    if (urand >= 0) {
        ssize_t unused = read(urand, rand_bytes, sizeof(rand_bytes));
        (void)unused;
        close(urand);
    }
    uint64_t rand_ptr = push_bytes(rand_bytes, sizeof(rand_bytes));

    // Push argv and envp strings
    std::vector<uint64_t> argv_ptrs;
    argv_ptrs.reserve(argv.size());
    for (const auto& s : argv) {
        argv_ptrs.push_back(push_bytes(s.c_str(), s.size() + 1));
    }
    std::vector<uint64_t> envp_ptrs;
    envp_ptrs.reserve(envp.size());
    for (const auto& s : envp) {
        envp_ptrs.push_back(push_bytes(s.c_str(), s.size() + 1));
    }

    // Build auxv (ld.so is invoked directly as executable)
    std::vector<uint64_t> auxv;
    auto add_aux = [&](uint64_t k, uint64_t v) {
        auxv.push_back(k);
        auxv.push_back(v);
    };
    uint64_t entry_addr = reinterpret_cast<uint64_t>(ld_base) + ehdr.e_entry;
    add_aux(AT_PHDR, reinterpret_cast<uint64_t>(ld_base) + ehdr.e_phoff);
    add_aux(AT_PHENT, ehdr.e_phentsize);
    add_aux(AT_PHNUM, ehdr.e_phnum);
    add_aux(AT_PAGESZ, kPageSize);
    add_aux(AT_BASE, reinterpret_cast<uint64_t>(ld_base));
    add_aux(AT_FLAGS, 0);
    add_aux(AT_ENTRY, entry_addr);
    add_aux(AT_UID, getuid());
    add_aux(AT_EUID, geteuid());
    add_aux(AT_GID, getgid());
    add_aux(AT_EGID, getegid());
    add_aux(AT_HWCAP, getauxval(AT_HWCAP));
    add_aux(AT_HWCAP2, getauxval(AT_HWCAP2));
    add_aux(AT_CLKTCK, 100);
    add_aux(AT_RANDOM, rand_ptr);
    add_aux(AT_SECURE, 0);
    if (!argv_ptrs.empty()) {
        add_aux(AT_EXECFN, argv_ptrs[0]);
    }
    add_aux(AT_NULL, 0);

    // Compute total uint64 words on stack and align sp to 16 bytes
    size_t total_words = 1 + argv_ptrs.size() + 1 + envp_ptrs.size() + 1 + auxv.size();
    uint64_t sp_addr = (reinterpret_cast<uint64_t>(sp) - total_words * 8) & ~15ULL;
    auto* cur = reinterpret_cast<uint64_t*>(sp_addr);

    *cur++ = argv_ptrs.size();
    for (uint64_t p : argv_ptrs) *cur++ = p;
    *cur++ = 0;
    for (uint64_t p : envp_ptrs) *cur++ = p;
    *cur++ = 0;
    for (uint64_t w : auxv) *cur++ = w;

    // Transfer control to ld-linux-aarch64.so.1 _start!
    register uint64_t r_sp asm("x16") = sp_addr;
    register uint64_t r_entry asm("x17") = entry_addr;
    asm volatile(
        "mov sp, %0\n"
        "mov x0, #0\n"
        "mov x29, #0\n"
        "mov x30, #0\n"
        "br %1\n"
        :
        : "r"(r_sp), "r"(r_entry)
        : "x0", "memory");
    __builtin_unreachable();
}
