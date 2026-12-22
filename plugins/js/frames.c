// QuickJS whole, with what its own API leaves out.
#include "quickjs.c"

/// Has `rt` run on from `frame`, null for nothing of JS below, and gives where it was.
void *wraith_js_frames(JSRuntime *rt, void *frame) {
    void *was = rt->current_stack_frame;
    rt->current_stack_frame = frame;
    return was;
}

/// Frees the modules that were loaded but couldn't be linked, as what they import may be gone. Call with none running.
void wraith_js_forget_unlinked(JSContext *ctx) {
    struct list_head *at, *next;
    list_for_each_safe(at, next, &ctx->loaded_modules) {
        JSModuleDef *m = list_entry(at, JSModuleDef, link);
        if (m->status == JS_MODULE_STATUS_UNLINKED) js_free_module_def(ctx, m);
    }
}
