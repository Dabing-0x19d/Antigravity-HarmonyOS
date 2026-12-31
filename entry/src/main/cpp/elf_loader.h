#pragma once

#include <string>
#include <vector>

// Loads ld-linux-aarch64.so.1 into anonymous memory, patches its mmap syscall
// to redirect file-backed PROT_EXEC to anon mmap + pread + mprotect, installs
// SIGSYS -> -ENOSYS shim, constructs the Linux AArch64 initial stack/auxv,
// and transfers control to ld.so's _start. Does not return on success.
// Returns an error string on failure before jump.
std::string ExecViaPatchedLdSo(const std::string& ld_so_path,
                               const std::vector<std::string>& argv,
                               const std::vector<std::string>& envp);
