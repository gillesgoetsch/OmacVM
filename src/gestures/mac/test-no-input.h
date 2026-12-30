// Included ahead of every test here (test.sh: clang -include): this Mac's own
// keys, pointer and trackpads stay out of the tests. Where the shell that runs
// them has Accessibility (a developer's Terminal), the helper's code would
// otherwise make a real event tap at the first made-up VM in front, which
// nothing serves while the test runs, and open the real trackpad. The stand-ins
// answer as macOS does when it works; a test that needs its own (test-tap.c,
// test-trackpads.c) defines them after these. test.sh checks that no test
// links the real ones.
#include <ApplicationServices/ApplicationServices.h>
static inline CFMachPortRef noTapCreate(CGEventTapLocation l, CGEventTapPlacement p, CGEventTapOptions o, CGEventMask m,
                                        CGEventTapCallBack cb, void *u) {
  (void)l; (void)p; (void)o; (void)m; (void)cb; (void)u;
  return CFMachPortCreate(NULL, NULL, NULL, NULL);
}
static inline bool noTapIsEnabled(CFMachPortRef t) { return t != NULL; }
static inline void noTapEnable(CFMachPortRef t, bool on) { (void)t; (void)on; }
static inline void noPost(CGEventTapLocation l, CGEventRef e) { (void)l; (void)e; }
static inline CGError noWarp(CGPoint p) { (void)p; return kCGErrorSuccess; }
static inline CGError noAssociate(boolean_t on) { (void)on; return kCGErrorSuccess; }
static inline CFArrayRef noTrackpads(void) { return NULL; }
static inline int noTrackpadStart(void *d, int mode) { (void)d; (void)mode; return 0; }
#define CGEventTapCreate noTapCreate
#define CGEventTapIsEnabled noTapIsEnabled
#define CGEventTapEnable noTapEnable
#define CGEventPost noPost
#define CGWarpMouseCursorPosition noWarp
#define CGAssociateMouseAndMouseCursorPosition noAssociate
#define MTDeviceCreateList noTrackpads
#define MTDeviceStart noTrackpadStart
