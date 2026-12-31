#include <cstdint>
#include <csignal>
#include <elf.h>
#include <ucontext.h>

#ifndef PROT_READ
#define PROT_READ 1
#define PROT_WRITE 2
#define PROT_EXEC 4
#endif

#ifndef MAP_SHARED
#define MAP_SHARED 0x01
#define MAP_PRIVATE 0x02
#define MAP_ANONYMOUS 0x20
#endif

#define OHOS_NR_write 64
#define OHOS_NR_pread64 67
#define OHOS_NR_munmap 215
#define OHOS_NR_mmap 222
#define OHOS_NR_mprotect 226

namespace {

static inline int64_t RawSyscall2(int64_t nr, uint64_t a0, uint64_t a1) {
    register uint64_t x0 asm("x0") = a0;
    register uint64_t x1 asm("x1") = a1;
    register int64_t x8 asm("x8") = nr;
    asm volatile("svc #0" : "+r"(x0) : "r"(x1), "r"(x8) : "memory");
    return static_cast<int64_t>(x0);
}

static inline int64_t RawSyscall3(int64_t nr, uint64_t a0, uint64_t a1, uint64_t a2) {
    register uint64_t x0 asm("x0") = a0;
    register uint64_t x1 asm("x1") = a1;
    register uint64_t x2 asm("x2") = a2;
    register int64_t x8 asm("x8") = nr;
    asm volatile("svc #0" : "+r"(x0) : "r"(x1), "r"(x2), "r"(x8) : "memory");
    return static_cast<int64_t>(x0);
}

static inline int64_t RawSyscall4(int64_t nr, uint64_t a0, uint64_t a1,
                                  uint64_t a2, uint64_t a3) {
    register uint64_t x0 asm("x0") = a0;
    register uint64_t x1 asm("x1") = a1;
    register uint64_t x2 asm("x2") = a2;
    register uint64_t x3 asm("x3") = a3;
    register int64_t x8 asm("x8") = nr;
    asm volatile("svc #0" : "+r"(x0) : "r"(x1), "r"(x2), "r"(x3), "r"(x8) : "memory");
    return static_cast<int64_t>(x0);
}

static inline int64_t RawSyscall6(int64_t nr, uint64_t a0, uint64_t a1,
                                  uint64_t a2, uint64_t a3, uint64_t a4, uint64_t a5) {
    register uint64_t x0 asm("x0") = a0;
    register uint64_t x1 asm("x1") = a1;
    register uint64_t x2 asm("x2") = a2;
    register uint64_t x3 asm("x3") = a3;
    register uint64_t x4 asm("x4") = a4;
    register uint64_t x5 asm("x5") = a5;
    register int64_t x8 asm("x8") = nr;
    asm volatile("svc #0" : "+r"(x0) : "r"(x1), "r"(x2), "r"(x3), "r"(x4), "r"(x5), "r"(x8) : "memory");
    return static_cast<int64_t>(x0);
}

static inline void RawWriteStr(const char* s) {
    uint64_t len = 0;
    while (s[len] != '\0') len++;
    RawSyscall3(OHOS_NR_write, 2, reinterpret_cast<uint64_t>(s), len);
}

static inline void RawWriteHex(uint64_t v) {
    char buf[18];
    buf[0] = '0';
    buf[1] = 'x';
    for (int i = 0; i < 16; ++i) {
        uint8_t nib = static_cast<uint8_t>((v >> ((15 - i) * 4)) & 0xf);
        buf[2 + i] = static_cast<char>(nib < 10 ? ('0' + nib) : ('a' + nib - 10));
    }
    RawSyscall3(OHOS_NR_write, 2, reinterpret_cast<uint64_t>(buf), 18);
}

static inline void RawWriteDec(int64_t v) {
    char buf[24];
    int pos = 23;
    bool neg = v < 0;
    uint64_t uv = neg ? static_cast<uint64_t>(-v) : static_cast<uint64_t>(v);
    if (uv == 0) {
        buf[pos--] = '0';
    } else {
        while (uv > 0 && pos >= 0) {
            buf[pos--] = static_cast<char>('0' + (uv % 10));
            uv /= 10;
        }
    }
    if (neg && pos >= 0) buf[pos--] = '-';
    RawSyscall3(OHOS_NR_write, 2, reinterpret_cast<uint64_t>(&buf[pos + 1]),
                static_cast<uint64_t>(23 - pos));
}

static inline void FlushICacheRaw(uint64_t start, uint64_t len) {
    if (len == 0) return;
    uint64_t ctr = 0;
    asm volatile("mrs %0, ctr_el0" : "=r"(ctr));
    uint64_t dmin = 4ULL << ((ctr >> 16) & 0xf);
    uint64_t imin = 4ULL << (ctr & 0xf);
    if (dmin == 0) dmin = 64;
    if (imin == 0) imin = 64;

    uint64_t end = start + len;
    for (uint64_t p = start & ~(dmin - 1); p < end; p += dmin) {
        asm volatile("dc cvau, %0" : : "r"(p) : "memory");
    }
    asm volatile("dsb ish" : : : "memory");
    for (uint64_t p = start & ~(imin - 1); p < end; p += imin) {
        asm volatile("ic ivau, %0" : : "r"(p) : "memory");
    }
    asm volatile("dsb ish\nisb" : : : "memory");
}

static inline bool RawPreadExact(int64_t fd, void* dst, uint64_t len, uint64_t off) {
    auto* out = reinterpret_cast<uint8_t*>(dst);
    uint64_t done = 0;
    while (done < len) {
        int64_t r = RawSyscall4(OHOS_NR_pread64, static_cast<uint64_t>(fd),
                                reinterpret_cast<uint64_t>(out + done),
                                len - done, off + done);
        if (r == -4) continue;
        if (r <= 0) return false;
        done += static_cast<uint64_t>(r);
    }
    return true;
}

// Dynamically discover executable (SHF_EXECINSTR) section bounds and page-tail trampoline cave
// directly from the ELF64 section headers via pread64 (version-agnostic for any agy / glibc release).
static inline bool DiscoverElfExecRange(int64_t fd, uint64_t map_offset, uint64_t map_len,
                                        uint64_t done, uint64_t& out_scan_start,
                                        uint64_t& out_scan_end, uint64_t& out_tramp_cur,
                                        uint64_t& out_tramp_end) {
    Elf64_Ehdr ehdr{};
    if (!RawPreadExact(fd, &ehdr, sizeof(ehdr), 0)) return false;
    if (ehdr.e_ident[0] != ELFMAG0 || ehdr.e_ident[1] != ELFMAG1 ||
        ehdr.e_ident[2] != ELFMAG2 || ehdr.e_ident[3] != ELFMAG3 ||
        ehdr.e_ident[EI_CLASS] != ELFCLASS64 || ehdr.e_machine != EM_AARCH64) {
        return false;
    }
    if (ehdr.e_shoff == 0 || ehdr.e_shnum == 0 || ehdr.e_shentsize != sizeof(Elf64_Shdr)) {
        return false;
    }

    uint64_t min_off = UINT64_MAX;
    uint64_t max_off = 0;
    uint16_t limit = ehdr.e_shnum > 256 ? 256 : ehdr.e_shnum;
    for (uint16_t i = 0; i < limit; ++i) {
        Elf64_Shdr sh{};
        if (!RawPreadExact(fd, &sh, sizeof(sh),
                           ehdr.e_shoff + static_cast<uint64_t>(i) * sizeof(Elf64_Shdr))) {
            break;
        }
        if (!(sh.sh_flags & SHF_EXECINSTR) || sh.sh_size == 0) continue;
        if (sh.sh_offset < map_offset) continue;
        uint64_t rel_s = sh.sh_offset - map_offset;
        uint64_t rel_e = rel_s + sh.sh_size;
        if (rel_e > done || rel_e > map_len) continue;
        // For offset==0 PIE/DSO RX segment, sh_addr aligns with sh_offset (ignore later segments)
        if (map_offset == 0 && sh.sh_addr != sh.sh_offset) continue;
        if (rel_s < min_off) min_off = rel_s;
        if (rel_e > max_off) max_off = rel_e;
    }
    if (min_off >= max_off) return false;

    out_scan_start = min_off;
    out_scan_end = max_off;
    // Trailing page-aligned padding immediately after the last executable section (.plt)
    uint64_t cave_s = (max_off + 15ULL) & ~15ULL;
    uint64_t page_end = (max_off + 4095ULL) & ~4095ULL;
    if (page_end <= map_len && page_end > cave_s && (page_end - cave_s) >= 128) {
        out_tramp_cur = cave_s;
        out_tramp_end = page_end;
    } else {
        out_tramp_cur = 0;
        out_tramp_end = 0;
    }
    return true;
}

static inline void FindTrailingZeroCave(const uint32_t* words, uint64_t total_bytes,
                                        uint64_t& cave_start, uint64_t& cave_end) {
    cave_start = 0;
    cave_end = 0;
    uint64_t aligned_end = total_bytes & ~3ULL;
    if (aligned_end < 512) return;
    uint64_t w_end = aligned_end / 4;
    uint64_t lookback = (w_end > 2048) ? (w_end - 2048) : 0;
    uint64_t cur = w_end;
    while (cur > lookback && words[cur - 1] == 0) {
        cur--;
    }
    uint64_t start_w = cur + 4;
    if (w_end > start_w && (w_end - start_w) >= 32) {
        cave_start = start_w * 4;
        cave_end = w_end * 4;
    }
}

static inline bool CanEmitBranch(uint64_t from_off, uint64_t to_off) {
    int64_t delta = static_cast<int64_t>(to_off) - static_cast<int64_t>(from_off);
    return delta >= -(1LL << 27) && delta < (1LL << 27);
}

static inline uint32_t EmitBranch(uint64_t from_off, uint64_t to_off) {
    int64_t delta = static_cast<int64_t>(to_off) - static_cast<int64_t>(from_off);
    return 0x14000000u | (static_cast<uint32_t>(delta >> 2) & 0x03ffffffu);
}

} // namespace

