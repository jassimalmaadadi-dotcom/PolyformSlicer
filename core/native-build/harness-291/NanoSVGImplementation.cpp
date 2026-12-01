// The retained core uses nsvgParse/nsvgDelete. The GUI BitmapCache.cpp owns this
// implementation upstream; E0 excludes that GUI translation unit and owns it here.
// Compile this file once in E0CoreHarness. Do not define these macros in any other TU.
#define NANOSVG_IMPLEMENTATION
#include "nanosvg/nanosvg.h"
