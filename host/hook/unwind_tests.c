// A `longjmp` past a hook, like Lua's errors.
#include <setjmp.h>

static jmp_buf back;

void wraith_test_jump(void) {
    longjmp(back, 1);
}

// Returns 1 if `f` jumped.
int wraith_test_catch(void (*f)(void)) {
    if (setjmp(back)) return 1;
    f();
    return 0;
}
