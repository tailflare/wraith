// QuickJS, plus what its API leaves out.
#include "quickjs.c"

/// Continues from `frame`, or from no JS if null. Returns the previous frame.
void *wraith_js_frames(JSRuntime *rt, void *frame) {
    void *was = rt->current_stack_frame;
    rt->current_stack_frame = frame;
    return was;
}

/// Frees modules that couldn't be linked, as their imports may be gone. Call when no module runs.
void wraith_js_forget_unlinked(JSContext *ctx) {
    struct list_head *at, *next;
    list_for_each_safe(at, next, &ctx->loaded_modules) {
        JSModuleDef *m = list_entry(at, JSModuleDef, link);
        if (m->status == JS_MODULE_STATUS_UNLINKED) js_free_module_def(ctx, m);
    }
}