extern "C" __attribute__((noinline, visibility("default")))
int64_t OhosRtldMmapShim(uint64_t addr, uint64_t len, int64_t prot,
                         int64_t flags, int64_t fd, uint64_t offset) {
    if (fd >= 0 && (prot & PROT_EXEC) && !(flags & MAP_ANONYMOUS)) {
        uint64_t anon_flags = (static_cast<uint64_t>(flags) & ~static_cast<uint64_t>(MAP_SHARED))
                              | MAP_PRIVATE | MAP_ANONYMOUS;
        int64_t res = RawSyscall6(OHOS_NR_mmap, addr, len,
                                  PROT_READ | PROT_WRITE, anon_flags,
                                  static_cast<uint64_t>(-1LL), 0);
        if (static_cast<uint64_t>(res) > static_cast<uint64_t>(-4096LL)) {
            RawWriteStr("[rtld_mmap] ERR mmap=");
            RawWriteDec(res);
            RawWriteStr("\n");
            return res;
        }
        uint64_t base = static_cast<uint64_t>(res);
        uint64_t done = 0;
        while (done < len) {
            uint64_t rem = len - done;
            uint64_t chunk = rem > (16ULL * 1024 * 1024) ? (16ULL * 1024 * 1024) : rem;
            int64_t r = RawSyscall4(OHOS_NR_pread64, static_cast<uint64_t>(fd),
                                    base + done, chunk, offset + done);
            if (r == -4) continue;
            if (r <= 0) break;
            done += static_cast<uint64_t>(r);
        }

        uint64_t scan_start = 0;
        uint64_t scan_end = done;
        uint64_t tramp_cur = 0;
        uint64_t tramp_end = 0;
        bool narrow_icache_flush = false;

        // Patch seccomp-trapped syscalls and protect SIGSYS (31) from being overwritten or masked:
        //   1. rseq (293 = 0x125) / clone3 (435 = 0x1b3) -> mov x0, #-38 (-ENOSYS); nop
        //   2. rt_sigaction (134 = 0x86) -> inline trampoline ignoring sig==31 (SIGSYS)
        //   3. rt_sigprocmask (135 = 0x87) -> inline trampoline clearing bit 30 (SIGSYS) in mask
        if (done >= 8) {
            auto* words = reinterpret_cast<uint32_t*>(base);

            // 1. Version-agnostic dynamic ELF64 section-header discovery (works for agy 1.6.6, 1.6.7+, glibc, etc.)
            bool discovered = DiscoverElfExecRange(fd, offset, len, done,
                                                   scan_start, scan_end, tramp_cur, tramp_end);
            if (discovered) {
                if (len > 0x10000000ULL) {
                    narrow_icache_flush = true;
                }
            } else if (len > 0x10000000ULL && done >= 0x0f6ab9b0ULL) {
                // Stripped binary fallback for agy 1.6.6
                scan_start = 0x0a0eab40ULL;
                scan_end = 0x0f6ab9b0ULL;
                tramp_cur = 0x0f6aba00ULL;
                tramp_end = 0x0f6ac000ULL;
                narrow_icache_flush = true;
            } else if (len == 0x1a8000ULL && done == 0x1a8000ULL) {
                // Stripped binary fallback for libc.so.6
                scan_start = 0;
                scan_end = 0x1a7c88ULL;
                tramp_cur = 0x1a7ca0ULL;
                tramp_end = 0x1a8000ULL;
            }

            // If no trampoline cave was found yet, scan trailing zero bytes of mapping
            if (tramp_end <= tramp_cur) {
                uint64_t cave_s = 0, cave_e = 0;
                FindTrailingZeroCave(words, len, cave_s, cave_e);
                if (cave_e > cave_s) {
                    tramp_cur = cave_s;
                    tramp_end = cave_e;
                    if (scan_end > cave_s) {
                        scan_end = cave_s;
                    }
                }
            }

            uint64_t i_start = scan_start / 4;
            uint64_t i_end = scan_end / 4;
            for (uint64_t i = i_start; i + 1 < i_end; ++i) {
                if (words[i + 1] != 0xd4000001u) continue; // svc #0
                uint32_t w = words[i];
                bool is_rseq = (w == 0xd28024a8u || w == 0x528024a8u);
                bool is_clone3 = (w == 0xd2803668u || w == 0x52803668u);
                bool is_sigact = (w == 0xd28010c8u || w == 0x528010c8u);
                bool is_sigmask = (w == 0xd28010e8u || w == 0x528010e8u);

                if (is_rseq || is_clone3) {
                    words[i] = 0x928004a0u;     // mov x0, #-38 (-ENOSYS)
                    words[i + 1] = 0xd503201fu; // nop
                } else if (is_sigact && tramp_cur + 28 <= tramp_end) {
                    uint64_t site_off = i * 4;
                    uint64_t ret_off = (i + 2) * 4;
                    if (CanEmitBranch(site_off, tramp_cur) &&
                        CanEmitBranch(tramp_cur + 24, ret_off)) {
                        auto* tw = reinterpret_cast<uint32_t*>(base + tramp_cur);
                        tw[0] = 0xf1007c1fu; // cmp x0, #31
                        tw[1] = 0x54000061u; // b.ne +12
                        tw[2] = 0xd2800000u; // mov x0, #0
                        tw[3] = 0x14000003u; // b +12
                        tw[4] = 0xd28010c8u; // mov x8, #134
                        tw[5] = 0xd4000001u; // svc #0
                        tw[6] = EmitBranch(tramp_cur + 24, ret_off);
                        words[i] = EmitBranch(site_off, tramp_cur);
                        words[i + 1] = 0xd503201fu;
                        tramp_cur += 28;
                    }
                } else if (is_sigmask && tramp_cur + 60 <= tramp_end) {
                    uint64_t site_off = i * 4;
                    uint64_t ret_off = (i + 2) * 4;
                    if (CanEmitBranch(site_off, tramp_cur) &&
                        CanEmitBranch(tramp_cur + 56, ret_off)) {
                        auto* tw = reinterpret_cast<uint32_t*>(base + tramp_cur);
                        tw[0] = 0xb4000181u;  // cbz x1, +48
                        tw[1] = 0xf100041fu;  // cmp x0, #1 (SIG_UNBLOCK)
                        tw[2] = 0x54000140u;  // b.eq +40
                        tw[3] = 0xd10043ffu;  // sub sp, sp, #16
                        tw[4] = 0xf9400028u;  // ldr x8, [x1]
                        tw[5] = 0x9261f908u;  // and x8, x8, #~(1<<30) (never mask SIGSYS)
                        tw[6] = 0xf90003e8u;  // str x8, [sp]
                        tw[7] = 0x910003e1u;  // mov x1, sp
                        tw[8] = 0xd28010e8u;  // mov x8, #135
                        tw[9] = 0xd4000001u;  // svc #0
                        tw[10] = 0x910043ffu; // add sp, sp, #16
                        tw[11] = 0x14000003u; // b +12
                        tw[12] = 0xd28010e8u; // mov x8, #135
                        tw[13] = 0xd4000001u; // svc #0
                        tw[14] = EmitBranch(tramp_cur + 56, ret_off);
                        words[i] = EmitBranch(site_off, tramp_cur);
                        words[i + 1] = 0xd503201fu;
                        tramp_cur += 60;
                    }
                }
            }
        }
        int64_t mp = RawSyscall3(OHOS_NR_mprotect, base, len, static_cast<uint64_t>(prot));
        if (mp < 0) {
            RawWriteStr("[rtld_mmap] ERR mprotect=");
            RawWriteDec(mp);
            RawWriteStr("\n");
            RawSyscall2(OHOS_NR_munmap, base, len);
            return mp;
        }
        // Targeted I-cache flush: avoid flushing 200MB+ of non-code embedded asset data in agy
        if (narrow_icache_flush) {
            uint64_t head_flush = done < 0x20000ULL ? done : 0x20000ULL;
            FlushICacheRaw(base, head_flush);
            uint64_t code_end = (tramp_end > scan_end) ? tramp_end : scan_end;
            FlushICacheRaw(base + scan_start, code_end - scan_start);
        } else {
            uint64_t flush_len = (tramp_end > done) ? tramp_end : done;
            if (flush_len > len) flush_len = len;
            FlushICacheRaw(base, flush_len);
        }
        return res;
    }
    return RawSyscall6(OHOS_NR_mmap, addr, len, static_cast<uint64_t>(prot),
                       static_cast<uint64_t>(flags), static_cast<uint64_t>(fd), offset);
}

extern "C" __attribute__((noinline, visibility("default")))
void OhosSigsysHandler(int /*sig*/, siginfo_t* info, void* uctx_void) {
    RawWriteStr("[SIGSYS] nr=");
    if (info) {
        RawWriteDec(info->si_syscall);
    } else {
        RawWriteDec(-1);
    }
    if (uctx_void) {
        auto* uctx = reinterpret_cast<ucontext_t*>(uctx_void);
#if defined(__aarch64__)
        RawWriteStr(" pc=");
        RawWriteHex(uctx->uc_mcontext.pc);
        RawWriteStr(" -> -ENOSYS\n");
        uctx->uc_mcontext.regs[0] = static_cast<uint64_t>(-38LL);
#endif
    } else {
        RawWriteStr("\n");
    }
}
