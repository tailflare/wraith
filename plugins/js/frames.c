// QuickJS whole, with what its own API leaves out.
#include "quickjs.c"

/// Has `rt` run on from `frame`, null for nothing of JS below, and gives where it was.
void *wraith_js_frames(JSRuntime *rt, void *frame) {
    void *was = rt->current_stack_frame;
    rt->current_stack_frame = frame;
    return was;
}
