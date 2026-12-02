#include <asm/hwcap.h>
#include <sys/auxv.h>

unsigned long __real_getauxval(unsigned long type);

/* Some ARM64 Android guests expose host SVE extensions without guest SVE.
 * OpenSSL uses SVE2 alone to choose instructions in its library constructor. */
__attribute__((visibility("hidden")))
unsigned long __wrap_getauxval(unsigned long type) {
    unsigned long caps = __real_getauxval(type);
    if (type == AT_HWCAP2 && !(__real_getauxval(AT_HWCAP) & HWCAP_SVE)) {
        caps &= ~(HWCAP2_SVE2 | HWCAP2_SVEAES | HWCAP2_SVEPMULL |
                  HWCAP2_SVEBITPERM | HWCAP2_SVESHA3 | HWCAP2_SVESM4 |
                  HWCAP2_SVEI8MM | HWCAP2_SVEF32MM | HWCAP2_SVEF64MM |
                  HWCAP2_SVEBF16 | HWCAP2_SVE_EBF16 | HWCAP2_SVE2P1 |
                  HWCAP2_SVE_B16B16);
    }
    return caps;
}
