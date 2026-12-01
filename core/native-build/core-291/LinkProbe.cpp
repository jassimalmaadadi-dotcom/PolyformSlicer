// The probe exists to force a complete target-platform link, not to claim a
// slice. The real harness/runner must separately execute representative input.
#include "CoreSliceHarness.hpp"
int main() {
    // Construction/destruction are out-of-line in the real facade translation
    // unit, so that unit's remaining imports also participate in the link.
    E0::CoreSliceSession session;
    return 0;
}
