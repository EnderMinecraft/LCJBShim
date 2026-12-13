#include <stdbool.h>

__attribute__((visibility("default")))
int libSandy_applyProfile(const char *profileName) {
    (void)profileName;
    return 0; // kLibSandySuccess
}

__attribute__((visibility("default")))
bool libSandy_works(void) {
    return true;
}
