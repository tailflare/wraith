// A `longjmp` past a hook, as Lua's errors are.
#include <setjmp.h>

static jmp_buf back;

void wraith_test_jump(void) {
    longjmp(back, 1);
}

// 1 if calling `f` jumped.
int wraith_test_catch(void (*f)(void)) {
    if (setjmp(back)) return 1;
    f();
    return 0;
}
